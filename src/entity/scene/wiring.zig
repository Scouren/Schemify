//! Wire topology as `doc` op lists: connected-wire selection, align-to-grid, Manhattan routes,
//! connection points. Cutting is `cut.zig`, join/trim `join.zig`, stretch moves `stretch.zig`.
//!
//! Connectivity follows elab: objects connect where a connection point (instance pin, wire end,
//! label/port/noconn anchor) equals another or lies on a wire. Coordinates are `i32` milli-units;
//! everything lives in the caller's arena `a`. Allocation failure is the only error.

// tidy: allow-file(allocation-in-loop, missing-reserve) cold edit gestures: op, key and point
// lists grow in the caller's arena by what the selection holds
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const selection = @import("../selection/selection.zig");
const geometry = @import("geometry.zig");
const xrecord = @import("xrecord.zig");
const edit = @import("edit.zig");

const Document = doc.Document;
const Project = doc.project.Project;
const DocHandle = doc.open.DocHandle;
const Op = doc.Op;
const ObjKey = selection.ObjKey;
const Pt = [2]i32;

/// Whether a `connected` walk continues through a junction.
pub const Junctions = enum(u8) {
    /// Through every point.
    cross,
    /// Not through a point where three or more wire ends meet or a T joins (xschem
    /// Ctrl+right button).
    stop,
};

/// World positions of the interface pins of instance row `i`, in pin order (none when
/// its cell does not resolve).
pub fn instPins(a: Allocator, p: *const Project, h: DocHandle, d: *const Document, i: usize) ![]Pt {
    const inst = d.instances.get(i);
    const row = p.resolve(h, d.strings.get(inst.cell)) catch return &.{};
    const iface = p.interface(row) orelse return &.{};
    const xs = iface.pins.items(.x);
    const ys = iface.pins.items(.y);
    assert(xs.len == ys.len);
    const out = try a.alloc(Pt, xs.len);
    for (out, xs, ys) |*o, x, y| o.* = geometry.place(inst.orient, .{ inst.x, inst.y }, .{ x, y });
    return out;
}

/// Whether `p` lies on segment `a`–`b`, end points excluded (exact integer test).
pub fn onInterior(p: Pt, a: Pt, b: Pt) bool {
    if (eql(p, a) or eql(p, b)) return false;
    const px: i64 = p[0];
    const py: i64 = p[1];
    const ax: i64 = a[0];
    const ay: i64 = a[1];
    const bx: i64 = b[0];
    const by: i64 = b[1];
    const cross = @as(i128, bx - ax) * (py - ay) - @as(i128, by - ay) * (px - ax);
    return cross == 0 and px >= @min(ax, bx) and px <= @max(ax, bx) and
        py >= @min(ay, by) and py <= @max(ay, by);
}

/// The points of a wire from `p` to `q` routed by Manhattan `mode` (0 straight, 1
/// horizontal first, 2 vertical first), repeated points dropped. Returns the count.
pub fn route(p: Pt, q: Pt, mode: u8, out: *[3]Pt) usize {
    assert(mode <= 2);
    const bend = p[0] != q[0] and p[1] != q[1];
    var pts: [3]Pt = .{ p, q, q };
    var n: usize = 2;
    if (bend and mode != 0) {
        pts = .{ p, if (mode == 1) .{ q[0], p[1] } else .{ p[0], q[1] }, q };
        n = 3;
    }
    var k: usize = 0;
    for (pts[0..n]) |x| {
        if (k > 0 and eql(out[k - 1], x)) continue;
        out[k] = x;
        k += 1;
    }
    assert(k >= 1);
    assert(k <= 3);
    return k;
}

/// The wires, labels and ports reachable from `seeds` through shared points (wire ends,
/// anchors, seed instances' pins; a T joins a wire end to another wire's interior), across
/// or up to junctions as `j` says; sorted, distinct, seeds included. O(visited × W).
pub fn connected(
    a: Allocator,
    p: *const Project,
    h: DocHandle,
    seeds: []const ObjKey,
    j: Junctions,
) ![]ObjKey {
    const d = p.doc(h) orelse return &.{};
    const w = d.wires.slice();
    const n = w.len;
    const at = try endIndex(a, d);
    const seen = try a.alloc(bool, n);
    @memset(seen, false);
    var queue: std.ArrayList(Pt) = .empty;
    for (seeds) |k| try queue.appendSlice(a, try pointsOf(a, p, h, d, k));
    var visited: std.AutoHashMapUnmanaged(Pt, void) = .empty;
    const bound = at.len + queue.items.len + 1;
    var here: std.ArrayList(u32) = .empty;
    while (queue.pop()) |pt| { // bounded: each point expands once, each wire is marked once
        const gop = try visited.getOrPut(a, pt);
        if (gop.found_existing) continue;
        here.clearRetainingCapacity();
        for (rowsAt(at, pt)) |e| try here.append(a, e.row);
        const ends_here = here.items.len;
        for (0..n) |r| if (onInterior(
            pt,
            end(w, r, 0),
            end(w, r, 1),
        )) try here.append(a, @intCast(r));
        const junction = ends_here + 2 * (here.items.len - ends_here) >= 3;
        if (j == .stop and junction and visited.count() != 1) continue;
        for (here.items) |r| {
            if (seen[r]) continue;
            seen[r] = true;
            const e0 = end(w, r, 0);
            const e1 = end(w, r, 1);
            try queue.appendSlice(a, &.{ e0, e1 });
            for (at) |e| if (onInterior(e.p, e0, e1)) try queue.append(a, e.p);
        }
        assert(visited.count() <= bound);
    }
    return keysReached(a, d, seeds, seen, &visited);
}

/// Snaps every coordinate of the records `sel` (every rank-3 object when empty) to
/// multiples of `step` (xschem Alt+U); a wire that collapses to a point is deleted.
pub fn alignGrid(a: Allocator, d: *const Document, sel: []const ObjKey, step: i32) ![]Op {
    assert(step > 0);
    const keys = if (sel.len == 0) try edit.schematicKeys(a, d) else sel;
    const recs = try edit.selectedRecords(a, d, keys);
    var ops: std.ArrayList(Op) = try .initCapacity(a, recs.len);
    for (recs) |s| {
        var rec = try s.rec.clone(a);
        const f = rec.fields;
        const lo: usize, const hi: usize = switch (rec.kind) {
            .wire => .{ 1, 5 },
            .label, .port, .text, .noconn => .{ 1, 3 },
            .pin => .{ 2, 4 },
            .line, .rect => .{ 0, 4 },
            .circle, .arc, .stext => .{ 0, 2 },
            .poly => .{ 0, f.len },
            .shape => if (f.len > 1 and (std.mem.eql(u8, f[1], "arc") or
                std.mem.eql(u8, f[1], "circle"))) .{ 2, 4 } else .{ 2, f.len },
            .inst => blk: {
                for (rec.attrs) |*at| if (std.mem.eql(u8, at.key, "at")) {
                    for (at.values[0..@min(2, at.values.len)]) |*v| try snapSlot(a, v, step);
                    break;
                };
                break :blk .{ 0, 0 };
            },
            else => .{ 0, 0 },
        };
        for (lo..@min(hi, f.len)) |i| try snapSlot(a, &f[i], step);
        if (rec.eql(&s.rec)) continue;
        if (rec.kind == .wire and eql(recPt(&rec, 1), recPt(&rec, 3))) {
            ops.appendAssumeCapacity(.{ .delete = s.target });
        } else ops.appendAssumeCapacity(.{ .put = .{ .target = s.target, .rec = rec } });
    }
    assert(ops.items.len <= recs.len);
    return ops.items;
}

/// The connection points of object `key`: an instance's pins, a wire's ends, a label's,
/// port's or noconn's anchor; none for the rest.
pub fn pointsOf(
    a: Allocator,
    p: *const Project,
    h: DocHandle,
    d: *const Document,
    key: ObjKey,
) ![]Pt {
    const loc = edit.locOf(d, key) orelse return &.{};
    const r = loc.row;
    const out: []const Pt = switch (key.table()) {
        .instances => return instPins(a, p, h, d, r),
        .wires => &.{ end(d.wires.slice(), r, 0), end(d.wires.slice(), r, 1) },
        .labels => &.{.{ d.labels.items(.x)[r], d.labels.items(.y)[r] }},
        .ports => &.{.{ d.ports.items(.x)[r], d.ports.items(.y)[r] }},
        .noconns => &.{.{ d.noconns.items(.x)[r], d.noconns.items(.y)[r] }},
        else => &.{},
    };
    return a.dupe(Pt, out);
}

/// Every connection point of objects not in `sel` (sorted) that a wire does not carry:
/// instance pins and label/port/noconn anchors; sorted, distinct.
pub fn fixedPoints(
    a: Allocator,
    p: *const Project,
    h: DocHandle,
    d: *const Document,
    sel: []const ObjKey,
) ![]Pt {
    var out: std.ArrayList(Pt) = .empty;
    for (d.instances.items(.id), 0..) |id, i| {
        if (!has(
            sel,
            .init(.instances, @backingInt(id)),
        )) try out.appendSlice(a, try instPins(a, p, h, d, i));
    }
    inline for (.{ .labels, .ports, .noconns }) |t| {
        const rows = d.tableConst(t);
        for (rows.items(.id), rows.items(.x), rows.items(.y)) |id, x, y| {
            if (!has(sel, .init(t, @backingInt(id)))) try out.append(a, .{ x, y });
        }
    }
    std.mem.sort(Pt, out.items, {}, ptLess);
    return dedup(out.items);
}

/// The point at fields `i, i + 1` of `rec` (`minInt` where a field is missing or bad).
pub fn recPt(rec: *const doc.RecordBuf, i: usize) Pt {
    var out: Pt = .{ std.math.minInt(i32), std.math.minInt(i32) };
    for (0..2) |k| {
        if (i + k < rec.fields.len) out[k] = xrecord.readCoord(rec.fields[i + k]) orelse out[k];
    }
    assert(rec.kind != .unknown);
    return out;
}

/// End `k` (0 or 1) of wire row `r`.
pub fn end(w: anytype, r: usize, k: u1) Pt {
    assert(r < w.len);
    return if (k == 0) .{ w.items(.x1)[r], w.items(.y1)[r] } else .{
        w.items(.x2)[r],
        w.items(.y2)[r],
    };
}

/// The tuple order on points.
pub const ptLess = geometry.ptLess;

/// Whether two points are equal.
pub fn eql(p: Pt, q: Pt) bool {
    return p[0] == q[0] and p[1] == q[1];
}

/// Whether sorted `pts` holds `p`.
pub fn contains(pts: []const Pt, p: Pt) bool {
    return std.sort.binarySearch(Pt, pts, p, ptOrder) != null;
}

/// Drops repeats from sorted `pts` in place.
pub fn dedup(pts: []Pt) []Pt {
    var k: usize = 0;
    for (pts) |x| {
        if (k > 0 and eql(pts[k - 1], x)) continue;
        pts[k] = x;
        k += 1;
    }
    return pts[0..k];
}

/// Whether sorted `sel` holds `k`.
pub fn has(sel: []const ObjKey, k: ObjKey) bool {
    return std.sort.binarySearch(ObjKey, sel, k, keyOrder) != null;
}

/// A copy of `keys`, sorted and distinct.
pub fn sortedKeys(a: Allocator, keys: []const ObjKey) ![]ObjKey {
    const out = try a.dupe(ObjKey, keys);
    std.mem.sort(ObjKey, out, {}, ObjKey.lessThan);
    var k: usize = 0;
    for (out) |x| {
        if (k > 0 and out[k - 1] == x) continue;
        out[k] = x;
        k += 1;
    }
    return out[0..k];
}

const End = struct { p: Pt, row: u32 };

/// Every wire end with its row, sorted.
fn endIndex(a: Allocator, d: *const Document) ![]End {
    const w = d.wires.slice();
    const out = try a.alloc(End, 2 * w.len);
    for (0..w.len) |r| {
        out[2 * r] = .{ .p = end(w, r, 0), .row = @intCast(r) };
        out[2 * r + 1] = .{ .p = end(w, r, 1), .row = @intCast(r) };
    }
    std.mem.sort(End, out, {}, endLess);
    return out;
}

fn rowsAt(at: []const End, p: Pt) []const End {
    const lo = std.sort.partitionPoint(End, at, p, struct {
        fn f(q: Pt, e: End) bool {
            return ptLess({}, e.p, q);
        }
    }.f);
    var hi = lo;
    while (hi < at.len and eql(at[hi].p, p)) hi += 1;
    return at[lo..hi];
}

/// The reached wires, the labels and ports on a visited point or a reached wire, and the
/// seeds; sorted, distinct.
fn keysReached(
    a: Allocator,
    d: *const Document,
    seeds: []const ObjKey,
    seen: []const bool,
    visited: *const std.AutoHashMapUnmanaged(Pt, void),
) ![]ObjKey {
    const w = d.wires.slice();
    var out: std.ArrayList(ObjKey) = .empty;
    for (seen, w.items(.id)) |s, id| if (s) try out.append(a, .init(.wires, @backingInt(id)));
    inline for (.{ .labels, .ports }) |t| {
        const rows = d.tableConst(t);
        for (rows.items(.id), rows.items(.x), rows.items(.y)) |id, x, y| {
            const pt: Pt = .{ x, y };
            const on = visited.contains(pt) or for (0..w.len) |r| {
                if (seen[r] and onInterior(pt, end(w, r, 0), end(w, r, 1))) break true;
            } else false;
            if (on) try out.append(a, .init(t, @backingInt(id)));
        }
    }
    try out.appendSlice(a, seeds);
    return sortedKeys(a, out.items);
}

fn snapSlot(a: Allocator, slot: *[]const u8, step: i32) !void {
    const v = xrecord.readCoord(slot.*) orelse return;
    slot.* = try xrecord.coord(a, xrecord.snap(@floatFromInt(v), step));
}

fn endLess(_: void, x: End, y: End) bool {
    if (!eql(x.p, y.p)) return ptLess({}, x.p, y.p);
    return x.row < y.row;
}

fn ptOrder(p: Pt, q: Pt) std.math.Order {
    if (p[0] != q[0]) return std.math.order(p[0], q[0]);
    return std.math.order(p[1], q[1]);
}

fn keyOrder(x: ObjKey, y: ObjKey) std.math.Order {
    return std.math.order(@backingInt(x), @backingInt(y));
}

test "interior points exclude ends and off-line points; routes are L shapes" {
    try std.testing.expect(onInterior(.{ 5, 0 }, .{ 0, 0 }, .{ 10, 0 }));
    try std.testing.expect(!onInterior(.{ 0, 0 }, .{ 0, 0 }, .{ 10, 0 }));
    try std.testing.expect(!onInterior(.{ 5, 1 }, .{ 0, 0 }, .{ 10, 0 }));
    try std.testing.expect(!onInterior(.{ 11, 0 }, .{ 0, 0 }, .{ 10, 0 }));
    try std.testing.expect(onInterior(.{ 2, 2 }, .{ 0, 0 }, .{ 4, 4 }));
    var out: [3]Pt = undefined;
    try std.testing.expectEqual(@as(usize, 3), route(.{ 0, 0 }, .{ 5, 5 }, 1, &out));
    try std.testing.expectEqual(Pt{ 5, 0 }, out[1]);
    try std.testing.expectEqual(@as(usize, 3), route(.{ 0, 0 }, .{ 5, 5 }, 2, &out));
    try std.testing.expectEqual(Pt{ 0, 5 }, out[1]);
    try std.testing.expectEqual(@as(usize, 2), route(.{ 0, 0 }, .{ 5, 0 }, 1, &out));
    try std.testing.expectEqual(@as(usize, 1), route(.{ 1, 1 }, .{ 1, 1 }, 0, &out));
}
