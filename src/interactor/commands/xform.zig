//! The grid-symmetry transform math the tools compose in flight: a rotation or flip about a pivot
//! made while a move or placement is under way, and the translation that ends it. The value type is
//! `tool.Xform`; transforming records is the geometry port's.
//!
//! Every matrix is one of the eight grid symmetries (closed under `then`, asserted);
//! `point` saturates at the `i32` range. Pure; nothing fails.

const std = @import("std");
const assert = std.debug.assert;
const Xform = @import("../../entity/tool/tool.zig").Xform;

/// A point in milli-units.
pub const Pt = [2]i32;

/// The eight grid symmetries: R0, R90, R180, R270, MR0, MR90, MR180, MR270.
pub const ORIENT_MATRIX = [8][4]i8{
    .{ 1, 0, 0, 1 },  .{ 0, -1, 1, 0 },  .{ -1, 0, 0, -1 }, .{ 0, 1, -1, 0 },
    .{ -1, 0, 0, 1 }, .{ 0, -1, -1, 0 }, .{ 1, 0, 0, -1 },  .{ 0, 1, 1, 0 },
};

/// A translation by `(dx, dy)`.
pub fn translate(dx: i64, dy: i64) Xform {
    const x: Xform = .{ .m = .{ 1, 0, 0, 1 }, .t = .{ dx, dy } };
    assert(isTranslation(x));
    return x;
}

/// A clockwise quarter turn (on screen) about `pivot`.
pub fn rotate(pivot: Pt) Xform {
    return about(ORIENT_MATRIX[1], pivot);
}

/// A horizontal flip about `pivot` (`x → 2·pivot.x − x`).
pub fn flipX(pivot: Pt) Xform {
    return about(ORIENT_MATRIX[4], pivot);
}

/// A vertical flip about `pivot` (`y → 2·pivot.y − y`).
pub fn flipY(pivot: Pt) Xform {
    return about(ORIENT_MATRIX[6], pivot);
}

/// `other ∘ self`: apply `self` first.
pub fn then(self: Xform, other: Xform) Xform {
    const o = other.m;
    const t: [2]i64 = .{
        @as(i64, o[0]) * self.t[0] + @as(i64, o[1]) * self.t[1] + other.t[0],
        @as(i64, o[2]) * self.t[0] + @as(i64, o[3]) * self.t[1] + other.t[1],
    };
    const x: Xform = .{ .m = matMul(o, self.m), .t = t };
    assert(isSymmetry(x.m));
    return x;
}

/// Whether `x` only translates.
pub fn isTranslation(x: Xform) bool {
    return std.mem.eql(i8, &x.m, &.{ 1, 0, 0, 1 });
}

/// Maps a point, saturating at the `i32` range.
pub fn point(x: Xform, p: Pt) Pt {
    assert(isSymmetry(x.m));
    const px: i64 = p[0];
    const py: i64 = p[1];
    return .{
        sat(@as(i64, x.m[0]) * px + @as(i64, x.m[1]) * py + x.t[0]),
        sat(@as(i64, x.m[2]) * px + @as(i64, x.m[3]) * py + x.t[1]),
    };
}

fn about(m: [4]i8, c: Pt) Xform {
    const cx: i64 = c[0];
    const cy: i64 = c[1];
    const mc: [2]i64 = .{
        @as(i64, m[0]) * cx + @as(i64, m[1]) * cy,
        @as(i64, m[2]) * cx + @as(i64, m[3]) * cy,
    };
    const x: Xform = .{ .m = m, .t = .{ cx - mc[0], cy - mc[1] } };
    assert(std.mem.eql(i32, &point(x, c), &c));
    return x;
}

fn matMul(a: [4]i8, b: [4]i8) [4]i8 {
    assert(isSymmetry(a));
    assert(isSymmetry(b));
    return .{
        a[0] * b[0] + a[1] * b[2], a[0] * b[1] + a[1] * b[3],
        a[2] * b[0] + a[3] * b[2], a[2] * b[1] + a[3] * b[3],
    };
}

fn isSymmetry(m: [4]i8) bool {
    for (ORIENT_MATRIX) |o| if (std.mem.eql(i8, &o, &m)) return true;
    return false;
}

fn sat(v: i64) i32 {
    return @intCast(std.math.clamp(v, std.math.minInt(i32), std.math.maxInt(i32)));
}

test "four quarter turns and two flips are the identity; pivots stay put" {
    const p: Pt = .{ 3000, -7000 };
    var x: Xform = .identity;
    for (0..4) |_| x = then(x, rotate(p));
    try std.testing.expect(isTranslation(x));
    try std.testing.expectEqual(Pt{ 11, 22 }, point(x, .{ 11, 22 }));
    const f = then(flipX(p), flipX(p));
    try std.testing.expectEqual(Pt{ 5, 9 }, point(f, .{ 5, 9 }));
    try std.testing.expectEqual(Pt{ 6000, 1 }, point(flipX(p), .{ 0, 1 }));
    try std.testing.expectEqual(Pt{ 0, -14000 }, point(flipY(p), .{ 0, 0 }));
    try std.testing.expectEqual(Pt{ 13, 4 }, point(translate(10, 2), .{ 3, 2 }));
    const max = std.math.maxInt(i32);
    try std.testing.expectEqual(Pt{ max, 0 }, point(translate(10, 0), .{ max, 0 }));
}
