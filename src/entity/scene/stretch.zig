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
    /// Unselected wires with an end on a moved connection point follow it, and a moved point
    /// in the middle of one that does not is wired to its old place.
    follow: bool,
    /// Also adds a wire wherever a moved point touched an unselected pin or anchor; needs
    /// `follow`.
    kiss: bool = false,
    /// The Manhattan mode added legs are routed by (0 straight, 1 horizontal first, 2
    /// vertical first, `RIGHT_ANGLED`).
    manhattan: u8 = 0,
};

/// The Manhattan mode that bends each wire the way it ran: along its old line first, or across it
/// when that would run into another connection point.
pub const RIGHT_ANGLED = 3;

/// A stretch's ops (the moved selection, then the stretched and added wires) and the
/// wires it stretched or added (sorted, distinct).
pub const Stretched = struct { ops: []Op = &.{}, wires: []ObjKey = &.{} };

/// Moves `m.sel` through translation `x` and keeps it connected: an unselected wire with
/// an end on a moved point gets that end moved (both: the wire moves; an L by
/// `m.manhattan` when it turns diagonal; deleted when it shrinks to a point), and keeps the
/// points it was tapped at: the part up to the last tap that stays put stays with it. A moved
/// point that touched the middle of another unselected wire, and with `m.kiss` an unselected pin
/// or anchor, gets a wire from its old to its new place. Asserts `x` translates and `kiss`
/// implies `follow`.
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
    assert(m.manhattan <= RIGHT_ANGLED);
    const d = p.doc(h) orelse return .{};
    const sel = try wiring.sortedKeys(a, m.sel);
    const moved = try movedPoints(a, p, h, m);
    const fixed = try wiring.fixedPoints(a, p, h, d, sel);
    var out: Out = .{
        .a = a,
        .d = d,
        .ids = ids,
        .budget = ADDED_PER_OBJECT * @max(m.sel.len + m.ends.len, 1),
        .x = x,
        .manhattan = m.manhattan,
        .fixed = fixed,
        .moved = moved,
        .stay = try stayingPoints(a, d, sel, moved, fixed),
    };
    try out.ops.appendSlice(a, try edit.transform(a, d, m.sel, x));
    const w = d.wires.slice();
    for (0..w.len) |r| {
        const key: ObjKey = .init(.wires, @backingInt(w.items(.id)[r]));
        if (wiring.has(sel, key)) continue;
        const m0 = wiring.contains(moved, wiring.end(w, r, 0));
        const m1 = wiring.contains(moved, wiring.end(w, r, 1));
        if (!m0 and !m1) continue;
        try out.wires.append(a, key);
        try out.follow(r);
    }
    if (m.follow) try reach(&out, sel, m.kiss);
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
    /// The unselected pins and anchors; every moved point; and every point that stays where it
    /// is, wire ends too (`stayingPoints`). Each sorted, distinct.
    fixed: []const Pt,
    moved: []const Pt,
    stay: []const Pt,
    added: usize = 0,
    ops: std.ArrayList(Op) = .empty,
    wires: std.ArrayList(ObjKey) = .empty,

    /// Wire row `r`, with an end on a moved point, follows: it becomes the path through its ends
    /// and taps where the move puts them. The first leg keeps the wire's id.
    fn follow(o: *Out, r: usize) !void {
        const w = o.d.wires.slice();
        const rec = try o.d.record(o.a, .{ .table = .wires, .row = @intCast(r) });
        const target: doc.Target = .{ .kind = .wire, .key = rec.fields[0] };
        const e0 = wiring.end(w, r, 0);
        const e1 = wiring.end(w, r, 1);
        // From the end that stays, when one does.
        const back = wiring.contains(o.moved, e0);
        const path = if (back) try o.pathOf(e1, e0) else try o.pathOf(e0, e1);
        if (path.len < 2) return o.ops.append(o.a, .{ .delete = target });
        const first = try edit.wireRec(o.a, rec.fields[0], path[0], path[1], rec.attrs);
        try o.ops.append(o.a, .{ .put = .{ .target = target, .rec = first } });
        for (path[1 .. path.len - 1], path[2..]) |p, q| {
            if (o.added < o.budget) try o.leg(p, q, rec.attrs);
        }
        assert(o.added <= o.budget);
    }

    /// The path of the wire from `e0` to `e1` after the move, without points it runs straight
    /// through; one point when it shrank to nothing.
    fn pathOf(o: *Out, e0: Pt, e1: Pt) ![]Pt {
        const Tap = struct { at: Pt, moved: bool };
        var taps: std.ArrayList(Tap) = .empty;
        for ([_]Pt{ e0, e1 }) |p| {
            try taps.append(o.a, .{ .at = p, .moved = wiring.contains(o.moved, p) });
        }
        for (o.stay) |p| if (wiring.onInterior(p, e0, e1)) {
            try taps.append(o.a, .{ .at = p, .moved = false });
        };
        for (o.moved) |p| if (wiring.onInterior(p, e0, e1) and !wiring.contains(o.stay, p)) {
            try taps.append(o.a, .{ .at = p, .moved = true });
        };
        // Along the wire: its ends are in point order, so its points are too, either way round.
        const back = wiring.ptLess({}, e1, e0);
        std.mem.sort(Tap, taps.items, back, struct {
            fn less(rev: bool, p: Tap, q: Tap) bool {
                return if (rev) wiring.ptLess({}, q.at, p.at) else wiring.ptLess({}, p.at, q.at);
            }
        }.less);
        var path: std.ArrayList(Pt) = .empty;
        for (taps.items, 0..) |t, i| {
            const to = if (t.moved) xrecord.point(o.x, t.at) else t.at;
            if (i > 0 and taps.items[i - 1].moved != t.moved) {
                const from = path.items[path.items.len - 1];
                const corner = if (t.moved) o.bend(from, to, e0, e1) else o.bend(to, from, e0, e1);
                if (corner) |c| try add(o.a, &path, c);
            }
            try add(o.a, &path, to);
        }
        assert(path.items.len > 0);
        return path.items;
    }

    /// Where the leg from staying point `p` to moved point `q` of the wire that ran from `e0` to
    /// `e1` bends; null: it is straight.
    fn bend(o: *const Out, p: Pt, q: Pt, e0: Pt, e1: Pt) ?Pt {
        if (p[0] == q[0] or p[1] == q[1] or o.manhattan == 0) return null;
        const along: Pt = .{ q[0], p[1] };
        const down: Pt = .{ p[0], q[1] };
        if (o.manhattan != RIGHT_ANGLED) return if (o.manhattan == 1) along else down;
        const wide = @abs(@as(i64, q[0]) - p[0]) >= @abs(@as(i64, q[1]) - p[1]);
        const flat = if (e0[1] == e1[1]) true else if (e0[0] == e1[0]) false else wide;
        const first, const second = if (flat) .{ along, down } else .{ down, along };
        const hits = o.runsInto(p, first, q, e0, e1);
        return if (hits and !o.runsInto(p, second, q, e0, e1)) second else first;
    }

    /// Whether the legs `p` to `c` to `q` touch a connection point the wire from `e0` to `e1` did
    /// not have.
    fn runsInto(o: *const Out, p: Pt, c: Pt, q: Pt, e0: Pt, e1: Pt) bool {
        for ([_][]const Pt{ o.stay, o.moved }, [_]bool{ false, true }) |pts, shifted| {
            for (pts) |t| {
                const own = wiring.eql(t, e0) or wiring.eql(t, e1) or wiring.onInterior(t, e0, e1);
                if (own) continue;
                const at = if (shifted) xrecord.point(o.x, t) else t;
                if (wiring.eql(at, c) or wiring.onInterior(at, p, c) or
                    wiring.onInterior(at, c, q)) return true;
            }
        }
        return false;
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

/// Appends `p` to `path`, which keeps no repeated point and none it runs straight through.
fn add(a: Allocator, path: *std.ArrayList(Pt), p: Pt) !void {
    const n = path.items.len;
    if (n > 0 and wiring.eql(path.items[n - 1], p)) return;
    if (n > 1 and wiring.onInterior(path.items[n - 1], path.items[n - 2], p)) {
        path.items[n - 1] = p;
    } else try path.append(a, p);
}

/// The points that stay where they are: `fixed` and the ends of the wires not in `sel`, but for
/// those that move with their wire; sorted, distinct.
fn stayingPoints(
    a: Allocator,
    d: *const doc.Document,
    sel: []const ObjKey,
    moved: []const Pt,
    fixed: []const Pt,
) ![]Pt {
    const w = d.wires.slice();
    var out: std.ArrayList(Pt) = try .initCapacity(a, fixed.len + 2 * w.len);
    out.appendSliceAssumeCapacity(fixed);
    for (0..w.len) |r| {
        if (wiring.has(sel, .init(.wires, @backingInt(w.items(.id)[r])))) continue;
        for ([_]Pt{ wiring.end(w, r, 0), wiring.end(w, r, 1) }) |p| {
            if (!wiring.contains(moved, p)) out.appendAssumeCapacity(p);
        }
    }
    std.mem.sort(Pt, out.items, {}, wiring.ptLess);
    return wiring.dedup(out.items);
}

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

/// The wires from each moved point's old to its new place: one in the middle of an unselected wire
/// that did not carry it along, and with `kiss` one that touched an unselected pin or anchor.
fn reach(o: *Out, sel: []const ObjKey, kiss: bool) !void {
    const w = o.d.wires.slice();
    for (o.moved) |q| {
        const to = xrecord.point(o.x, q);
        if (wiring.eql(to, q) or o.added >= o.budget) continue;
        const shared = wiring.contains(o.fixed, q);
        const touches = (kiss and shared) or for (0..w.len) |r| {
            const key: ObjKey = .init(.wires, @backingInt(w.items(.id)[r]));
            if (wiring.has(sel, key)) continue;
            const e0 = wiring.end(w, r, 0);
            const e1 = wiring.end(w, r, 1);
            if (!wiring.onInterior(q, e0, e1)) continue;
            // A wire that followed took the point along, unless something else holds it there.
            const followed = wiring.contains(o.moved, e0) or wiring.contains(o.moved, e1);
            if (!followed or shared) break true;
        } else false;
        if (!touches) continue;
        const c = o.bend(q, to, q, to);
        if (c) |k| try o.leg(q, k, &.{});
        try o.leg(c orelse q, to, &.{});
    }
    assert(o.added <= o.budget + 2);
}
