//! The placement cktImg returns read back as Schemify geometry: each device's origin and
//! orientation (`rotation` and `mirror` are Schemify's own), every terminal checked to land where
//! the device's own cell symbol has the pin, the wires as axis-aligned segments, and the net names
//! drawn as `label` and `port` records: the engine's ground, supply and port markers and its
//! labels, a pin no wire reaches (a MOS body, a pin joined by name), and the first pin of a net
//! drawn with wires only, become one. A net that is one of the cell's ports is drawn as a `port`,
//! every other as a `label` (power rails orient R270, ground R90, as the importer).
//!
//! The engine lowercases names, so nets and devices are matched ignoring case.
// tidy: allow-file(missing-reserve, allocation-in-loop) cold, arena-backed, sized by the drawing

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const orient = @import("orient.zig");
const symbols = @import("symbols.zig");
const start = @import("start.zig");
const P = orient.P;
const Orient = orient.Orient;

/// A placed device of the deck.
pub const Dev = struct {
    /// The deck's device name, as the engine wrote it (lowercased).
    name: []const u8,
    at: P,
    o: Orient,
};

/// A net name drawn at a point.
pub const Mark = struct { at: P, o: Orient, net: []const u8, port: bool };

/// A placement as Schemify geometry (slices in the caller's arena).
pub const Drawn = struct {
    devs: []const Dev,
    /// Axis-aligned, non-zero length, endpoints ordered (`a` < `b`).
    wires: []const [2]P,
    marks: []const Mark,
};

/// The geometry, or why the placement cannot be used.
pub const Read = union(enum) { ok: Drawn, err: []const u8 };

/// A drawn pin and the net it is on (an index into `Reader.nets`).
const Pinned = struct { at: P, net: usize };

/// One read: the tree, what it is checked against, what it gives.
const Reader = struct {
    a: Allocator,
    tree: json.Tree = .empty,
    stays: []const start.Stay,
    /// The start's shift into the engine's page (`start.shift`), taken off every point.
    by: P,
    nets: []const []const u8,
    ports: []const []const u8,
    devs: std.ArrayList(Dev) = .empty,
    marks: std.ArrayList(Mark) = .empty,
    wires: std.ArrayList([2]P) = .empty,
    /// Each wire's net, parallel to `wires`.
    wire_net: std.ArrayList(usize) = .empty,
    pins: std.ArrayList(Pinned) = .empty,
    /// Why the placement is refused, once set.
    why: ?[]const u8 = null,

    fn fail(r: *Reader, comptime f: []const u8, args: anytype) Allocator.Error!void {
        if (r.why == null) r.why = try std.fmt.allocPrint(r.a, "the redraw: " ++ f, args);
    }

    fn mark(r: *Reader, at: P, o: Orient, ni: usize) Allocator.Error!void {
        const name = r.nets[ni];
        try r.marks.append(r.a, .{ .at = at, .o = o, .net = name, .port = isPort(r.ports, name) });
    }

    /// The requested net the engine's `engine` is, or a refusal.
    fn net(r: *Reader, engine: []const u8, who: []const u8) Allocator.Error!?usize {
        for (r.nets, 0..) |n, i| if (std.ascii.eqlIgnoreCase(n, engine)) return i;
        try r.fail("{s}: net {s} is not in the netlist", .{ who, engine });
        return null;
    }

    /// The engine's point `n`, in the document's frame.
    fn point(r: *const Reader, n: ?json.Node) ?P {
        const p = pointOf(&r.tree, n) orelse return null;
        return .{ p[0] - r.by[0], p[1] - r.by[1] };
    }

    /// A wire of net `ni` passes through `p`, or a name of it is drawn there.
    fn reaches(r: *const Reader, p: P, ni: usize) bool {
        for (r.wires.items, r.wire_net.items) |w, n| {
            if (n == ni and onSegment(p, w)) return true;
        }
        for (r.marks.items) |m| {
            if (std.mem.eql(i32, &m.at, &p) and std.mem.eql(u8, m.net, r.nets[ni])) return true;
        }
        return false;
    }
};

/// Reads placement `text`. `stays`: the deck's devices and the symbol each was given; `by`:
/// the start's shift (`start.shift`); `nets`: every net name the deck has, as requested;
/// `ports`: the cell's port names.
pub fn read(
    a: Allocator,
    text: []const u8,
    stays: []const start.Stay,
    by: P,
    nets: []const []const u8,
    ports: []const []const u8,
) Allocator.Error!Read {
    assert(stays.len > 0 or nets.len == 0);
    var r: Reader = .{ .a = a, .stays = stays, .by = by, .nets = nets, .ports = ports };
    const root = switch (try json.parse(&r.tree, a, text)) {
        .ok => |n| n,
        .err => return .{ .err = "the redraw: the placement is not JSON" },
    };
    const devices = r.tree.get(root, "devices") orelse return .{ .err = "the redraw: no devices" };
    for (r.tree.items(devices)) |d| {
        try device(&r, d);
        if (r.why) |w| return .{ .err = w };
    }
    try wires(&r, root);
    try names(&r, root, "markers");
    try names(&r, root, "labels");
    if (r.why) |w| return .{ .err = w };
    // A pin no wire reaches (a body, a pin joined by name) is named where it is.
    for (r.pins.items) |p| if (!r.reaches(p.at, p.net)) try r.mark(p.at, 0, p.net);
    // A net drawn with wires only would lose its name: Schemify names a net by its labels.
    for (nets, 0..) |n, ni| {
        for (r.marks.items) |m| {
            if (std.mem.eql(u8, m.net, n)) break;
        } else for (r.pins.items) |p| {
            if (p.net == ni) break try r.mark(p.at, 0, ni);
        }
    }
    assert(r.devs.items.len <= r.tree.items(devices).len);
    return .{ .ok = .{ .devs = r.devs.items, .wires = r.wires.items, .marks = r.marks.items } };
}

/// One device: drawn with its own cell's symbol, every terminal where the symbol has it.
fn device(r: *Reader, d: json.Node) Allocator.Error!void {
    assert(r.why == null);
    const t = &r.tree;
    const name = str(t, d, "name");
    const stay = for (r.stays) |*s| {
        if (std.ascii.eqlIgnoreCase(s.dev, name)) break s;
    } else return r.fail("{s} is not a device of the deck", .{name});
    const sym = stay.sym;
    if (!eql(str(t, d, "symbol_from"), "instance")) {
        return r.fail("{s}: not drawn with {s}'s symbol (cktImg: {s})", .{
            name, sym.cellref, str(t, d, "symbol_from"),
        });
    }
    const x = t.asNum(t.get(d, "x") orelse 0) orelse return r.fail("{s}: no x", .{name});
    const y = t.asNum(t.get(d, "y") orelse 0) orelse return r.fail("{s}: no y", .{name});
    const at: P = .{ @as(i32, @intFromFloat(@round(x))) - r.by[0], @as(i32, @intFromFloat(@round(y))) - r.by[1] };
    const rot: i64 = @intFromFloat(num(t, d, "rotation"));
    if (@mod(rot, 90) != 0) return r.fail("{s}: rotation {d}", .{ name, rot });
    const quarter: u3 = @intCast(@mod(@divExact(rot, 90), 4));
    var o: Orient = quarter + @as(u3, if (eql(str(t, d, "mirror"), "x")) 4 else 0);
    // A kept device the engine stood the same way under another name (a resistor mirrored
    // is the resistor unmirrored) keeps the person's orientation.
    if (stay.at) |was| if (std.mem.eql(i32, &was.p, &at) and samePins(sym, was.o, o)) {
        o = was.o;
    };
    const terms = t.get(d, "terminals") orelse return r.fail("{s}: no terminals", .{name});
    const by = t.get(t.get(d, "symbol") orelse return r.fail("{s}: no symbol", .{name}), "names");
    const of = t.get(d, "nets") orelse return r.fail("{s}: no nets", .{name});
    const kv = t.pairs(terms);
    var i: usize = 0;
    while (i < kv.len) : (i += 2) {
        const key = t.asStr(kv[i]).?;
        const xy = kv[i + 1];
        const pin_name = str(t, by orelse return r.fail("{s}: no pin names", .{name}), key);
        const sp = for (sym.pins) |sp| {
            if (eql(sp.name, pin_name)) break sp;
        } else return r.fail("{s}: terminal {s} is not a pin of {s}", .{ name, key, sym.cellref });
        const q = orient.xform(o, sp.at);
        const want: P = .{ at[0] + q[0], at[1] + q[1] };
        const got = r.point(xy) orelse return r.fail("{s}.{s}: no point", .{ name, sp.name });
        if (!std.mem.eql(i32, &got, &want)) {
            return r.fail("{s}.{s}: drawn at ({d},{d}), the symbol has it at ({d},{d})", .{
                name, sp.name, got[0], got[1], want[0], want[1],
            });
        }
        const ni = try r.net(str(t, of, key), name) orelse return;
        try r.pins.append(r.a, .{ .at = got, .net = ni });
    }
    try r.devs.append(r.a, .{ .name = name, .at = at, .o = o });
}

/// The engine's markers (ground, supply, port) and labels: a name of a net at a point, its
/// text along the side it leaves.
fn names(r: *Reader, root: json.Node, key: []const u8) Allocator.Error!void {
    const t = &r.tree;
    const ms = t.get(root, key) orelse return;
    for (t.items(ms)) |m| {
        const at = r.point(t.get(m, "at")) orelse continue;
        const ni = try r.net(str(t, m, "net"), key) orelse return;
        const kind = str(t, m, "kind");
        const o: Orient = if (eql(kind, "ground")) 1 else if (eql(kind, "supply")) 3 else side(t, m);
        try r.mark(at, o, ni);
    }
}

/// The orientation of a name whose `side` is `[ex, ey]`: right R0, down R90, left R180, up
/// R270; R0 without one.
fn side(t: *const json.Tree, m: json.Node) Orient {
    const e = pointOf(t, t.get(m, "side")) orelse return 0;
    if (e[0] < 0) return 2;
    if (e[1] > 0) return 1;
    if (e[1] < 0) return 3;
    return 0;
}

fn wires(r: *Reader, root: json.Node) Allocator.Error!void {
    const t = &r.tree;
    const ws = t.get(root, "wires") orelse return;
    for (t.items(ws)) |w| {
        const ni = try r.net(str(t, w, "net"), "a wire") orelse return;
        const segs = t.get(w, "segments") orelse continue;
        for (t.items(segs)) |poly| {
            const pts = t.items(poly);
            for (pts[0..pts.len -| 1], pts[@min(1, pts.len)..]) |p0, p1| {
                const x = r.point(p0) orelse continue;
                const y = r.point(p1) orelse continue;
                if (std.mem.eql(i32, &x, &y)) continue;
                if (x[0] != y[0] and x[1] != y[1]) return r.fail("a diagonal wire", .{});
                try r.wires.append(r.a, ordered(x, y));
                try r.wire_net.append(r.a, ni);
            }
        }
    }
}

/// Every pin of `sym` lands on the same point turned `x` as turned `y`.
fn samePins(sym: *const symbols.Symbol, x: Orient, y: Orient) bool {
    for (sym.pins) |p| if (!std.mem.eql(i32, &orient.xform(x, p.at), &orient.xform(y, p.at))) return false;
    return true;
}

/// `p` lies on the axis-aligned segment `w` (ordered), its ends included.
fn onSegment(p: P, w: [2]P) bool {
    return p[0] >= w[0][0] and p[0] <= w[1][0] and p[1] >= @min(w[0][1], w[1][1]) and
        p[1] <= @max(w[0][1], w[1][1]) and (w[0][0] == w[1][0] or w[0][1] == w[1][1]);
}

/// `x`, `y` with the smaller first.
pub fn ordered(x: P, y: P) [2]P {
    const lt = x[0] < y[0] or (x[0] == y[0] and x[1] < y[1]);
    return if (lt) .{ x, y } else .{ y, x };
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn str(t: *const json.Tree, n: json.Node, key: []const u8) []const u8 {
    return t.asStr(t.get(n, key) orelse return "") orelse "";
}

fn num(t: *const json.Tree, n: json.Node, key: []const u8) f64 {
    return t.asNum(t.get(n, key) orelse return 0) orelse 0;
}

fn pointOf(t: *const json.Tree, n: ?json.Node) ?P {
    const xs = t.items(n orelse return null);
    if (xs.len != 2) return null;
    const x = t.asNum(xs[0]) orelse return null;
    const y = t.asNum(xs[1]) orelse return null;
    return .{ @intFromFloat(@round(x)), @intFromFloat(@round(y)) };
}

fn isPort(ports: []const []const u8, net: []const u8) bool {
    for (ports) |p| if (eql(p, net)) return true;
    return false;
}

test "a placement reads back: orientation, pin check, markers, unwired pins, bare nets" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pins = [_]symbols.Pin{ .{ .name = "p", .at = .{ 0, -30 } }, .{ .name = "n", .at = .{ 0, 30 } } };
    const sym: symbols.Symbol = .{ .cellref = "core:res", .pins = &pins, .box = .{ -5, -30, 5, 30 } };
    const stays = [_]start.Stay{
        .{ .dev = "R1", .sym = &sym, .at = .{ .p = .{ 100, 30 }, .o = 4 } }, // kept, MR0
        .{ .dev = "R2", .sym = &sym },
    };
    const text =
        \\{"devices":[
        \\ {"name":"R1","x":100,"y":30,"rotation":0,"mirror":"none","symbol_from":"instance",
        \\  "nets":{"1":"vdd","2":"out"},"terminals":{"1":[100,0],"2":[100,60]},
        \\  "symbol":{"names":{"1":"p","2":"n"}}},
        \\ {"name":"R2","x":200,"y":30,"rotation":90,"mirror":"x","symbol_from":"instance",
        \\  "nets":{"1":"out","2":"mid"},"terminals":{"1":[230,30],"2":[170,30]},
        \\  "symbol":{"names":{"1":"p","2":"n"}}}],
        \\ "wires":[{"net":"out","segments":[[[100,60],[100,90],[230,90]],[[230,90],[230,30]]]}],
        \\ "markers":[{"kind":"supply","at":[100,0],"net":"vdd"}],
        \\ "labels":[]}
    ;
    const d = (try read(a, text, &stays, .{ 0, 0 }, &.{ "VDD", "OUT", "MID" }, &.{"OUT"})).ok;
    try t.expectEqual(@as(usize, 2), d.devs.len);
    try t.expectEqual(@as(Orient, 4), d.devs[0].o); // drawn R0: the same pins, kept MR0
    try t.expectEqual(@as(Orient, 5), d.devs[1].o); // MR90
    try t.expectEqual(@as(usize, 3), d.wires.len);
    try t.expectEqualStrings("VDD", d.marks[0].net);
    try t.expectEqual(@as(Orient, 3), d.marks[0].o);
    // MID's only pin has no wire: named there; OUT is wires only: named at its first pin.
    try t.expectEqualStrings("MID", d.marks[1].net);
    try t.expectEqual(P{ 170, 30 }, d.marks[1].at);
    try t.expectEqualStrings("OUT", d.marks[2].net);
    try t.expect(d.marks[2].port);
    const off =
        \\{"devices":[{"name":"R1","x":0,"y":0,"rotation":90,"mirror":"none","symbol_from":"instance",
        \\ "nets":{"1":"vdd"},"terminals":{"1":[0,-30]},"symbol":{"names":{"1":"p"}}}]}
    ;
    const bad = try read(a, off, &stays, .{ 0, 0 }, &.{"VDD"}, &.{});
    try t.expect(std.mem.indexOf(u8, bad.err, "the symbol has it at (30,0)") != null);
    const builtin =
        \\{"devices":[{"name":"R1","x":0,"y":0,"rotation":0,"mirror":"none","symbol_from":"builtin"}]}
    ;
    const why = try read(a, builtin, &stays, .{ 0, 0 }, &.{}, &.{});
    try t.expect(std.mem.indexOf(u8, why.err, "not drawn with core:res's symbol") != null);
}
