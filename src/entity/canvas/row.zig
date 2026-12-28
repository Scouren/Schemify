//! One row of a `CanvasPrims` table seen uniformly by kind: its table's length and layer column,
//! and the row's world box `[x0, y0, x1, y1]` (ordered). What `PrimIndex` grids. A dead row's box
//! is the box it had. Box arithmetic saturates at the `i32` range.

const std = @import("std");
const assert = std.debug.assert;

const canvas = @import("canvas.zig");
const log = @import("log.zig");
const CanvasPrims = @import("prims.zig").CanvasPrims;

const Table = log.Table;

/// Rows of `kind`, dead included.
pub fn len(t: *const CanvasPrims, kind: Table) usize {
    const n = layers(t, kind).len;
    assert(n <= CanvasPrims.CAPACITY);
    return n;
}

/// The layer column of `kind` (mutable: `CanvasPrims.kill` writes it).
pub fn layers(t: *const CanvasPrims, kind: Table) []u8 {
    const column = switch (kind) {
        .lines => t.lines.items(.layer),
        .rects => t.rects.items(.layer),
        .arcs => t.arcs.items(.layer),
        .polylines => t.polylines.chains.items(.layer),
        .polygons => t.polygons.chains.items(.layer),
        .texts => t.texts.labels.items(.layer),
    };
    assert(column.len <= CanvasPrims.CAPACITY);
    return column;
}

/// Row `i` of `kind`'s world box, `x0 <= x1` and `y0 <= y1`.
pub fn bounds(t: *const CanvasPrims, kind: Table, i: usize) [4]i32 {
    assert(i < len(t, kind));
    const b: [4]i32 = switch (kind) {
        .lines => span(t.lines.get(i)),
        .rects => span(t.rects.get(i)),
        .arcs => b: {
            const a = t.arcs.get(i);
            assert(a.r >= 0);
            break :b .{ a.cx -| a.r, a.cy -| a.r, a.cx +| a.r, a.cy +| a.r };
        },
        .polylines => chainBounds(&t.polylines, i),
        .polygons => chainBounds(&t.polygons, i),
        .texts => textBounds(t, i),
    };
    assert(b[0] <= b[2]);
    assert(b[1] <= b[3]);
    return b;
}

/// Row `i`'s world box, or null when the row was killed.
pub fn live(t: *const CanvasPrims, kind: Table, i: usize) ?[4]i32 {
    const layer = layers(t, kind);
    assert(i < layer.len);
    if (layer[i] == canvas.LAYER_DEAD) return null;
    return bounds(t, kind, i);
}

fn span(l: anytype) [4]i32 {
    assert(@TypeOf(l.x0) == i32);
    assert(@TypeOf(l.y1) == i32);
    return .{ @min(l.x0, l.x1), @min(l.y0, l.y1), @max(l.x0, l.x1), @max(l.y0, l.y1) };
}

fn chainBounds(p: anytype, i: usize) [4]i32 {
    const pts = canvas.chain(p.chains.items(.end), i);
    assert(pts.len() >= 2);
    const xs = p.points.items(.x)[pts.start..pts.end];
    const ys = p.points.items(.y)[pts.start..pts.end];
    assert(xs.len == ys.len);
    const lo = .{ std.mem.min(i32, xs), std.mem.min(i32, ys) };
    return .{ lo[0], lo[1], std.mem.max(i32, xs), std.mem.max(i32, ys) };
}

/// Label `i`'s box: how far it can reach (glyphs are never measured here). Labels hang right
/// and down from their anchor, at most an em per byte across and two lines down, padded by an
/// em; a turned label reaches as far in any direction.
fn textBounds(t: *const CanvasPrims, i: usize) [4]i32 {
    const l = t.texts.labels.get(i);
    const bytes: i64 = canvas.chain(t.texts.labels.items(.end), i).len();
    const x: i64 = l.x;
    const y: i64 = l.y;
    const em: i64 = l.size;
    assert(em > 0);
    const reach = em * @max(bytes + 1, 3);
    assert(reach > 0);
    if (l.rot == 0) return .{ sat(x - em), sat(y - em), sat(x + reach), sat(y + 3 * em) };
    return .{ sat(x - reach), sat(y - reach), sat(x + reach), sat(y + reach) };
}

fn sat(v: i64) i32 {
    const c = std.math.clamp(v, std.math.minInt(i32), std.math.maxInt(i32));
    assert(c >= std.math.minInt(i32));
    return @intCast(c);
}

const testing = std.testing;

test "rows box what is drawn" {
    const gpa = testing.allocator;
    var t: CanvasPrims = .{};
    defer t.deinit(gpa);
    try t.line(gpa, .{ .x0 = 10, .y0 = 20, .x1 = -5, .y1 = 3, .layer = 1 });
    try t.rect(gpa, .{ .x0 = 10, .y0 = 20, .x1 = -5, .y1 = 3, .layer = 1 });
    try t.arc(gpa, .{ .cx = 100, .cy = 100, .r = 30, .start = 0, .sweep = 90_000, .layer = 4 });
    try t.poly(gpa, &.{ .{ 0, 5 }, .{ 7, -2 }, .{ 3, 9 } }, true, 4, .plain);
    try t.text(gpa, .{ .x = 0, .y = 0, .size = 10, .layer = 3 }, "ab");
    try t.text(gpa, .{ .x = 0, .y = 0, .size = 10, .layer = 3, .rot = 1 }, "ab");
    try testing.expectEqual([4]i32{ -5, 3, 10, 20 }, bounds(&t, .lines, 0));
    try testing.expectEqual([4]i32{ -5, 3, 10, 20 }, bounds(&t, .rects, 0));
    try testing.expectEqual([4]i32{ 70, 70, 130, 130 }, bounds(&t, .arcs, 0));
    try testing.expectEqual([4]i32{ 0, -2, 7, 9 }, bounds(&t, .polygons, 0));
    try testing.expectEqual([4]i32{ -10, -10, 30, 30 }, bounds(&t, .texts, 0));
    try testing.expectEqual([4]i32{ -30, -30, 30, 30 }, bounds(&t, .texts, 1));
    try t.kill(gpa, .texts, 1);
    try testing.expect(live(&t, .texts, 0) != null);
    try testing.expect(live(&t, .texts, 1) == null);
    try testing.expectEqual([4]i32{ -30, -30, 30, 30 }, bounds(&t, .texts, 1));
}

test "boxes saturate at the i32 range" {
    const gpa = testing.allocator;
    var t: CanvasPrims = .{};
    defer t.deinit(gpa);
    const max = std.math.maxInt(i32);
    const min = std.math.minInt(i32);
    try t.arc(gpa, .{ .cx = max, .cy = min, .r = max, .start = 0, .sweep = 0, .layer = 4 });
    try t.text(gpa, .{ .x = max, .y = min, .size = max, .layer = 3 }, "abcdef");
    try t.text(gpa, .{ .x = 0, .y = 0, .size = max, .layer = 3, .rot = 2 }, "");
    try testing.expectEqual([4]i32{ 0, min, max, -1 }, bounds(&t, .arcs, 0));
    try testing.expectEqual([4]i32{ 0, min, max, max }, bounds(&t, .texts, 0));
    try testing.expectEqual([4]i32{ min, min, max, max }, bounds(&t, .texts, 1));
}
