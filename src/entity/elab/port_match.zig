//! The terminals an instance line passes and the ports a model declares in, which belongs to which
//! and what differs out. Pure, in the caller's arena.
//!
//! Compared bit by bit, so a bus pin `d[7:0]`, Verilog `input [7:0] d` and the eight ports of a
//! `.subckt` are equal. Partners are found in this order: equal names, equal but for case, a bus of
//! the same base name, then the same place in the order. What is left has no partner: nothing is
//! guessed. SPICE and Verilog-A join by place, so case is no difference there; Verilog can join by
//! name, so it is one there.

// tidy: allow-file(allocation-in-loop) one compare of one model: every list is as long as the
// bits of its ports, in the caller's arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const ports_mod = @import("ports.zig");
const PinDir = doc.PinDir;
const Port = ports_mod.Port;

/// The languages whose ports are compared.
pub const Lang = enum { spice, veriloga, verilog };

/// How a simulator joins the terminals with the ports: by place in the list; by place among the
/// inputs and among the rest (ngspice's `d_cosim`); by name, so that no order is wrong.
pub const Join = enum { place, place_by_dir, name };

/// One terminal of the instance line: a bit of pin `pin`, or (`pin` null) a net the line itself
/// states, which any port may take.
pub const Term = struct { bit: []const u8, pin: ?u32, dir: PinDir = .inout };

/// What a pin and a port are to each other. `other_name` stands at the pin's place with another
/// name, `spelling` differs in case alone, `width` in its bits.
pub const What = enum { ok, spelling, other_name, width, direction, missing, extra };

/// One pairing: `term` the first terminal of it (null: an extra port), `port` the port (null: a
/// missing one). The bits of a bus that fare alike are one row.
pub const Row = struct { what: What, term: ?u32, port: ?u32 };

/// The pairings in the order of the terminals, extra ports last; and the first place whose port is
/// another terminal's, when the order is wrong.
pub const Match = struct {
    rows: []const Row,
    swapped: ?struct { term: u32, port: u32 },

    /// How many rows differ, a wrong order counting as one.
    pub fn differences(m: *const Match) usize {
        var n: usize = @intFromBool(m.swapped != null);
        for (m.rows) |r| n += @intFromBool(r.what != .ok);
        assert(n <= m.rows.len + 1);
        return n;
    }
};

/// Most bits compared; a longer list is not (`compare` gives null).
const BITS_MAX = 1 << 17;

const NONE: u32 = std.math.maxInt(u32);

/// One bit of a port.
const Node = struct { name: []const u8, port: u32 };

/// Compares `terms` with `ports` (port order), both of one model. Null: too many bits.
pub fn compare(
    a: Allocator,
    terms: []const Term,
    ports: []const Port,
    lang: Lang,
    join: Join,
) Allocator.Error!?Match {
    assert(ports.len <= ports_mod.PORTS_MAX);
    if (terms.len > BITS_MAX) return null;
    var nodes: std.ArrayList(Node) = .empty;
    const passes: usize = if (join == .place_by_dir) 2 else 1;
    for (0..passes) |pass| for (ports, 0..) |*p, k| {
        if (passes == 2 and (p.dir == .in) != (pass == 0)) continue;
        try expand(a, terms, p, @intCast(k), lang, &nodes);
        if (nodes.items.len > BITS_MAX) return null;
    };
    var c: Pairing = .{
        .terms = terms,
        .nodes = nodes.items,
        .of_term = try a.alloc(u32, terms.len),
        .of_node = try a.alloc(u32, nodes.items.len),
    };
    @memset(c.of_term, NONE);
    @memset(c.of_node, NONE);
    try c.byName(a, .exact);
    try c.byName(a, .fold);
    const named = try a.dupe(u32, c.of_term);
    for (0..@min(terms.len, nodes.items.len)) |k| {
        if (c.of_term[k] != NONE or c.of_node[k] != NONE) continue;
        if (terms[k].pin != null and c.sameBus(k)) continue;
        c.pair(k, k);
    }
    var m: Match = .{ .rows = try c.rows(a, ports, lang, named), .swapped = null };
    for (m.rows) |r| if (r.what == .direction) return m; // the groups are wrong because of it
    if (join != .name) if (try disorder(a, named)) |at| {
        m.swapped = .{ .term = at[0], .port = nodes.items[at[1]].port };
    };
    return m;
}

const Pairing = struct {
    terms: []const Term,
    nodes: []const Node,
    of_term: []u32,
    of_node: []u32,

    fn pair(c: *Pairing, t: usize, n: usize) void {
        assert(c.of_term[t] == NONE);
        assert(c.of_node[n] == NONE);
        c.of_term[t] = @intCast(n);
        c.of_node[n] = @intCast(t);
    }

    /// Pairs what is unpaired and has one name. A pin the line passes twice takes its name once.
    fn byName(c: *Pairing, a: Allocator, how: enum { exact, fold }) Allocator.Error!void {
        var at: std.StringHashMapUnmanaged(u32) = .empty;
        try at.ensureTotalCapacity(a, @intCast(c.nodes.len));
        for (c.nodes, c.of_node, 0..) |n, taken, k| {
            if (taken != NONE) continue;
            const key = if (how == .exact) n.name else try std.ascii.allocLowerString(a, n.name);
            const e = at.getOrPutAssumeCapacity(key);
            if (!e.found_existing) e.value_ptr.* = @intCast(k);
        }
        for (c.terms, 0..) |t, k| {
            if (t.pin == null or c.of_term[k] != NONE) continue;
            const key = if (how == .exact) t.bit else try std.ascii.allocLowerString(a, t.bit);
            if (at.fetchRemove(key)) |e| c.pair(k, e.value);
        }
    }

    /// Whether terminal and node `k` are bits of one bus, of different widths.
    fn sameBus(c: *const Pairing, k: usize) bool {
        return std.ascii.eqlIgnoreCase(base(c.terms[k].bit), base(c.nodes[k].name));
    }

    /// The port that has terminal `t`'s base name, in Verilog, where a port is a whole bus.
    fn bus(c: *const Pairing, t: usize, lang: Lang) ?u32 {
        if (lang == .spice) return null;
        for (c.nodes) |n| {
            if (std.ascii.eqlIgnoreCase(base(n.name), base(c.terms[t].bit))) return n.port;
        }
        return null;
    }

    fn rows(
        c: *const Pairing,
        a: Allocator,
        ports: []const Port,
        lang: Lang,
        named: []const u32,
    ) Allocator.Error![]const Row {
        var out: std.ArrayList(Row) = .empty;
        try out.ensureTotalCapacity(a, c.terms.len + c.nodes.len);
        const wide = try a.alloc(bool, ports.len); // its missing or extra bits are a `width` row
        @memset(wide, false);
        for (c.terms, c.of_term, 0..) |t, n, k| {
            var row: Row = .{ .what = .ok, .term = @intCast(k), .port = null };
            if (n != NONE) {
                const p = &ports[c.nodes[n].port];
                row.port = c.nodes[n].port;
                row.what = if (t.pin == null)
                    .ok
                else if (named[k] == NONE)
                    .other_name
                else if (opposed(t.dir, p))
                    .direction
                else if (lang == .verilog and !std.mem.eql(u8, t.bit, c.nodes[n].name))
                    .spelling
                else
                    .ok;
            } else if (c.bus(k, lang)) |p| {
                row = .{ .what = .width, .term = @intCast(k), .port = p };
                wide[p] = true;
            } else row.what = .missing;
            if (out.getLastOrNull()) |l| if (l.what == row.what and l.port == row.port) {
                if (c.terms[l.term.?].pin == t.pin) continue;
            };
            out.appendAssumeCapacity(row);
        }
        for (c.nodes, c.of_node) |n, t| {
            if (t != NONE or wide[n.port]) continue;
            const other = c.partner(n, lang);
            wide[n.port] = lang != .spice; // one row for all its bits
            out.appendAssumeCapacity(.{
                .what = if (other == null) .extra else .width,
                .term = other,
                .port = n.port,
            });
        }
        assert(out.items.len <= c.terms.len + c.nodes.len);
        return out.items;
    }

    /// A terminal with node `n`'s base name, in Verilog.
    fn partner(c: *const Pairing, n: Node, lang: Lang) ?u32 {
        if (lang == .spice) return null;
        for (c.terms, 0..) |t, k| {
            if (t.pin == null) continue;
            if (std.ascii.eqlIgnoreCase(base(n.name), base(t.bit))) return @intCast(k);
        }
        return null;
    }
};

fn opposed(pin: PinDir, p: *const Port) bool {
    if (!p.stated) return false;
    return (pin == .in and p.dir == .out) or (pin == .out and p.dir == .in);
}

/// The first terminal whose node is not the next one among the nodes paired by name, and the node
/// that is; null when they come in order.
fn disorder(a: Allocator, named: []const u32) Allocator.Error!?[2]u32 {
    const sorted = try a.dupe(u32, named);
    std.mem.sortUnstable(u32, sorted, {}, std.sort.asc(u32));
    var k: usize = 0;
    for (named, 0..) |n, t| {
        if (n == NONE) continue;
        if (sorted[k] != n) return .{ @intCast(t), sorted[k] };
        k += 1;
    }
    assert(k == sorted.len or sorted[k] == NONE);
    return null;
}

/// The bits of port `p` (number `k`), as the terminals spell them.
fn expand(
    a: Allocator,
    terms: []const Term,
    p: *const Port,
    k: u32,
    lang: Lang,
    out: *std.ArrayList(Node),
) Allocator.Error!void {
    var name = p.name;
    assert(name.len > 0);
    if (name[0] == '\\' and lang != .spice) name = name[1..];
    if (lang == .spice and std.mem.endsWith(u8, name, ">")) { // `d<3>`
        const own = try a.dupe(u8, name);
        std.mem.replaceScalar(u8, own, '<', '[');
        std.mem.replaceScalar(u8, own, '>', ']');
        name = own;
    }
    const b = base(name);
    if (b.len == name.len) {
        // Verilog without a direction: nothing read says how wide the port is.
        if (lang == .spice or p.stated) return out.append(a, .{ .name = name, .port = k });
    } else if (bounds(name[b.len..])) |r| {
        const n = @abs(r[0] - r[1]) + 1;
        if (n <= std.math.maxInt(u16)) {
            try out.ensureUnusedCapacity(a, @intCast(n));
            const step: i64 = if (r[0] <= r[1]) 1 else -1;
            for (0..@intCast(n)) |i| {
                const bit = r[0] + step * @as(i64, @intCast(i));
                const text = try std.fmt.allocPrint(a, "{s}[{d}]", .{ b, bit });
                out.appendAssumeCapacity(.{ .name = text, .port = k });
            }
            return;
        }
    }
    const before = out.items.len;
    for (terms) |t| {
        if (t.pin == null or !std.ascii.eqlIgnoreCase(base(t.bit), b)) continue;
        const text = try std.fmt.allocPrint(a, "{s}{s}", .{ b, t.bit[b.len..] });
        try out.append(a, .{ .name = text, .port = k });
    }
    if (out.items.len == before) try out.append(a, .{ .name = b, .port = k });
}

/// `name` without its `[...]`.
fn base(name: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, name, '[') orelse return name;
    return if (end == 0) name else name[0..end];
}

/// The bounds of `[3]` or `[7:0]`; null for anything that has to be computed.
fn bounds(range: []const u8) ?[2]i64 {
    assert(range.len > 0);
    if (range[0] != '[' or range[range.len - 1] != ']' or range.len < 3) return null;
    var it = std.mem.splitScalar(u8, range[1 .. range.len - 1], ':');
    const hi = std.fmt.parseInt(i32, it.next().?, 10) catch return null;
    const lo = std.fmt.parseInt(i32, it.next() orelse return .{ hi, hi }, 10) catch return null;
    return if (it.next() == null) .{ hi, lo } else null;
}
