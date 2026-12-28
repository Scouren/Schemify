//! Cutting wires: at given points (`breakAt`) and through the pins of selected instances
//! (`removeThrough`). Ops live in the caller's arena `a`. Allocation failure is the only error.

// tidy: allow-file(allocation-in-loop, missing-reserve) cold edit gestures: op, key and point
// lists grow in the caller's arena by what the selection holds
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const selection = @import("../selection/selection.zig");
const edit = @import("edit.zig");
const wiring = @import("wiring.zig");

const Document = doc.Document;
const Project = doc.project.Project;
const DocHandle = doc.open.DocHandle;
const Op = doc.Op;
const ObjKey = selection.ObjKey;
const Pt = [2]i32;

/// Cuts every wire with one of `points` strictly inside it into pieces ending there: per
/// cut wire a put of its first piece and an insert per further piece.
pub fn breakAt(a: Allocator, d: *const Document, points: []const Pt, ids: *edit.Ids) ![]Op {
    const w = d.wires.slice();
    var ops: std.ArrayList(Op) = .empty;
    var chain: std.ArrayList(Pt) = .empty;
    var cut: usize = 0;
    for (0..w.len) |r| {
        const p0 = wiring.end(w, r, 0);
        const p1 = wiring.end(w, r, 1);
        chain.clearRetainingCapacity();
        for (points) |p| if (wiring.onInterior(p, p0, p1)) try chain.append(a, p);
        if (chain.items.len == 0) continue;
        const Order = struct {
            from: Pt,
            fn dist(o: @This(), p: Pt) u64 {
                return @abs(@as(i64, p[0]) - o.from[0]) + @abs(@as(i64, p[1]) - o.from[1]);
            }
            fn less(o: @This(), x: Pt, y: Pt) bool {
                if (o.dist(x) != o.dist(y)) return o.dist(x) < o.dist(y);
                return wiring.ptLess({}, x, y);
            }
        };
        std.mem.sort(Pt, chain.items, Order{ .from = p0 }, Order.less);
        chain.items.len = wiring.dedup(chain.items).len;
        try chain.insert(a, 0, p0);
        try chain.append(a, p1);
        assert(chain.items.len >= 3);
        cut += 1;
        const rec = try d.record(a, .{ .table = .wires, .row = @intCast(r) });
        try ops.append(a, .{ .put = .{
            .target = .{ .kind = .wire, .key = rec.fields[0] },
            .rec = try edit.wireRec(a, rec.fields[0], chain.items[0], chain.items[1], rec.attrs),
        } });
        for (1..chain.items.len - 1) |k| {
            const id = try ids.draw(d);
            const leg = try edit.wireRec(a, id.text, chain.items[k], chain.items[k + 1], rec.attrs);
            try ops.append(a, .{ .insert = .{ .rec = leg } });
        }
    }
    assert(ops.items.len >= 2 * cut);
    assert(cut <= w.len);
    return ops.items;
}

/// Xschem "Remove wires running through selected inst. pins": cuts wires at the pins of
/// the selected instances, then deletes every piece (and uncut wire) whose two ends are
/// pins of one selected instance.
pub fn removeThrough(
    a: Allocator,
    p: *const Project,
    h: DocHandle,
    sel: []const ObjKey,
    ids: *edit.Ids,
) ![]Op {
    const d = p.doc(h) orelse return &.{};
    var per: std.ArrayList([]Pt) = .empty;
    var all: std.ArrayList(Pt) = .empty;
    for (sel) |k| {
        if (k.table() != .instances) continue;
        const pts = try wiring.pointsOf(a, p, h, d, k);
        try all.appendSlice(a, pts); // order is free: breakAt sorts per wire
        std.mem.sort(Pt, pts, {}, wiring.ptLess);
        try per.append(a, pts);
    }
    const Short = struct {
        per: []const []Pt,
        fn across(s: @This(), x: Pt, y: Pt) bool {
            for (s.per) |pins| if (wiring.contains(pins, x) and wiring.contains(
                pins,
                y,
            )) return true;
            return false;
        }
    };
    const short: Short = .{ .per = per.items };
    const cut = try breakAt(a, d, all.items, ids);
    var ops: std.ArrayList(Op) = try .initCapacity(a, cut.len);
    var cut_ids: std.StringHashMapUnmanaged(void) = .empty;
    for (cut) |op| switch (op) {
        .put => |x| {
            try cut_ids.put(a, x.rec.fields[0], {});
            if (short.across(wiring.recPt(&x.rec, 1), wiring.recPt(&x.rec, 3))) {
                ops.appendAssumeCapacity(.{ .delete = x.target });
            } else ops.appendAssumeCapacity(op);
        },
        .insert => |x| if (!short.across(wiring.recPt(&x.rec, 1), wiring.recPt(&x.rec, 3))) {
            ops.appendAssumeCapacity(op);
        },
        else => ops.appendAssumeCapacity(op),
    };
    const w = d.wires.slice();
    for (0..w.len) |r| {
        const id = try w.items(.id)[r].dupe(a, &d.strings);
        if (cut_ids.contains(id)) continue;
        if (short.across(wiring.end(w, r, 0), wiring.end(w, r, 1))) {
            try ops.append(a, .{ .delete = .{ .kind = .wire, .key = id } });
        }
    }
    for (ops.items) |op| assert(op.subject().kind == .wire);
    return ops.items;
}
