//! Logic levels and histogram bins: `logic` thresholds a sample or reads a bus value, `binCounts`
//! counts samples per equal bin. Owns nothing.

const std = @import("std");
const assert = std.debug.assert;
const axis = @import("axis.zig");
const libm = @import("../expr/expr.zig").libm;

/// Rust's saturating `y as u32`: NaN and negatives are 0, past `u32::MAX` is `u32::MAX`,
/// fractions truncate (Zig's `@intFromFloat` is illegal behaviour there).
pub fn satU32(y: f64) u32 {
    const max: f64 = std.math.maxInt(u32);
    if (!(y > 0)) return 0;
    if (y >= max) return std.math.maxInt(u32);
    const r: u32 = @intFromFloat(y);
    assert(@as(f64, @floatFromInt(r)) <= y);
    return r;
}

/// The logic value of `y`: `y >= threshold` as 0/1, or the bus value itself (saturating)
/// when there is no threshold.
pub fn logic(y: f64, threshold: ?f64) u32 {
    assert(threshold == null or std.math.isFinite(threshold.?));
    const v = if (threshold) |t| @intFromBool(y >= t) else satU32(y);
    assert(threshold == null or v <= 1);
    return v;
}

/// Adds the samples of `y` to `bins` equal bins over `[t0, t1]` in `scale`'s transformed
/// units: bin `floor((t - t0) * bins / (t1 - t0))`, `t1` itself in the last bin. Samples
/// outside the range or not finite after the transform are not counted. Asserts non-empty
/// bins and finite `t0 < t1`.
pub fn binCounts(y: []const f64, t0: f64, t1: f64, scale: axis.AxisScale, bins: []u32) void {
    assert(bins.len > 0);
    assert(std.math.isFinite(t0));
    assert(std.math.isFinite(t1));
    assert(t0 < t1);
    const n = bins.len;
    const k = @as(f64, @floatFromInt(n)) / (t1 - t0);
    const log = scale == .log;
    // ponytail: a branch per sample. Branchless measured 1.7x slower (the clamped misses
    // serialize on one bin's store). Four sub-histograms if a profile asks.
    for (y) |v| {
        const t = if (log) libm.log10(v) else v;
        if (!(t >= t0 and t <= t1)) continue; // outside, or NaN
        const b: usize = @intFromFloat((t - t0) * k); // in [0, n] by the check above
        bins[@min(b, n - 1)] += 1;
    }
    assert(bins.len == n);
}

const testing = std.testing;

test "saturating casts read like Rust's as u32" {
    try testing.expectEqual(@as(u32, 0), satU32(std.math.nan(f64)));
    try testing.expectEqual(@as(u32, 0), satU32(-3.5));
    try testing.expectEqual(@as(u32, 3), satU32(3.99));
    try testing.expectEqual(@as(u32, 0xffff_ffff), satU32(1e20));
    try testing.expectEqual(@as(u32, 0xffff_ffff), satU32(std.math.inf(f64)));
    try testing.expectEqual(@as(u32, 0), logic(std.math.nan(f64), 0.5));
    try testing.expectEqual(@as(u32, 1), logic(0.5, 0.5));
}

test "bins place centres exactly and ends inside" {
    var bins: [4]u32 = @splat(0);
    const ys = [_]f64{ 0.5, 1.5, 2.5, 3.5, 0, 4, -0.1, 4.1, std.math.nan(f64) };
    binCounts(&ys, 0, 4, .linear, &bins);
    try testing.expectEqualSlices(u32, &.{ 2, 1, 1, 2 }, &bins);
    var three: [3]u32 = @splat(0);
    binCounts(&.{ 2, 20, 200, 0, -5 }, 0, 3, .log, &three);
    try testing.expectEqualSlices(u32, &.{ 1, 1, 1 }, &three);
}
