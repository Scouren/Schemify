//! Placement math: a symbol-local point through one of the eight grid symmetries plus a
//! translation, the orientation of a symbol text inside an instance, and an arc's angles under a
//! placement. Pure; points saturate at the `i32` range; nothing fails.

const std = @import("std");
const assert = std.debug.assert;
const format = @import("../format/format.zig");

const Orient = format.Orient;

/// A point in milli-units.
pub const Pt = [2]i32;

/// The 8 signed permutation matrices `[a, b, c, d]` (`x' = a·x + b·y`, `y' = c·x + d·y`) of
/// `Orient` in discriminant order: `R^k · M^m`, the mirror `(x, y) → (−x, y)` first, then a
/// clockwise quarter turn on screen `(x, y) → (−y, x)`.
pub const ORIENT_MATRIX = [8][4]i8{
    .{ 1, 0, 0, 1 },  .{ 0, -1, 1, 0 },  .{ -1, 0, 0, -1 }, .{ 0, 1, -1, 0 },
    .{ -1, 0, 0, 1 }, .{ 0, -1, -1, 0 }, .{ 1, 0, 0, -1 },  .{ 0, 1, 1, 0 },
};

comptime {
    for (ORIENT_MATRIX) |m| {
        const det = @as(i32, m[0]) * m[3] - @as(i32, m[1]) * m[2];
        assert(det == 1 or det == -1);
        assert((m[0] == 0) != (m[1] == 0));
    }
}

/// Maps a symbol-local point `p` through an instance placed at `at` turned `o`.
pub fn place(o: Orient, at: Pt, p: Pt) Pt {
    const m = ORIENT_MATRIX[@backingInt(o)];
    const x: i64 = p[0];
    const y: i64 = p[1];
    const qx = @as(i64, m[0]) * x + @as(i64, m[1]) * y + at[0];
    const qy = @as(i64, m[2]) * x + @as(i64, m[3]) * y + at[1];
    assert(@abs(qx) <= 3 * @as(i64, std.math.maxInt(i32)));
    // A grid symmetry keeps the Manhattan length of the offset from the placement.
    assert(@abs(qx - at[0]) + @abs(qy - at[1]) == @abs(x) + @abs(y));
    return .{ sat(qx), sat(qy) };
}

/// The orientation of something placed `inner` inside a symbol placed `outer`:
/// `place(compose(outer, inner), at, p) == place(outer, at, place(inner, 0, p))`.
pub fn compose(outer: Orient, inner: Orient) Orient {
    const a = ORIENT_MATRIX[@backingInt(outer)];
    const b = ORIENT_MATRIX[@backingInt(inner)];
    const m = [4]i8{
        a[0] * b[0] + a[1] * b[2], a[0] * b[1] + a[1] * b[3],
        a[2] * b[0] + a[3] * b[2], a[2] * b[1] + a[3] * b[3],
    };
    const o = orientOf(m);
    assert(o.mirrored() == (outer.mirrored() != inner.mirrored()));
    const zero = Pt{ 0, 0 };
    const nested = place(outer, zero, place(inner, zero, .{ 1, 2 }));
    assert(std.meta.eql(place(o, zero, .{ 1, 2 }), nested));
    return o;
}

/// A symbol-local arc's `(start, sweep)` in milli-degrees under orientation `o`.
pub fn arcPlaced(o: Orient, start: i32, sweep: i32) [2]i32 {
    var a: i64 = start;
    if (o.mirrored()) a = 180_000 - a - sweep;
    a += 90_000 * @as(i64, o.quarterTurns());
    const out: i32 = @intCast(@mod(a, 360_000));
    assert(out >= 0);
    assert(out < 360_000);
    return .{ out, sweep };
}

/// The squared distance of two points, saturating at `u64` max.
pub fn dist2(a: Pt, b: Pt) u64 {
    const dx: u64 = @abs(@as(i64, a[0]) - b[0]);
    const dy: u64 = @abs(@as(i64, a[1]) - b[1]);
    assert(dx <= std.math.maxInt(u32));
    const d = (dx * dx) +| (dy * dy);
    assert(d >= dx * dx);
    return d;
}

/// Box `b` grown to hold box `c` (both ordered `[x0, y0, x1, y1]`).
pub fn cover(b: [4]i32, c: [4]i32) [4]i32 {
    return .{ @min(b[0], c[0]), @min(b[1], c[1]), @max(b[2], c[2]), @max(b[3], c[3]) };
}

/// The ordered box with corners `a` and `c`.
pub fn boxOf(a: Pt, c: Pt) [4]i32 {
    return .{ @min(a[0], c[0]), @min(a[1], c[1]), @max(a[0], c[0]), @max(a[1], c[1]) };
}

fn orientOf(m: [4]i8) Orient {
    assert((m[0] == 0) != (m[1] == 0));
    assert((m[2] == 0) != (m[3] == 0));
    for (ORIENT_MATRIX, 0..) |x, i| {
        if (std.mem.eql(i8, &x, &m)) return @fromBackingInt(@intCast(i));
    }
    unreachable; // grid symmetries are closed under products
}

/// `v` clamped to the `i32` range.
pub fn sat(v: i64) i32 {
    return @intCast(std.math.clamp(v, std.math.minInt(i32), std.math.maxInt(i32)));
}

/// The `(x, y)` tuple order on points.
pub fn lessPt(a: Pt, c: Pt) bool {
    return a[0] < c[0] or (a[0] == c[0] and a[1] < c[1]);
}

/// `lessPt` as a sort comparator.
pub fn ptLess(_: void, a: Pt, c: Pt) bool {
    return lessPt(a, c);
}

test "orientations compose like nested placements" {
    for (0..8) |i| for (0..8) |j| {
        const a: Orient = @fromBackingInt(@intCast(i));
        const b: Orient = @fromBackingInt(@intCast(j));
        const c = compose(a, b);
        const p = Pt{ 3, -7 };
        const nested = place(a, .{ 5, 9 }, place(b, .{ 0, 0 }, p));
        try std.testing.expectEqual(nested, place(c, .{ 5, 9 }, p));
    };
}

test "arcs follow their endpoints under every placement" {
    // An arc from 0 through 90 degrees: its end points map like points do.
    for (0..8) |i| {
        const o: Orient = @fromBackingInt(@intCast(i));
        const a = arcPlaced(o, 0, 90_000);
        const r: f64 = 1000;
        const ends = [2]f64{ 0, std.math.pi / 2.0 };
        var placed: [2]Pt = undefined;
        for (ends, &placed) |t, *q| {
            const x: i32 = @intFromFloat(@round(r * @cos(t)));
            const y: i32 = @intFromFloat(@round(r * @sin(t)));
            q.* = place(o, .{ 0, 0 }, .{ x, y });
        }
        const s = @as(f64, @floatFromInt(a[0])) / 1000.0 * std.math.pi / 180.0;
        const e = s + std.math.pi / 2.0;
        const got = [2]Pt{
            .{ @intFromFloat(@round(r * @cos(s))), @intFromFloat(@round(r * @sin(s))) },
            .{ @intFromFloat(@round(r * @cos(e))), @intFromFloat(@round(r * @sin(e))) },
        };
        const same = std.meta.eql(got, placed) or std.meta.eql(got, .{ placed[1], placed[0] });
        try std.testing.expect(same);
    }
}

test "place saturates and dist2 is exact" {
    const max = std.math.maxInt(i32);
    try std.testing.expectEqual(Pt{ max, 0 }, place(.R0, .{ max, 0 }, .{ 5, 0 }));
    try std.testing.expectEqual(@as(u64, 25), dist2(.{ 0, 0 }, .{ 3, 4 }));
}

test "point order is x then y and sat clamps to the i32 range" {
    try std.testing.expect(lessPt(.{ 1, 9 }, .{ 2, 0 }));
    try std.testing.expect(lessPt(.{ 2, 0 }, .{ 2, 1 }));
    try std.testing.expect(!lessPt(.{ 2, 1 }, .{ 2, 1 }));
    try std.testing.expect(!lessPt(.{ 3, -9 }, .{ 2, 5 }));
    const max = std.math.maxInt(i32);
    const min = std.math.minInt(i32);
    try std.testing.expectEqual(max, sat(@as(i64, max) + 1));
    try std.testing.expectEqual(min, sat(@as(i64, min) - 1));
    try std.testing.expectEqual(-5, sat(-5));
    var pts = [_]Pt{ .{ 2, 1 }, .{ 1, 9 }, .{ 2, -3 }, .{ 1, -9 } };
    std.mem.sort(Pt, &pts, {}, ptLess);
    try std.testing.expectEqualSlices(Pt, &.{ .{ 1, -9 }, .{ 1, 9 }, .{ 2, -3 }, .{ 2, 1 } }, &pts);
}
