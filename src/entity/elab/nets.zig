//! The connectivity tables of one cell (`CellNets`) and the geometry and naming rules the full pass
//! (`connect.zig`) and the editor's patch (`live*.zig`) share: placement, point-on-segment, node
//! keys, union-find, id order, generated names, bus slicing, globals.
//!
//! `connect` numbers components and bits densely; the editor's patch keeps handles stable
//! and leaves holes (a hole component has width 0, no bits and the empty name; a hole bit
//! has name `NONE`). Every column is a plain list (presenters read them directly).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const format = @import("../format/format.zig");
const names_mod = @import("names.zig");
const netexpr = @import("netexpr.zig");
const Name = names_mod.Name;
const Names = names_mod.Names;
const KeyIdx = names_mod.KeyIdx;
const ObjId = doc.ObjId;
const Strings = doc.Strings;

/// "Not connected" in `CellNets.conns` (a pin-width mismatch, `E011`).
pub const NO_NET: u32 = std.math.maxInt(u32);

/// How an instance is left out of netlists.
pub const Ignore = enum(u8) {
    no,
    /// Not emitted; its pins keep their nets.
    true,
    /// Not emitted; its pins are left unconnected.
    open,
    /// Not emitted; all its pin nets are one net.
    short,

    /// Reads an `ignore` attribute value (absent or unknown: `no`).
    pub fn parse(v: ?[]const u8) Ignore {
        return std.meta.stringToEnum(Ignore, v orelse return .no) orelse .no;
    }
};

/// One row of `CellNets.by_name`: a name and the bit net it refers to.
pub const NameBit = extern struct { name: Name, bit: u32 };

/// The connectivity of one cell. All names live in the arena passed to `connect`.
pub const CellNets = struct {
    /// Component name: its emitted name expression (`d[3:0]`) or `net_<id>`.
    net_name: std.ArrayList(Name) = .empty,
    /// Bits the component carries (0 for a hole).
    net_width: std.ArrayList(u16) = .empty,
    /// 1 when any of its bits is global.
    net_global: std.ArrayList(u8) = .empty,
    /// Instance pins and ports touching it (the plugin `Nets.pin_count`).
    net_pins: std.ArrayList(u32) = .empty,
    /// Offset of each component's bits in `net_bits`.
    net_bit_start: std.ArrayList(u32) = .empty,
    /// Bit net of each component bit (patched components append: garbage until rebuild).
    net_bits: std.ArrayList(u32) = .empty,
    wire_net: std.ArrayList(u32) = .empty,
    label_net: std.ArrayList(u32) = .empty,
    port_net: std.ArrayList(u32) = .empty,
    /// CSR offsets (`instances + 1`) into `pin_net`.
    pin_start: std.ArrayList(u32) = .empty,
    /// Component of each geometric pin of each instance (inherited pins skipped).
    pin_net: std.ArrayList(u32) = .empty,
    /// Emitted bit name (`d[3]`, `vdd!`, `net_0abcde`).
    bit_name: std.ArrayList(Name) = .empty,
    /// 1 when the bit is a global net.
    bit_global: std.ArrayList(u8) = .empty,
    /// Instance pin bits, port bits and inherit-override bits on the bit.
    bit_conns: std.ArrayList(u32) = .empty,
    /// Every name that refers to a bit, sorted by handle, unique.
    by_name: std.ArrayList(NameBit) = .empty,
    /// CSR offsets (`instances + 1`) into `elem_name`.
    elem_start: std.ArrayList(u32) = .empty,
    /// Element names of each instance (`X1[3]` ... for `X1[3:0]`).
    elem_name: std.ArrayList(Name) = .empty,
    /// Element k, ordinary bit b of instance i is at `conn_start[i] + k * bits_total + b`.
    conn_start: std.ArrayList(u32) = .empty,
    /// Bit net per connection, or `NO_NET`.
    conns: std.ArrayList(u32) = .empty,
    ignore: std.ArrayList(Ignore) = .empty,
    /// `inherit <pin> <net>` overrides: owning instance row, pin, bits (CSR).
    inh_inst: std.ArrayList(u32) = .empty,
    inh_pin: std.ArrayList(Name) = .empty,
    inh_bit_start: std.ArrayList(u32) = .empty,
    inh_bits: std.ArrayList(u32) = .empty,
    /// CSR offsets (`own pins + 1`) into `port_bits`: the bit nets of each own pin.
    port_bit_start: std.ArrayList(u32) = .empty,
    port_bits: std.ArrayList(u32) = .empty,

    /// Frees every column.
    pub fn deinit(c: *CellNets, gpa: Allocator) void {
        assert(c.net_name.items.len == c.net_width.items.len);
        inline for (@typeInfo(CellNets).@"struct".field_names) |f| @field(c, f).deinit(gpa);
        c.* = undefined;
    }

    /// Returns a deep copy.
    pub fn clone(c: *const CellNets, gpa: Allocator) Allocator.Error!CellNets {
        var out: CellNets = .{};
        errdefer out.deinit(gpa);
        inline for (@typeInfo(CellNets).@"struct".field_names) |f| {
            @field(out, f) = try @field(c, f).clone(gpa);
        }
        assert(out.conns.items.len == c.conns.items.len);
        assert(out.bit_name.items.len == c.bit_name.items.len);
        return out;
    }

    /// Returns the bit net named `name`, if any net carries it. O(log names).
    pub fn bit(c: *const CellNets, name: Name) ?u32 {
        const items = c.by_name.items;
        const i = std.sort.binarySearch(NameBit, items, name, orderNameBit) orelse return null;
        const b = items[i].bit;
        assert(b < c.bit_name.items.len);
        return b;
    }

    /// Returns the element names of instance row `i`.
    pub fn elems(c: *const CellNets, i: usize) []const Name {
        return csr(Name, c.elem_start.items, c.elem_name.items, i);
    }

    /// Returns the bit nets of own pin `p`.
    pub fn port(c: *const CellNets, p: usize) []const u32 {
        return csr(u32, c.port_bit_start.items, c.port_bits.items, p);
    }

    /// Returns the components of instance row `i`'s geometric pins.
    pub fn pins(c: *const CellNets, i: usize) []const u32 {
        return csr(u32, c.pin_start.items, c.pin_net.items, i);
    }

    /// Returns the bit nets of component `k` (empty for a hole).
    pub fn bitsOf(c: *const CellNets, k: usize) []const u32 {
        assert(k < c.net_width.items.len);
        assert(c.net_bit_start.items.len == c.net_width.items.len);
        const start = c.net_bit_start.items[k];
        const end = start + c.net_width.items[k];
        assert(end <= c.net_bits.items.len);
        return c.net_bits.items[start..end];
    }
};

fn orderNameBit(name: Name, nb: NameBit) std.math.Order {
    return std.math.order(name, nb.name);
}

/// What the full pass knows that the editor's incremental connectivity starts from.
pub const Seed = struct {
    px: std.ArrayList(i32) = .empty,
    py: std.ArrayList(i32) = .empty,
    /// Component of each node.
    comp: std.ArrayList(u32) = .empty,
    pins0: u32 = 0,
    labels0: u32 = 0,
    ports0: u32 = 0,
    noconns0: u32 = 0,
    /// Instance row and interface pin index of each pin node.
    pin_inst: std.ArrayList(u32) = .empty,
    pin_pin: std.ArrayList(u16) = .empty,
    /// `(key(x, y), node)` and `(key(y, x), node)`, sorted (`yx` empty without wires).
    xy: std.ArrayList(KeyIdx) = .empty,
    yx: std.ArrayList(KeyIdx) = .empty,
    /// Whether each component is named by a label or port.
    named: std.ArrayList(bool) = .empty,
    /// Owner of each finding appended to the findings list: a component, or `OWN_*`.
    owner: std.ArrayList(u32) = .empty,
    /// Instance pin bits of each bit net in the `real` domain and in the others (`W010`).
    real: std.ArrayList(u32) = .empty,
    other: std.ArrayList(u32) = .empty,
    /// Names merge components beyond one name per bit: nothing is patched per edit.
    merged: bool = false,

    /// Frees every list.
    pub fn deinit(s: *Seed, gpa: Allocator) void {
        assert(s.px.items.len == s.py.items.len);
        inline for (@typeInfo(Seed).@"struct".field_names) |f| {
            if (@TypeOf(@field(s, f)) != u32 and @TypeOf(@field(s, f)) != bool) {
                @field(s, f).deinit(gpa);
            }
        }
        s.* = undefined;
    }
};

/// The naming key of a component: an owned object id (`pin` is `NONE_PIN`), or an instance id and
/// the pin index of its smallest pin node.
pub const NetKey = extern struct { id: ObjId, pin: u32 };

/// Name classes in precedence order: globals win, then ports, then labels.
pub const GLOBAL: u8 = 0;
pub const PORT: u8 = 1;
pub const LABEL: u8 = 2;
/// Owner of a finding no component or bit owns (instance names, `inherit` overrides).
pub const OWN_STATIC: u32 = std.math.maxInt(u32);
/// Owner of the port <-> interface pin findings (`E012`, `E002`).
pub const OWN_PORTS: u32 = std.math.maxInt(u32) - 1;
/// Owner of the bit findings (`W016`, `W010`), recomputed from each bit's counts.
pub const OWN_BITS: u32 = std.math.maxInt(u32) - 2;
/// A component key's pin index when the key is an owned object id.
pub const NONE_PIN: u32 = std.math.maxInt(u32);

/// Places a symbol-local point: mirror x, rotate clockwise by quarter turns (y down), translate.
/// Saturates at the i32 range.
pub fn place(x: i32, y: i32, orient: format.Orient, at_x: i32, at_y: i32) [2]i32 {
    const v = @backingInt(orient);
    assert(v < 8); // four turns, each optionally mirrored
    const turns = v % 4;
    var lx: i64 = x;
    const ly: i64 = y;
    if (v >= 4) lx = -lx;
    const r: [2]i64 = switch (turns) {
        0 => .{ lx, ly },
        1 => .{ -ly, lx },
        2 => .{ -lx, -ly },
        else => .{ ly, -lx },
    };
    assert(@abs(r[0]) + @abs(r[1]) == @abs(lx) + @abs(ly));
    return .{ sat(r[0] + at_x), sat(r[1] + at_y) };
}

fn sat(v: i64) i32 {
    return @intCast(std.math.clamp(v, std.math.minInt(i32), std.math.maxInt(i32)));
}

/// Appends the bit names of `d`'s labels marked `global true`.
pub fn globalLabels(
    gpa: Allocator,
    d: *const doc.Document,
    names: *Names,
    out: *std.ArrayList(Name),
) Allocator.Error!void {
    const text = d.labels.items(.text);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    for (0..d.labels.len) |l| {
        if (!labelIsGlobal(d, l)) continue;
        // An over-wide expression is reported by `connect` as E011.
        _ = netexpr.expand(gpa, d.strings.get(text[l]), names, out, &buf) catch |e| switch (e) {
            error.TooWide => continue,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }
    assert(out.items.len < 1 << 31);
}

/// Whether label row `l` carries `global true`.
pub fn labelIsGlobal(d: *const doc.Document, l: usize) bool {
    assert(l < d.labels.len);
    const v = d.pool.findAttr(&d.strings, d.labels.items(.attrs)[l], "global") orelse
        return false;
    if (v.len == 0) return false;
    return std.mem.eql(u8, d.strings.get(v[0]), "true");
}

/// Whether bit name `n` is global: by spelling (`0`, `...!`) or by a `global true` label
/// (`globals`, sorted handles).
pub fn glob(globals: []const Name, names: *const Names, n: Name) bool {
    assert(n != names_mod.NONE);
    if (netexpr.isGlobal(names.get(n))) return true;
    return std.sort.binarySearch(Name, globals, n, orderName) != null;
}

/// Whether every name of `bits` is global (true for none).
pub fn allGlobal(globals: []const Name, names: *const Names, bits: []const Name) bool {
    for (bits) |b| if (!glob(globals, names, b)) return false;
    return true;
}

/// Compares two names by handle (a `binarySearch` order over sorted handles).
pub fn orderName(a: Name, b: Name) std.math.Order {
    return std.math.order(a, b);
}

/// Bus slicing: whether a `w`-bit pin of an `elems`-element instance takes its whole `net`-bit net
/// (false) or one `w`-bit slice per element (true); null when neither.
pub fn slicing(w: usize, elems: usize, net: u32) ?bool {
    assert(elems >= 1);
    if (net == w) return false;
    if (net == w * elems) return true;
    return null;
}

/// The `E011` detail of a failed `slicing`, appended to `out`.
pub fn slicingDetail(
    gpa: Allocator,
    pin: []const u8,
    w: usize,
    elems: usize,
    net: u32,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    assert(slicing(w, elems, net) == null);
    try out.print(gpa, "pin `{s}` ({d} bits \u{d7} {d}) on a {d}-bit net", .{ pin, w, elems, net });
}

/// Whether `(x, y)` lies on the segment `(x1, y1)`-`(x2, y2)` (ends included), exact over
/// the whole i32 plane (i128 cross product).
pub fn onSegment(x: i32, y: i32, x1: i32, y1: i32, x2: i32, y2: i32) bool {
    const dx = @as(i128, x2) - x1;
    const dy = @as(i128, y2) - y1;
    const cross = (@as(i128, x) - x1) * dy - (@as(i128, y) - y1) * dx;
    if (cross != 0) return false;
    return x >= @min(x1, x2) and x <= @max(x1, x2) and y >= @min(y1, y2) and y <= @max(y1, y2);
}

/// The sort key of point `(a, b)`: both coordinates offset to unsigned, `a` high.
pub fn key(a: i32, b: i32) u64 {
    const ua: u32 = @as(u32, @bitCast(a)) ^ 0x8000_0000;
    const ub: u32 = @as(u32, @bitCast(b)) ^ 0x8000_0000;
    const k = (@as(u64, ua) << 32) | ub;
    assert(unkey(k)[0] == a);
    assert(unkey(k)[1] == b);
    return k;
}

/// Decodes `key`: `(a, b)`.
pub fn unkey(k: u64) [2]i32 {
    const hi: u32 = @truncate(k >> 32);
    const lo: u32 = @truncate(k);
    return .{ @bitCast(hi ^ 0x8000_0000), @bitCast(lo ^ 0x8000_0000) };
}

/// The root of `x`'s set, halving the path on the way.
pub fn find(parent: []u32, x0: u32) u32 {
    assert(x0 < parent.len);
    var x = x0;
    var steps: usize = 0;
    while (parent[x] != x) : (steps += 1) {
        assert(steps < parent.len);
        const p = parent[parent[x]];
        parent[x] = p;
        x = p;
    }
    return x;
}

/// Joins the sets of `a` and `b`, keeping the smaller root.
pub fn @"union"(parent: []u32, a: u32, b: u32) void {
    assert(@max(a, b) < parent.len);
    const ra = find(parent, a);
    const rb = find(parent, b);
    if (ra < rb) parent[rb] = ra else if (rb < ra) parent[ra] = rb;
    assert(parent[@min(ra, rb)] == @min(ra, rb));
}

/// Compares ids by their text (bytewise), the order `net_<id>` names use.
pub fn idCmp(a: ObjId, b: ObjId, s: *const Strings) std.math.Order {
    if (!a.isAlias() and !b.isAlias()) return std.math.order(@backingInt(a), @backingInt(b));
    var ba: [13]u8 = undefined;
    var bb: [13]u8 = undefined;
    return std.mem.order(u8, a.str(s, &ba), b.str(s, &bb));
}

/// Appends `net_<id>` or `net_<inst id>_<pin>`: the generated name of an unnamed component keyed
/// `k`.
pub fn writeKey(gpa: Allocator, k: NetKey, s: *const Strings, buf: *std.ArrayList(u8)) !void {
    assert(k.id != .none);
    var b: [13]u8 = undefined;
    try buf.appendSlice(gpa, "net_");
    try buf.appendSlice(gpa, k.id.str(s, &b));
    if (k.pin != NONE_PIN) try buf.print(gpa, "_{d}", .{k.pin});
    assert(buf.items.len > 4);
}

/// Row `row` of a CSR table: `items[start[row]..start[row + 1]]`.
pub fn csr(comptime T: type, start: []const u32, items: []const T, row: usize) []const T {
    assert(row + 1 < start.len);
    const from = start[row];
    const to = start[row + 1];
    assert(from <= to);
    assert(to <= items.len);
    return items[from..to];
}

/// Reserves room for `n` more items in each list of `lists` (a tuple of `*std.ArrayList`),
/// so a loop filling `n` rows can use the `AssumeCapacity` calls.
pub fn reserveEach(gpa: Allocator, n: usize, lists: anytype) Allocator.Error!void {
    inline for (lists) |l| try l.ensureUnusedCapacity(gpa, n);
    inline for (lists) |l| assert(l.capacity - l.items.len >= n);
}

const testing = std.testing;

test "slicing matches the bus rule over a small domain" {
    const gpa = testing.allocator;
    var d: std.ArrayList(u8) = .empty;
    defer d.deinit(gpa);
    var want_text: std.ArrayList(u8) = .empty;
    defer want_text.deinit(gpa);
    for (0..5) |w| for (1..5) |elems| for (0..20) |net| {
        const want: ?bool = if (net == w) false else if (net == w * elems) true else null;
        const got = slicing(w, elems, @intCast(net));
        try testing.expectEqual(want, got);
        if (got == null) {
            d.clearRetainingCapacity();
            want_text.clearRetainingCapacity();
            try slicingDetail(gpa, "p", w, elems, @intCast(net), &d);
            try want_text.print(
                gpa,
                "pin `p` ({d} bits × {d}) on a {d}-bit net",
                .{ w, elems, net },
            );
            try testing.expectEqualStrings(want_text.items, d.items);
        }
    };
}

fn gcd(a: i32, b: i32) i32 {
    assert(a != std.math.minInt(i32)); // |a| must fit an i32
    assert(b != std.math.minInt(i32));
    var x: i32 = @intCast(@abs(a));
    var y: i32 = @intCast(@abs(b));
    while (y != 0) {
        const t = @mod(x, y);
        x = y;
        y = t;
    }
    return x;
}

test "on segment equals a point walk" {
    const segments = [_][4]i32{
        .{ 0, 0, 3, 3 },  .{ -2, 1, 2, -1 }, .{ 1, -3, 1, 2 },
        .{ -3, 0, 3, 0 }, .{ 2, 2, 2, 2 },   .{ 0, 0, 3, -2 },
    };
    for (segments) |sg| {
        const g = @max(gcd(sg[2] - sg[0], sg[3] - sg[1]), 1);
        const sx = @divExact(sg[2] - sg[0], g);
        const sy = @divExact(sg[3] - sg[1], g);
        var x: i32 = -3;
        while (x <= 3) : (x += 1) {
            var y: i32 = -3;
            while (y <= 3) : (y += 1) {
                var want = false;
                var k: i32 = 0;
                while (k <= g) : (k += 1) {
                    if (sg[0] + k * sx == x and sg[1] + k * sy == y) want = true;
                }
                try testing.expectEqual(want, onSegment(x, y, sg[0], sg[1], sg[2], sg[3]));
            }
        }
    }
    const max = std.math.maxInt(i32);
    const min = std.math.minInt(i32);
    try testing.expect(onSegment(max, max, min, min, max, max));
    try testing.expect(!onSegment(0, 1, min, min, max, max));
}
