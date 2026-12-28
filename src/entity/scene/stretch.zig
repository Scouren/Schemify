//! Stretch moves: a moved selection drags the wire ends attached to it, and "kissing" points (a pin
//! touching another without a wire) get new wires, routed by Manhattan mode. Ops live in the
//! caller's arena `a`. Allocation failure is the only error.

// tidy: allow-file(allocation-in-loop, missing-reserve) cold edit gestures: op, key and point
// lists grow in the caller's arena by what the selection holds
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const selection = @import("../selection/selection.zig");
const edit = @import("edit.zig");
const wiring = @import("wiring.zig");
const xrecord = @import("xrecord.zig");
const Xform = xrecord.Xform;

const Project = doc.project.Project;
const DocHandle = doc.open.DocHandle;
const Op = doc.Op;
const ObjKey = selection.ObjKey;
const Pt = [2]i32;

/// Wires one stretch may add (kissing wires and L corners) per selected object.
const ADDED_PER_OBJECT = 64;

/// What a move carries.
pub const Moved = struct {
    /// Objects moved whole.
    sel: []const ObjKey,
    /// Selected ends of partially selected wires; a row whose point is not an end of its
    /// wire is ignored.
    ends: []const selection.End = &.{},
    /// Unselected wires with an end on a moved connection point follow it.
    follow: bool,
    /// Also adds a wire wherever a moved point touched an unselected pin, anchor or wire;
    /// needs `follow`.
    kiss: bool = false,
    /// The Manhattan mode added legs are routed by (0 straight, 1 horizontal first, 2
    /// vertical first).
    manhattan: u8 = 0,
};

/// A stretch's ops (the moved selection, then the stretched and added wires) and the
/// wires it stretched or added (sorted, distinct).
const Stretched = struct { ops: []Op = &.{}, wires: []ObjKey = &.{} };

/// Moves `m.sel` through translation `x` and keeps it connected: an unselected wire with
/// an end on a moved point gets that end moved (both: the wire moves; an L by
/// `m.manhattan` when it turns diagonal; deleted when it shrinks to a point); with
/// `m.kiss`, each moved point that touched an unselected pin, anchor or wire interior gets
/// a wire from its old to its new place. Asserts `x` translates and `kiss` implies
/// `follow`.
pub fn stretch(
    a: Allocator,
    p: *const Project,
    h: DocHandle,
    m: Moved,
    x: Xform,
    ids: *edit.Ids,
) !Stretched {
    assert(xrecord.isTranslation(x));
    assert(m.follow or !m.kiss);
    assert(m.manhattan <= 2);
    const d = p.doc(h) orelse return .{};
    var out: Out = .{
        .a = a,
        .d = d,
        .ids = ids,
        .budget = ADDED_PER_OBJECT * @max(m.sel.len + m.ends.len, 1),
        .x = x,
        .manhattan = m.manhattan,
    };
    try out.ops.appendSlice(a, try edit.transform(a, d, m.sel, x));
    const sel = try wiring.sortedKeys(a, m.sel);
    const moved = try movedPoints(a, p, h, m);
    const w = d.wires.slice();
    for (0..w.len) |r| {
        const key: ObjKey = .init(.wires, @backingInt(w.items(.id)[r]));
        if (wiring.has(sel, key)) continue;
        const m0 = wiring.contains(moved, wiring.end(w, r, 0));
        const m1 = wiring.contains(moved, wiring.end(w, r, 1));
        if (!m0 and !m1) continue;
        try out.wires.append(a, key);
        try out.follow(r, @as(u2, @intFromBool(m0)) | (@as(u2, @intFromBool(m1)) << 1));
    }
    if (m.kiss) try kiss(&out, p, h, sel, moved);
    assert(out.added <= out.budget + 2);
    return .{ .ops = out.ops.items, .wires = try wiring.sortedKeys(a, out.wires.items) };
}

/// A stretch under way: its ops, the wires it touched, and the legs it may still add.
const Out = struct {
    a: Allocator,
    d: *const doc.Document,
    ids: *edit.Ids,
    budget: usize,
    x: Xform,
    manhattan: u8,
    added: usize = 0,
    ops: std.ArrayList(Op) = .empty,
    wires: std.ArrayList(ObjKey) = .empty,

    /// Wire row `r` follows its moved ends (`moved` bit 0: end 0, bit 1: end 1).
    fn follow(o: *Out, r: usize, moved: u2) !void {
        assert(moved != 0);
        const m0 = moved & 1 != 0;
        const m1 = moved & 2 != 0;
        const x = o.x;
        const manhattan = o.manhattan;
        const w = o.d.wires.slice();
        var rec = try o.d.record(o.a, .{ .table = .wires, .row = @intCast(r) });
        const target: doc.Target = .{ .kind = .wire, .key = rec.fields[0] };
        if (m0 and m1) {
            if (!try xrecord.transform(o.a, &rec, x)) return;
            return o.ops.append(o.a, .{ .put = .{ .target = target, .rec = rec } });
        }
        const e0 = wiring.end(w, r, 0);
        const e1 = wiring.end(w, r, 1);
        var legs: [3]Pt = undefined;
        const n = wiring.route(
            if (m0) e1 else e0,
            xrecord.point(x, if (m0) e0 else e1),
            manhattan,
            &legs,
        );
        if (n < 2) return o.ops.append(o.a, .{ .delete = target });
        const first = try edit.wireRec(o.a, rec.fields[0], legs[0], legs[1], rec.attrs);
        try o.ops.append(o.a, .{ .put = .{ .target = target, .rec = first } });
        for (1..n - 1) |k| if (o.added < o.budget) try o.leg(legs[k], legs[k + 1], rec.attrs);
        assert(o.added <= o.budget);
    }

    /// Inserts a new wire from `p` to `q` with a fresh id.
    fn leg(o: *Out, p: Pt, q: Pt, attrs: []doc.record.Attr) !void {
        const id = try o.ids.draw(o.d);
        const rec = try edit.wireRec(o.a, id.text, p, q, attrs);
        try o.ops.append(o.a, .{ .insert = .{ .rec = rec } });
        try o.wires.append(o.a, .init(.wires, id.key));
        o.added += 1;
    }
};

/// The moved connection points: the selection's (with `follow`) and the partial ends
/// that are ends of their wire; sorted, distinct.
fn movedPoints(a: Allocator, p: *const Project, h: DocHandle, m: Moved) ![]Pt {
    const d = p.doc(h).?;
    const w = d.wires.slice();
    var moved: std.ArrayList(Pt) = .empty;
    if (m.follow) for (m.sel) |k| try moved.appendSlice(a, try wiring.pointsOf(a, p, h, d, k));
    for (m.ends) |e| {
        assert(e.obj.table() == .wires);
        const loc = edit.locOf(d, e.obj) orelse continue; // deleted since it was selected
        const at_end = wiring.eql(e.at, wiring.end(w, loc.row, 0)) or
            wiring.eql(e.at, wiring.end(w, loc.row, 1));
        if (at_end) try moved.append(a, e.at);
    }
    std.mem.sort(Pt, moved.items, {}, wiring.ptLess);
    return wiring.dedup(moved.items);
}

/// The kissing wires: from each moved point that touched an unselected pin, anchor or
/// wire interior to its new place.
fn kiss(
    o: *Out,
    p: *const Project,
    h: DocHandle,
    sel: []const ObjKey,
    moved: []const Pt,
) !void {
    const x = o.x;
    const manhattan = o.manhattan;
    const fixed = try wiring.fixedPoints(o.a, p, h, o.d, sel);
    const w = o.d.wires.slice();
    var legs: [3]Pt = undefined;
    for (moved) |q| {
        const to = xrecord.point(x, q);
        if (wiring.eql(to, q) or o.added >= o.budget) continue;
        const touches = wiring.contains(fixed, q) or for (0..w.len) |r| {
            const key: ObjKey = .init(.wires, @backingInt(w.items(.id)[r]));
            if (wiring.has(sel, key)) continue;
            if (wiring.onInterior(q, wiring.end(w, r, 0), wiring.end(w, r, 1))) break true;
        } else false;
        if (!touches) continue;
        const n = wiring.route(q, to, manhattan, &legs);
        for (0..n -| 1) |k| try o.leg(legs[k], legs[k + 1], &.{});
    }
    assert(o.added <= o.budget + 2);
}
