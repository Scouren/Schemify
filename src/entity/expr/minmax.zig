//! The least and greatest of a run of samples, NaN skipped: one column in, one `MinMax` out. The
//! calculator's `ymax ymin pp` and the waveform viewer's decimation share it. The hot loop keeps
//! the exact shape (8 lane accumulators with `v < lo ? v: lo`, then the scalar tail, then the lane
//! fold in order), so even the sign of a zero result matches.

const std = @import("std");
const assert = std.debug.assert;

/// The least and greatest sample; (+inf, -inf) when none compares. Never NaN.
pub const MinMax = struct {
    min: f64,
    max: f64,

    /// Nothing seen yet.
    pub const empty: MinMax = .{ .min = std.math.inf(f64), .max = -std.math.inf(f64) };
};

/// The lane count; part of the result contract (which zero wins), not a tuning knob.
const lanes = 8;
// tidy: allow(fixed-vector-width) the 8-lane fold order is the contract (sign of zero)
const V = @Vector(lanes, f64);

/// Min and max of `y`, NaN skipped; agrees with `minmaxScalar` up to the sign of a zero.
// tidy: hot
pub fn minmax(y: []const f64) MinMax {
    var lo: V = @splat(std.math.inf(f64));
    var hi: V = @splat(-std.math.inf(f64));
    var i: usize = 0;
    while (i + lanes <= y.len) : (i += lanes) {
        const v: V = y[i..][0..lanes].*;
        lo = @select(f64, v < lo, v, lo);
        hi = @select(f64, v > hi, v, hi);
    }
    const t = minmaxScalar(y[i..]);
    var a = t.min;
    var b = t.max;
    const la: [lanes]f64 = lo;
    const ha: [lanes]f64 = hi;
    for (la, ha) |l, h| {
        // tidy: allow(branch-in-hot-loop) the lane fold: 8 selects per call, not per sample
        a = if (l < a) l else a;
        // tidy: allow(branch-in-hot-loop) the lane fold: 8 selects per call, not per sample
        b = if (h > b) h else b;
    }
    assert(!std.math.isNan(a));
    assert(!std.math.isNan(b));
    return .{ .min = a, .max = b };
}

/// The scalar fold `minmax` vectorizes: the oracle and the tail.
pub fn minmaxScalar(y: []const f64) MinMax {
    var a = std.math.inf(f64);
    var b = -std.math.inf(f64);
    for (y) |v| {
        if (v < a) a = v;
        if (v > b) b = v;
    }
    assert(!std.math.isNan(a));
    assert(!std.math.isNan(b));
    return .{ .min = a, .max = b };
}

fn rng(seed: *u64) f64 {
    assert(seed.* != 0); // xorshift's fixed point
    seed.* ^= seed.* << 13;
    seed.* ^= seed.* >> 7;
    seed.* ^= seed.* << 17;
    return @as(f64, @floatFromInt(seed.* >> 11)) / @as(f64, @floatFromInt(@as(u64, 1) << 52)) - 1.0;
}

test "minmax matches scalar at every tail length" {
    var seed: u64 = 0x9e37_79b9_7f4a_7c15;
    var y: [3 * lanes + 5]f64 = undefined;
    for (0..y.len + 1) |len| {
        const nan_at = [_]?usize{ null, 0, len / 2, if (len > 0) len - 1 else 0 };
        for (nan_at) |at| {
            for (y[0..len]) |*v| v.* = rng(&seed) * 1e3;
            if (at) |k| if (k < len) {
                y[k] = std.math.nan(f64);
            };
            const v = minmax(y[0..len]);
            const s = minmaxScalar(y[0..len]);
            try std.testing.expect(v.min == s.min);
            try std.testing.expect(v.max == s.max);
        }
    }
    try std.testing.expectEqual(MinMax.empty, minmax(&.{}));
    const nans: [11]f64 = @splat(std.math.nan(f64));
    try std.testing.expectEqual(MinMax.empty, minmax(&nans));
    const r = minmax(&.{ 1.0, -std.math.inf(f64), 2.0 });
    try std.testing.expectEqual(-std.math.inf(f64), r.min);
    try std.testing.expectEqual(@as(f64, 2.0), r.max);
}

test "minmax matches scalar on long random runs" {
    var seed: u64 = 42;
    for ([_]usize{ 1000, 4097, 100_003 }) |len| {
        const y = try std.testing.allocator.alloc(f64, len);
        defer std.testing.allocator.free(y);
        for (y) |*v| v.* = rng(&seed);
        try std.testing.expectEqual(minmaxScalar(y), minmax(y));
    }
}
