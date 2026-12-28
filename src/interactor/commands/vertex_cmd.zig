//! Vertex editing: a press on an end of the one selected wire or line, a corner of a selected
//! rectangle or a vertex of a selected polygon drags just that point (`Tool.vertex`); the release
//! is one `put` of the record with the vertex moved ("move vertex", one undo), nothing when it did
//! not move, a status line when the shape would lose its extent. ponytail: the drag's shape preview
//! is not drawn (no tool previews exist yet).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const format = @import("../../entity/format/format.zig");
const scene = @import("../../entity/scene/scene.zig");
const selection = @import("../../entity/selection/selection.zig");
const tool_mod = @import("../../entity/tool/tool.zig");
const ed = @import("editor.zig");
const apply = @import("apply.zig");
const Editor = ed.Editor;
const RecordBuf = doc.RecordBuf;
const ObjKey = selection.ObjKey;
const Pt = selection.Pt;

/// A vertex form and the index of its first coordinate field.
const Form = struct { word: []const u8, first: usize };

fn formOf(rec: *const RecordBuf) ?Form {
    return switch (rec.kind) {
        .wire => .{ .word = "line", .first = 1 },
        .line => .{ .word = "line", .first = 0 },
        .rect => .{ .word = "rect", .first = 0 },
        .poly => .{ .word = "poly", .first = 0 },
        .shape => blk: {
            if (rec.fields.len < 2) break :blk null;
            for ([_][]const u8{ "line", "rect", "poly" }) |w| {
                if (std.mem.eql(u8, rec.fields[1], w)) break :blk .{ .word = w, .first = 2 };
            }
            break :blk null;
        },
        else => null,
    };
}

/// The vertices in field order (a wire's or line's two ends, a rectangle's four corners, a
/// polygon's points) in `a`; empty for other kinds and unparsable fields.
fn vertices(a: Allocator, rec: *const RecordBuf) Allocator.Error![]Pt {
    const f = formOf(rec) orelse return &.{};
    if (rec.fields.len < f.first) return &.{};
    const texts = rec.fields[f.first..];
    if (texts.len < 4 or texts.len % 2 != 0) return &.{};
    const n = try a.alloc(i32, texts.len);
    for (n, texts) |*o, t| o.* = format.parseCoord(t) catch return &.{};
    if (std.mem.eql(u8, f.word, "rect")) {
        return a.dupe(Pt, &.{ .{ n[0], n[1] }, .{ n[2], n[1] }, .{ n[2], n[3] }, .{ n[0], n[3] } });
    }
    if (std.mem.eql(u8, f.word, "line")) return a.dupe(Pt, &.{ .{ n[0], n[1] }, .{ n[2], n[3] } });
    const v = try a.alloc(Pt, n.len / 2);
    for (v, 0..) |*o, k| o.* = .{ n[2 * k], n[2 * k + 1] };
    return v;
}

/// `rec` with vertex `i` moved to `p` (a rectangle corner moves its two edges; the shared
/// first and last point of a closed polygon move together); null when `i` is no vertex or the
/// result has no extent.
fn withVertex(a: Allocator, rec: *const RecordBuf, i: usize, p: Pt) Allocator.Error!?RecordBuf {
    const f = formOf(rec) orelse return null;
    const v = try vertices(a, rec);
    if (i >= v.len) return null;
    var out = try rec.clone(a);
    if (std.mem.eql(u8, f.word, "rect")) {
        // Corner i owns x1 (corners 0, 3) or x2 (1, 2), and y1 (0, 1) or y2 (2, 3).
        const xi: usize = if (i == 0 or i == 3) 0 else 2;
        const yi: usize = if (i <= 1) 1 else 3;
        out.fields[f.first + xi] = try scene.xrecord.coord(a, p[0]);
        out.fields[f.first + yi] = try scene.xrecord.coord(a, p[1]);
        const q = try vertices(a, &out);
        assert(q.len == 4);
        return if (q[0][0] != q[2][0] and q[0][1] != q[2][1]) out else null;
    }
    const last = v.len - 1;
    const closed = std.mem.eql(u8, f.word, "poly") and last >= 3 and std.meta.eql(v[0], v[last]);
    const head: usize = if (closed and i == 0) last else i;
    const tail: usize = if (closed and i == last) 0 else i;
    const moved = [_]usize{ i, head, tail };
    for (moved) |k| {
        out.fields[f.first + 2 * k] = try scene.xrecord.coord(a, p[0]);
        out.fields[f.first + 2 * k + 1] = try scene.xrecord.coord(a, p[1]);
        v[k] = p;
    }
    for (v[0 .. v.len - 1], v[1..]) |x, y| if (std.meta.eql(x, y)) return null;
    return out;
}

/// A left press at screen point `at` with nothing in progress: starts dragging a vertex of
/// the one selected shape within the hit tolerance. Returns whether it did.
pub fn press(e: *Editor, at: [2]f32) Allocator.Error!bool {
    const sel = e.selected();
    if (sel.len != 1) return false;
    const h, _ = e.active() orelse return false;
    const d = e.project.doc(h) orelse return false;
    const a = e.frame.allocator();
    const recs = try scene.edit.selectedRecords(a, d, sel);
    if (recs.len != 1) return false;
    const pts = try vertices(a, &recs[0].rec);
    const tol = tool_mod.HIT_PX / e.camera().scale;
    const raw = e.camera().toWorld(e.canvas, @floatCast(at[0]), @floatCast(at[1]));
    for (pts, 0..) |p, k| {
        if (@abs(@as(f64, @floatFromInt(p[0])) - raw[0]) <= tol and
            @abs(@as(f64, @floatFromInt(p[1])) - raw[1]) <= tol)
        {
            e.g.tool = .{ .vertex = .{ .key = sel[0], .index = @intCast(k), .from = p, .to = p } };
            assert(pts.len >= 2);
            return true;
        }
    }
    return false;
}

/// Ends a vertex drag of `key`'s vertex `index` at `to`.
pub fn finish(
    e: *Editor,
    reqs: *apply.Reqs,
    key: ObjKey,
    index: u32,
    to: Pt,
) Allocator.Error!void {
    const h, _ = e.active() orelse return;
    const d = e.project.doc(h) orelse return;
    const a = e.frame.allocator();
    const recs = try scene.edit.selectedRecords(a, d, &.{key});
    if (recs.len == 0) return;
    const r = recs[0];
    const v = try vertices(a, &r.rec);
    if (index < v.len and std.meta.eql(v[index], to)) return; // dropped where it was: a click
    const moved = (try withVertex(a, &r.rec, index, to)) orelse
        return e.say("that vertex move leaves the shape without extent");
    const ops = try a.alloc(doc.Op, 1);
    ops[0] = .{ .put = .{ .target = r.target, .rec = moved } };
    try apply.commit(e, reqs, h, "move vertex", ops);
    if (r.rec.kind == .wire and e.opts.auto_trim) e.g.trim_after = h;
}

fn testRec(a: Allocator, kind: format.RecordKind, fields: []const []const u8) !RecordBuf {
    var r = RecordBuf.init(kind);
    for (fields) |f| r = try r.field(a, f);
    return r;
}

test "vertices of each editable kind and moving one changes only its coordinates" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const wire = try testRec(a, .wire, &.{ "w1", "0", "0", "10", "0" });
    try std.testing.expectEqualSlices(Pt, &.{ .{ 0, 0 }, .{ 10_000, 0 } }, try vertices(a, &wire));
    const w = (try withVertex(a, &wire, 1, .{ 10_000, 30_000 })).?;
    try std.testing.expectEqualStrings("30", w.fields[4]);
    try std.testing.expect((try withVertex(a, &wire, 1, .{ 0, 0 })) == null); // zero length
    try std.testing.expect((try withVertex(a, &wire, 2, .{ 5, 5 })) == null); // no third vertex
    const rect = try testRec(a, .rect, &.{ "0", "0", "10", "20" });
    try std.testing.expectEqual(@as(usize, 4), (try vertices(a, &rect)).len);
    const m = (try withVertex(a, &rect, 2, .{ 30_000, 40_000 })).?;
    try std.testing.expectEqualStrings("30", m.fields[2]);
    try std.testing.expectEqualStrings("40", m.fields[3]);
    try std.testing.expect((try withVertex(a, &rect, 1, .{ 0, 5_000 })) == null); // no width
    const circle = try testRec(a, .shape, &.{ "s2", "circle", "0", "0", "5" });
    try std.testing.expectEqual(@as(usize, 0), (try vertices(a, &circle)).len);
    const poly = try testRec(a, .shape, &.{ "s3", "poly", "0", "0", "5", "5", "0", "5", "0", "0" });
    // Closed: first and last move together.
    const p = (try withVertex(a, &poly, 0, .{ -5_000, 0 })).?;
    try std.testing.expectEqualStrings("-5", p.fields[2]);
    try std.testing.expectEqualStrings("-5", p.fields[8]);
}
