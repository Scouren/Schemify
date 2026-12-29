//! Where the block of a new cell goes in the place of what moved into it, and the wires from its
//! pins to the nets it was cut from: the block covers nothing that stays, no wire runs through it,
//! and none touches a point of another net; and the stubs that are left where the selection was.
//! Pure geometry over the caller's arena. Allocation
//! failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const scene = @import("../../entity/scene/scene.zig");
const wiring = scene.wiring;
const Pt = scene.Pt;
const UNIT = scene.UNIT;

/// Net of a point that belongs to no net (a noconn): foreign to every net.
pub const NO_NET: u32 = std.math.maxInt(u32);
/// The grid the block is moved on, and how many steps of it from where it would like to be.
const STEP = 10 * UNIT;
const RINGS: i32 = 24;
/// What a net without a clear way to its pin costs a place: a pair of labels.
const LABELS = 2_000 * UNIT;
/// The detour a wire is worth without one bend more.
const BEND = 4 * STEP;
/// Room kept between the block and what stays.
const MARGIN = 5 * UNIT;
/// The most points a wire takes round the block.
const BENDS = 5;

pub const NetPt = struct { net: u32, at: Pt };
/// A wire and its row.
pub const NetSeg = struct { net: u32, a: Pt, b: Pt, row: u32 = 0 };

/// Connection geometry, each item with its net.
pub const Side = struct {
    pts: std.ArrayList(NetPt) = .empty,
    segs: std.ArrayList(NetSeg) = .empty,

    /// Whether a pin of net `net` may stand at `q`: on nothing of another net, and on no wire of
    /// its own but at its end.
    fn takes(s: *const Side, net: u32, q: Pt) bool {
        for (s.pts.items) |p| if (p.net != net and wiring.eql(p.at, q)) return false;
        for (s.segs.items) |g| {
            const own = g.net == net;
            const on = if (own) wiring.onInterior(q, g.a, g.b) else onSeg(q, g.a, g.b);
            if (on) return false;
        }
        return true;
    }
};

fn onSeg(q: Pt, a: Pt, b: Pt) bool {
    return wiring.eql(q, a) or wiring.eql(q, b) or wiring.onInterior(q, a, b);
}

/// A pin of the block, from its middle, and the net it is for: the places of that net that must be
/// wired to it, one list for each part that nothing else joins.
pub const Pin = struct { at: Pt, net: u32, parts: []const []const Pt };

/// What the block is placed by: its box from its middle, its pins, what stays, and the boxes of
/// the objects that stay.
pub const Block = struct {
    box: [4]i32,
    pins: []const Pin,
    outside: *const Side,
    boxes: []const [4]i32,
};

/// The place near `centre` with the shortest wires; null when every one is on something.
pub fn spot(a: Allocator, b: Block, centre: Pt) Allocator.Error!?Pt {
    assert(b.box[0] < b.box[2]);
    var best: ?Pt = null;
    var least: i64 = std.math.maxInt(i64);
    var ring: i32 = 0;
    while (ring <= RINGS) : (ring += 1) {
        var i = -ring;
        while (i <= ring) : (i += 1) {
            var j = -ring;
            while (j <= ring) : (j += if (@abs(i) == ring) 1 else 2 * ring) {
                const at: Pt = .{ centre[0] +| i * STEP, centre[1] +| j * STEP };
                const far = dist(at, centre);
                // The pins' distances alone are a bound: most places need no routing.
                if (far + bound(b, at) >= least or !clear(b, at)) continue;
                const c = far + try cost(a, b, at);
                if (c < least) {
                    least = c;
                    best = at;
                }
                if (ring == 0) break;
            }
        }
    }
    return best;
}

fn dist(p: Pt, q: Pt) i64 {
    return @as(i64, @intCast(@abs(@as(i64, p[0]) - q[0]) + @abs(@as(i64, p[1]) - q[1])));
}

fn nearest(p: Pt, part: []const Pt) i64 {
    var least: i64 = std.math.maxInt(i64);
    for (part) |t| least = @min(least, dist(p, t));
    return least;
}

fn bound(b: Block, at: Pt) i64 {
    var sum: i64 = 0;
    for (b.pins) |p| for (p.parts) |part| {
        sum += @min(nearest(moved(p.at, at), part), LABELS);
    };
    return sum;
}

fn cost(a: Allocator, b: Block, at: Pt) Allocator.Error!i64 {
    var sum: i64 = 0;
    for (b.pins) |p| for (p.parts) |part| {
        const w = try way(a, b, at, p, part) orelse {
            sum += LABELS;
            continue;
        };
        for (w[0 .. w.len - 1], w[1..]) |q, r| sum += dist(q, r);
        sum += @as(i64, @intCast(w.len)) * BEND;
    };
    return sum;
}

/// Whether the block at `at` covers nothing that stays and no pin is on another net.
fn clear(b: Block, at: Pt) bool {
    const box = shifted(b.box, at);
    // The leads beside the box are only drawn: what ends at a pin may touch their end.
    var leads = box;
    for (b.pins) |p| {
        leads[0] = @min(leads[0], p.at[0] +| at[0]);
        leads[2] = @max(leads[2], p.at[0] +| at[0]);
    }
    for (b.boxes) |o| {
        if (o[0] <= box[2] +| MARGIN and o[2] >= box[0] -| MARGIN and
            o[1] <= box[3] +| MARGIN and o[3] >= box[1] -| MARGIN) return false;
        if (o[0] < leads[2] and o[2] > leads[0] and o[1] < box[3] and o[3] > box[1]) return false;
    }
    for (b.pins) |p| if (!b.outside.takes(p.net, moved(p.at, at))) return false;
    return true;
}

fn moved(p: Pt, by: Pt) Pt {
    return .{ p[0] +| by[0], p[1] +| by[1] };
}

fn shifted(b: [4]i32, by: Pt) [4]i32 {
    return .{ b[0] +| by[0], b[1] +| by[1], b[2] +| by[0], b[3] +| by[1] };
}

/// The wire points from pin `p` of the block at `at` to the nearest place of `part` there is a
/// clear way to (one point when the pin is on it), in `a`; null: none is clear.
pub fn way(
    a: Allocator,
    b: Block,
    at: Pt,
    p: Pin,
    part: []const Pt,
) Allocator.Error!?[]const Pt {
    const q = moved(p.at, at);
    for (part) |t| if (wiring.eql(t, q)) return try a.dupe(Pt, &.{q});
    const box = shifted(b.box, at);
    var best: ?[]const Pt = null;
    var least: i64 = std.math.maxInt(i64);
    for (part) |t| {
        // A straight or once bent wire, then one that leaves the pin outwards and turns, then one
        // round the top or the bottom of the block.
        const out = if (p.at[0] < 0) q[0] -| STEP else q[0] +| STEP;
        const tries = [_][BENDS]Pt{
            .{ q, .{ t[0], q[1] }, t, t, t },
            .{ q, .{ q[0], t[1] }, t, t, t },
            .{ q, .{ out, q[1] }, .{ out, t[1] }, t, t },
            .{ q, .{ out, q[1] }, .{ out, box[1] -| STEP }, .{ t[0], box[1] -| STEP }, t },
            .{ q, .{ out, q[1] }, .{ out, box[3] +| STEP }, .{ t[0], box[3] +| STEP }, t },
        };
        for (&tries) |*path| {
            var len: i64 = 0;
            for (path[0 .. BENDS - 1], path[1..]) |x, y| len += dist(x, y);
            if (len >= least or !free(b, at, box, p.net, path)) continue;
            least = len;
            best = try a.dupe(Pt, path);
        }
    }
    const got = best orelse return null;
    return try straight(a, got);
}

/// `path` without repeated points.
fn straight(a: Allocator, path: []const Pt) Allocator.Error![]const Pt {
    var out: std.ArrayList(Pt) = try .initCapacity(a, path.len);
    for (path) |p| {
        const last = out.getLastOrNull();
        if (last == null or !wiring.eql(last.?, p)) out.appendAssumeCapacity(p);
    }
    return out.items;
}

/// Whether `path` stays out of the block's `box` and touches nothing of another net than `net`:
/// not a point on its way, and with no corner on a wire.
fn free(b: Block, at: Pt, box: [4]i32, net: u32, path: []const Pt) bool {
    for (path[0 .. path.len - 1], path[1..]) |p, q| {
        const lo: Pt = .{ @min(p[0], q[0]), @min(p[1], q[1]) };
        const hi: Pt = .{ @max(p[0], q[0]), @max(p[1], q[1]) };
        const across = lo[0] <= box[2] and hi[0] >= box[0];
        if (across and lo[1] <= box[3] and hi[1] >= box[1]) return false;
        for (b.outside.pts.items) |x| if (x.net != net and onSeg(x.at, p, q)) return false;
        for (b.pins) |x| if (x.net != net and onSeg(moved(x.at, at), p, q)) return false;
    }
    for (path[1 .. path.len - 1]) |c| {
        for (b.outside.segs.items) |s| if (s.net != net and onSeg(c, s.a, s.b)) return false;
    }
    return true;
}

/// Draws back the wires of net `net` that end at nothing once the selection is gone, each to the
/// next thing on it: the new pins get wires of their own from there. `contacts` follow.
pub fn drawBack(
    a: Allocator,
    d: *const doc.Document,
    net: u32,
    contacts: *[]const Pt,
    outside: *Side,
    ops: *std.ArrayList(doc.Op),
) Allocator.Error!void {
    const own = try a.dupe(Pt, contacts.*);
    contacts.* = own;
    for (own) |*t| {
        const k = looseWire(net, t.*, outside) orelse continue;
        const s = outside.segs.items[k];
        const far = if (wiring.eql(s.a, t.*)) s.b else s.a;
        var stop = far;
        for (outside.pts.items) |p| if (p.net == net and wiring.onInterior(p.at, t.*, stop)) {
            stop = p.at;
        };
        const rec = try d.record(a, .at(.wires, s.row));
        // A wire that ends at nothing there either is all the net has, and one with attributes
        // (a bus) is not drawn anew.
        const alone = wiring.eql(stop, far) and countAt(net, far, outside) < 2;
        if (alone or rec.attrs.len > 0) continue;
        const target: doc.Target = .{ .kind = .wire, .key = rec.fields[0] };
        if (wiring.eql(stop, far)) {
            try ops.append(a, .{ .delete = target });
            _ = outside.segs.swapRemove(k);
            drop(net, far, outside);
        } else {
            const new = try scene.edit.wireRec(a, rec.fields[0], stop, far, rec.attrs);
            try ops.append(a, .{ .put = .{ .target = target, .rec = new } });
            outside.segs.items[k] = .{ .net = net, .a = stop, .b = far, .row = s.row };
            try outside.pts.append(a, .{ .net = net, .at = stop });
        }
        drop(net, t.*, outside);
        t.* = stop;
    }
}

/// The wire of net `net` that ends at `t`, when nothing else is there.
fn looseWire(net: u32, t: Pt, outside: *const Side) ?usize {
    if (countAt(net, t, outside) != 1) return null;
    for (outside.segs.items, 0..) |s, k| {
        if (s.net == net and (wiring.eql(s.a, t) or wiring.eql(s.b, t))) return k;
    }
    return null; // a pin or a label
}

/// How many things of net `net` are at `t`, a wire that runs through it one of them.
fn countAt(net: u32, t: Pt, outside: *const Side) usize {
    var n: usize = 0;
    for (outside.pts.items) |p| n += @intFromBool(p.net == net and wiring.eql(p.at, t));
    for (outside.segs.items) |s| {
        n += @intFromBool(s.net == net and wiring.onInterior(t, s.a, s.b));
    }
    return n;
}

/// Takes one point of net `net` at `t` away.
fn drop(net: u32, t: Pt, outside: *Side) void {
    for (outside.pts.items, 0..) |p, k| if (p.net == net and wiring.eql(p.at, t)) {
        _ = outside.pts.swapRemove(k);
        return;
    };
}

test "a block goes beside what stays, and its wires go round it" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A wire of net 1 that ends where the block would be, and one of net 2 above it.
    var outside: Side = .{};
    const u = UNIT;
    try outside.segs.appendSlice(a, &.{
        .{ .net = 1, .a = .{ -200 * u, 0 }, .b = .{ -20 * u, 0 } },
        .{ .net = 2, .a = .{ 0, -60 * u }, .b = .{ 200 * u, -60 * u } },
    });
    for (outside.segs.items) |s| try outside.pts.appendSlice(a, &.{
        .{ .net = s.net, .at = s.a }, .{ .net = s.net, .at = s.b },
    });
    const boxes = [_][4]i32{ .{ -200 * u, 0, -20 * u, 0 }, .{ 0, -60 * u, 200 * u, -60 * u } };
    const b: Block = .{
        .box = .{ -60 * u, -40 * u, 60 * u, 20 * u },
        .pins = &.{
            .{ .at = .{ -80 * u, 0 }, .net = 1, .parts = &.{&.{.{ -20 * u, 0 }}} },
            .{ .at = .{ 80 * u, 0 }, .net = 2, .parts = &.{&.{.{ 0, -60 * u }}} },
        },
        .outside = &outside,
        .boxes = &boxes,
    };
    const at = (try spot(a, b, .{ 0, 0 })).?;
    try t.expect(clear(b, at));
    for (b.pins) |p| {
        const w = (try way(a, b, at, p, p.parts[0])).?;
        try t.expect(wiring.eql(w[0], moved(p.at, at)));
        try t.expect(wiring.eql(w[w.len - 1], p.parts[0][0]));
        try t.expect(w.len == 1 or free(b, at, shifted(b.box, at), p.net, w));
    }
}
