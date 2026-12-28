//! What the Layout pane and the agent see beyond the verdicts: Netgen's comparison as rows (item,
//! schematic, layout), one line of it with its two sides (`sides`), an extraction's capacitance per
//! net and per pair of nets.
//!
//! Netgen writes the layout as circuit 1 (the left column) and the schematic as circuit 2. A
//! column separator is the first `|` at the line's start or after a blank (a pin class such
//! as `nfet/(1|3)` holds a `|` of its own). Bounded: 2^20 lines, `LIST_MAX` rows.
//! ponytail: a line scan of the text report; Netgen's `-json` report if a column moves.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per run or report, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const text = @import("../../entity/text/text.zig");
const spice = @import("spice.zig");

/// Rows one list holds.
pub const LIST_MAX: usize = 64;

/// One row of the comparison: `devices`, `nets` or `net <name> pins`, and each side's count
/// (`-` on the schematic side for a layout net matched to none).
pub const LvsRow = struct {
    item: []const u8,
    schematic: []const u8,
    layout: []const u8,

    /// Whether both sides agree.
    pub fn matches(r: LvsRow) bool {
        return std.mem.eql(u8, r.schematic, r.layout);
    }
};

const Block = struct { name: []const u8, l: u32, s: u32, unmatched: bool };

/// The comparison rows of Netgen report `t`: each net whose pin counts differ (or that has no
/// match) first, then `devices` and `nets` of the top circuit; at most `LIST_MAX`.
pub fn lvsRows(a: Allocator, t: []const u8) Allocator.Error![]const LvsRow {
    assert(t.len <= std.math.maxInt(u32));
    var nets: std.ArrayList(LvsRow) = .empty;
    var totals: std.ArrayList(LvsRow) = .empty;
    var block: ?Block = null;
    var it = text.lines.lines(t);
    var n: usize = 0;
    while (it.next()) |line| : (n += 1) {
        if (n >= 1 << 20) break;
        const left, const right = columns(line);
        const lt = text.unicode.trim(left);
        if (std.mem.startsWith(u8, lt, "Net:")) {
            try close(a, block, &nets);
            const w = try spice.words(a, lt[4..]);
            block = .{
                .name = if (w.len > 0) w[0] else "",
                .l = 0,
                .s = 0,
                .unmatched = std.mem.indexOf(u8, right, "no matching net") != null,
            };
            continue;
        }
        if (block) |*b| {
            if (text.unicode.trim(line).len == 0 or std.mem.startsWith(u8, line, "-")) {
                try close(a, block, &nets);
                block = null;
                continue;
            }
            b.l +%= pinCount(left);
            b.s +%= pinCount(right);
            continue;
        }
        for ([_][2][]const u8{
            .{ "Number of devices:", "devices" },
            .{ "Number of nets:", "nets" },
        }) |wi| {
            const l = num(left, wi[0]) orelse continue;
            const s = num(right, wi[0]) orelse continue;
            if (has(totals.items, wi[1])) continue;
            try totals.append(a, .{ .item = wi[1], .schematic = s, .layout = l });
        }
    }
    try close(a, block, &nets);
    try nets.appendSlice(a, totals.items);
    const out = nets.items[0..@min(nets.items.len, LIST_MAX)];
    assert(out.len <= LIST_MAX);
    return out;
}

fn close(a: Allocator, block: ?Block, nets: *std.ArrayList(LvsRow)) Allocator.Error!void {
    assert(nets.items.len <= LIST_MAX);
    const b = block orelse return;
    if (!(b.l != b.s or b.unmatched) or nets.items.len >= LIST_MAX) return;
    try nets.append(a, .{
        .item = try std.fmt.allocPrint(a, "net {s} pins", .{b.name}),
        .schematic = if (b.unmatched) "-" else try std.fmt.allocPrint(a, "{d}", .{b.s}),
        .layout = try std.fmt.allocPrint(a, "{d}", .{b.l}),
    });
    assert(nets.items.len <= LIST_MAX);
}

fn has(rows: []const LvsRow, item: []const u8) bool {
    for (rows) |r| if (std.mem.eql(u8, r.item, item)) return true;
    return false;
}

/// What one mismatch line names on each side: `kind` is net, device, nets or devices (counts),
/// pins, or text when the line has no two sides (then `text` is the line).
pub const Sides = struct {
    kind: []const u8,
    layout: ?[]const u8 = null,
    schematic: ?[]const u8 = null,
    text: []const u8 = "",
};

/// `line` of a comparison as its two sides; a side with no match is null.
pub fn sides(line: []const u8) Sides {
    const left, const right = columns(std.mem.trim(u8, line, "\r\n"));
    const whole: Sides = .{ .kind = "text", .text = text.unicode.trim(line) };
    if (right.len == 0) return whole;
    for ([_][2][]const u8{
        .{ "Net:", "net" },             .{ "Instance:", "device" },
        .{ "Number of nets:", "nets" }, .{ "Number of devices:", "devices" },
        .{ "Pin:", "pin" },
    }) |k| {
        const l = num(left, k[0]);
        const r = num(right, k[0]);
        if (l == null and r == null) continue;
        return .{ .kind = k[1], .layout = named(l), .schematic = named(r) };
    }
    return .{ .kind = "other", .layout = named(left), .schematic = named(right) };
}

/// A side's name without Netgen's marks; null when it names nothing.
fn named(side: ?[]const u8) ?[]const u8 {
    var s = text.unicode.trim(side orelse return null);
    if (std.mem.startsWith(u8, s, "(no matching")) return null;
    s = text.unicode.trim(s[0 .. std.mem.indexOf(u8, s, "**Mismatch**") orelse s.len]);
    return if (s.len > 0) s else null;
}

/// `side.trim()` after `word`, trimmed.
fn num(side: []const u8, word: []const u8) ?[]const u8 {
    const s = text.unicode.trim(side);
    if (!std.mem.startsWith(u8, s, word)) return null;
    return text.unicode.trim(s[word.len..]);
}

/// A report line's columns (module header).
fn columns(line: []const u8) struct { []const u8, []const u8 } {
    assert(std.mem.indexOfScalar(u8, line, '\n') == null);
    for (line, 0..) |c, i| {
        // Rust `is_ascii_whitespace`: no vertical tab.
        const blank = i > 0 and std.mem.indexOfScalar(u8, " \t\n\x0c\r", line[i - 1]) != null;
        if (c == '|' and (i == 0 or blank))
            return .{ line[0..i], line[i + 1 ..] };
    }
    return .{ line, "" };
}

/// A pin-class row's fanout (`nfet/(1|3) = 2`), 0 for anything else.
fn pinCount(side: []const u8) u32 {
    assert(std.mem.indexOfScalar(u8, side, '\n') == null);
    const eq = std.mem.lastIndexOfScalar(u8, side, '=') orelse return 0;
    const v = text.unicode.trim(side[eq + 1 ..]);
    const d = if (v.len > 0 and v[0] == '+') v[1..] else v;
    assert(d.len <= side.len);
    for (d) |c| if (!std.ascii.isDigit(c)) return 0;
    return std.fmt.parseUnsigned(u32, d, 10) catch 0;
}

/// One net's capacitance, farads.
pub const NetCap = struct { net: []const u8, f: f64 };

/// Capacitance per net of extracted netlist `t`, farads: each capacitor card's value added to
/// each terminal that is not ground (names ASCII case insensitive, the first spelling kept).
/// Largest first, then by name; at most `LIST_MAX`. O(C log C) for C cards.
pub fn netCaps(a: Allocator, t: []const u8) Allocator.Error![]const NetCap {
    assert(t.len <= std.math.maxInt(u32));
    var terms: std.ArrayList(spice.CapTerm) = .empty;
    try spice.capCards(a, t, &terms);
    var at: std.StringHashMapUnmanaged(usize) = .empty;
    var out: std.ArrayList(NetCap) = .empty;
    for (terms.items) |c| {
        const e = try at.getOrPut(a, try std.ascii.allocLowerString(a, c.net));
        if (e.found_existing) {
            out.items[e.value_ptr.*].f += c.value;
        } else {
            e.value_ptr.* = out.items.len;
            try out.append(a, .{ .net = c.net, .f = c.value });
        }
    }
    assert(at.count() == out.items.len);
    std.mem.sort(NetCap, out.items, {}, larger);
    return out.items[0..@min(out.items.len, LIST_MAX)];
}

/// One net of an extraction: its capacitance and the part of it to other nets (farads).
pub const NetLoad = struct { net: []const u8, f: f64, coupling_f: f64 };
/// Two nets and the capacitance between them (farads); `a`, `b` are rows of `Parasitics.nets`.
pub const Couple = struct { a: u32, b: u32, f: f64 };
/// An extraction's nets and its coupled pairs, largest first.
pub const Parasitics = struct { nets: []const NetLoad, order: []const u32, pairs: []const Couple };

/// The capacitance of extracted netlist `t` per net and per pair of nets. A net's own nodes
/// (`out.n1`, `out.t0` as Magic's extresist writes them, `out:3` as Calibre's does) are the net;
/// a card between two of them is neither. A substrate (`isGround`, `VSUBS`) is no net. O(C log C).
pub fn parasitics(a: Allocator, t: []const u8) Allocator.Error!Parasitics {
    var cards: std.ArrayList(spice.CapPair) = .empty;
    try spice.capPairs(a, t, &cards);
    var index: std.StringHashMapUnmanaged(u32) = .empty;
    var nets: std.ArrayList(NetLoad) = .empty;
    var at: std.AutoHashMapUnmanaged([2]u32, u32) = .empty;
    var pairs: std.ArrayList(Couple) = .empty;
    for (cards.items) |c| {
        if (!(@abs(c.value) < 1)) continue; // no extraction has a farad, or a nan
        var row: [2]?u32 = undefined;
        for (&row, [2][]const u8{ c.a, c.b }) |*r, node| {
            const net = netOf(node);
            r.* = null;
            if (ground(net)) continue;
            const e = try index.getOrPut(a, try std.ascii.allocLowerString(a, net));
            if (!e.found_existing) {
                e.value_ptr.* = @intCast(nets.items.len);
                try nets.append(a, .{ .net = net, .f = 0, .coupling_f = 0 });
            }
            r.* = e.value_ptr.*;
        }
        if (row[0] != null and row[0] == row[1]) continue;
        for (row) |r| if (r) |i| {
            nets.items[i].f += c.value;
            if (row[0] != null and row[1] != null) nets.items[i].coupling_f += c.value;
        };
        const x = row[0] orelse continue;
        const y = row[1] orelse continue;
        const e = try at.getOrPut(a, .{ @min(x, y), @max(x, y) });
        if (!e.found_existing) {
            e.value_ptr.* = @intCast(pairs.items.len);
            try pairs.append(a, .{ .a = @min(x, y), .b = @max(x, y), .f = 0 });
        }
        pairs.items[e.value_ptr.*].f += c.value;
    }
    const order = try a.alloc(u32, nets.items.len);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    std.mem.sort(u32, order, @as([]const NetLoad, nets.items), heavier);
    std.mem.sort(Couple, pairs.items, @as([]const NetLoad, nets.items), closer);
    assert(order.len == index.count());
    return .{ .nets = nets.items, .order = order, .pairs = pairs.items };
}

fn heavier(nets: []const NetLoad, x: u32, y: u32) bool {
    const u, const v = .{ nets[x], nets[y] };
    return larger({}, .{ .net = u.net, .f = u.f }, .{ .net = v.net, .f = v.f });
}

fn closer(nets: []const NetLoad, x: Couple, y: Couple) bool {
    if (x.f != y.f) return x.f > y.f;
    if (x.a != y.a) return std.mem.order(u8, nets[x.a].net, nets[y.a].net) == .lt;
    return std.mem.order(u8, nets[x.b].net, nets[y.b].net) == .lt;
}

fn ground(net: []const u8) bool {
    return spice.isGround(net) or std.ascii.startsWithIgnoreCase(net, "vsubs");
}

/// The net of extraction node `node`.
pub fn netOf(node: []const u8) []const u8 {
    const cut = std.mem.lastIndexOfAny(u8, node, ".:") orelse return node;
    if (cut == 0) return node;
    if (node[cut] == ':') return node[0..cut];
    const tail = node[cut + 1 ..];
    if (tail.len < 2 or (tail[0] != 'n' and tail[0] != 't')) return node;
    for (tail[1..]) |c| if (!std.ascii.isDigit(c)) return node;
    return node[0..cut];
}

/// Rust `b.1.total_cmp(&a.1).then(a.0.cmp(&b.0))`.
fn larger(_: void, x: NetCap, y: NetCap) bool {
    const o = totalCmp(y.f, x.f);
    if (o != .eq) return o == .lt;
    return std.mem.order(u8, x.net, y.net) == .lt;
}

/// IEEE total order, as Rust's `f64::total_cmp`.
fn totalCmp(x: f64, y: f64) std.math.Order {
    var l: i64 = @bitCast(x);
    var r: i64 = @bitCast(y);
    l ^= @bitCast(@as(u64, @bitCast(l >> 63)) >> 1);
    r ^= @bitCast(@as(u64, @bitCast(r >> 63)) >> 1);
    return std.math.order(l, r);
}

test "lvs rows put the mismatched net first with both counts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const report =
        \\Subcircuit summary:
        \\Circuit 1: ota                             |Circuit 2: ota
        \\-------------------------------------------|-------------------------------------------
        \\Number of devices: 5                       |Number of devices: 5
        \\Number of nets: 8                          |Number of nets: 8
        \\---------------------------------------------------------------------------------------
        \\Net: tail                                  |Net: tail
        \\  nfet/(1|3) = 2                           |  nfet/(1|3) = 2
        \\  nfet/2 = 1                               |  nfet/2 = 2
        \\
        \\Net: out                                   |Net: out
        \\  nfet/(1|3) = 1                           |  nfet/(1|3) = 1
        \\Net: da    | (no matching net)
        \\
    ;
    const rows = try lvsRows(a, report);
    const want = [_][3][]const u8{
        .{ "net tail pins", "4", "3" }, .{ "net da pins", "-", "0" },
        .{ "devices", "5", "5" },       .{ "nets", "8", "8" },
    };
    try std.testing.expectEqual(want.len, rows.len);
    for (want, rows) |w, r| {
        try std.testing.expectEqualStrings(w[0], r.item);
        try std.testing.expectEqualStrings(w[1], r.schematic);
        try std.testing.expectEqualStrings(w[2], r.layout);
    }
    try std.testing.expectEqual(0, (try lvsRows(a, "Circuits match uniquely.\n")).len);
}

test "net caps add each card to both terminals, largest first" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const t = ".subckt ota out tail\nC0 out 0 10f\nC1 out tail 8.4f\n" ++
        "C2 tail gnd 0.7f\nR1 out x 5\n.ends\n";
    const caps = try netCaps(arena.allocator(), t);
    try std.testing.expectEqual(2, caps.len);
    try std.testing.expectEqualStrings("out", caps[0].net);
    try std.testing.expectEqualStrings("tail", caps[1].net);
    try std.testing.expectApproxEqAbs(18.4e-15, caps[0].f, 1e-18);
    try std.testing.expectApproxEqAbs(9.1e-15, caps[1].f, 1e-18);
}

test "net caps read a continued card and drop the text after `$` and `;`" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // `C2` and `C4` have only three words once their comment is cut; `C1` has four with its `+`.
    const t = "* extracted $ 9f\n.subckt amp in out\nC0 out 0 1f $ trailing\nC1 out\n+ tail 8f\n" ++
        "c2 tail GND $ 2f\nC4 tail x ; 7f\nC5 tail gnd! 2f\nR1 out x 5\n.ends\n";
    const caps = try netCaps(arena.allocator(), t);
    try std.testing.expectEqual(2, caps.len);
    try std.testing.expectEqualStrings("tail", caps[0].net);
    try std.testing.expectEqualStrings("out", caps[1].net);
    try std.testing.expectApproxEqAbs(10e-15, caps[0].f, 1e-18);
    try std.testing.expectApproxEqAbs(9e-15, caps[1].f, 1e-18);
}

test "a mismatch line names its two sides" {
    const S = Sides;
    for ([_]struct { []const u8, S }{
        .{ "Net: tail    |Net: tail", .{ .kind = "net", .layout = "tail", .schematic = "tail" } },
        .{ "Net: da    | (no matching net)", .{ .kind = "net", .layout = "da" } },
        .{
            "(no matching instance)   |Instance: M1:nfet",
            .{ .kind = "device", .schematic = "M1:nfet" },
        },
        .{
            "Number of devices: 5 **Mismatch**  |Number of devices: 4 **Mismatch**",
            .{ .kind = "devices", .layout = "5", .schematic = "4" },
        },
        .{
            "  nfet/(1|3) = 2      |  nfet/(1|3) = 1 ",
            .{ .kind = "other", .layout = "nfet/(1|3) = 2", .schematic = "nfet/(1|3) = 1" },
        },
        .{ " Final result: no match\n", .{ .kind = "text", .text = "Final result: no match" } },
    }) |c| try std.testing.expectEqualDeep(c[1], sides(c[0]));
}

test "parasitics: nets by capacitance, pairs by coupling, a net's nodes are one" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const deck = "* x\nC1 Out in 2f\nC2 in out.n1 1f\nC3 out.t0 VSUBS 5f\n" ++
        "C4 out.n1 out:7 9f\nC5 a.n b 1f\nC6 gnd sub 9f\nC7 a.n b 1f\nC8 a.n b 1e300\n";
    const p = try parasitics(arena.allocator(), deck);
    try std.testing.expectEqual(@as(usize, 4), p.nets.len);
    try std.testing.expectEqualStrings("Out", p.nets[p.order[0]].net);
    try std.testing.expectApproxEqAbs(8e-15, p.nets[p.order[0]].f, 1e-20);
    try std.testing.expectApproxEqAbs(3e-15, p.nets[p.order[0]].coupling_f, 1e-20);
    try std.testing.expectEqual(@as(usize, 2), p.pairs.len);
    try std.testing.expectApproxEqAbs(3e-15, p.pairs[0].f, 1e-20);
    try std.testing.expectEqualStrings("a.n", p.nets[p.pairs[1].a].net);
}
