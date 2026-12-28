//! One sweep step of a waveform: x and y slices of one step → a derivative, an integral, or one
//! measured number. Pure; `measure` cuts columns into steps, so a step boundary is never crossed.
//! "No answer" is NaN (reported as X010 by `measure`). The operation order is part of the contract:
//! sums are strictly sequential.

const std = @import("std");
const assert = std.debug.assert;
const libm = @import("libm.zig");
const dmath = @import("dmath.zig");
const minmax = @import("minmax.zig").minmax;
const Builtin = @import("builtin.zig").Builtin;

const nan = std.math.nan(f64);

/// Which crossing `margin` measures.
pub const Margin = enum { gain, phase };

/// dy/dx: central differences inside, one-sided at the step ends.
pub fn derivStep(x: []const f64, y: []const f64, out: []f64) void {
    assert(x.len == y.len);
    assert(y.len == out.len);
    const n = y.len;
    if (n < 2) {
        @memset(out, 0.0);
        return;
    }
    out[0] = (y[1] - y[0]) / (x[1] - x[0]);
    out[n - 1] = (y[n - 1] - y[n - 2]) / (x[n - 1] - x[n - 2]);
    for (1..n - 1) |i| out[i] = (y[i + 1] - y[i - 1]) / (x[i + 1] - x[i - 1]);
}

/// Cumulative trapezoid integral from the step start.
pub fn integStep(x: []const f64, y: []const f64, out: []f64) void {
    assert(x.len == y.len);
    assert(y.len == out.len);
    if (out.len == 0) return;
    out[0] = 0.0;
    var acc: f64 = 0.0;
    // tidy: allow(float-reduction-single-chain) strict sequential sum
    for (1..y.len) |i| {
        acc += (x[i] - x[i - 1]) * (y[i] + y[i - 1]) * 0.5;
        out[i] = acc;
    }
}

/// `avg rms ymax ymin pp` of one step; NaN for an empty step.
pub fn reduce(b: Builtin, x: []const f64, y: []const f64) f64 {
    assert(x.len == y.len);
    if (y.len == 0) return nan;
    const span = x[x.len - 1] - x[0];
    return switch (b) {
        .avg => if (y.len == 1) y[0] else trapz(x, y) / span,
        .rms => if (y.len == 1) @abs(y[0]) else @sqrt(trapzSq(x, y) / span),
        .ymax => minmax(y).max,
        .ymin => minmax(y).min,
        .pp => blk: {
            const m = minmax(y);
            break :blk m.max - m.min;
        },
        else => unreachable, // the five reductions only
    };
}

/// Linear interpolation at x0 on the first segment holding it; NaN outside. A linear scan:
/// a step's x may run backwards (a DC sweep down).
pub fn interp(x: []const f64, y: []const f64, x0: f64) f64 {
    assert(x.len == y.len);
    assert(std.math.isFinite(x0));
    if (x.len == 1 and x[0] == x0) return y[0];
    if (x.len < 2) return nan;
    for (0..x.len - 1) |k| {
        const a = x[k];
        const b = x[k + 1];
        if ((a <= x0 and x0 <= b) or (b <= x0 and x0 <= a)) {
            return if (a == b) y[k] else y[k] + (y[k + 1] - y[k]) * (x0 - a) / (b - a);
        }
    }
    return nan;
}

/// x of the `nth` crossing of `level` (`edge` 1 rising, -1 falling, 0 either), linearly
/// interpolated; NaN if there is none.
pub fn cross(x: []const f64, y: []const f64, level: f64, edge: i64, nth: i64) f64 {
    assert(nth >= 1);
    assert(edge >= -1 and edge <= 1); // tidy: allow(compound-assertion) one range check
    assert(x.len == y.len);
    if (y.len < 2) return nan;
    var seen: i64 = 0;
    for (0..y.len - 1) |k| {
        const s0 = y[k] - level;
        const s1 = y[k + 1] - level;
        const rising = s0 < 0.0 and s1 >= 0.0;
        const falling = s0 > 0.0 and s1 <= 0.0;
        const hit = switch (edge) {
            1 => rising,
            -1 => falling,
            else => rising or falling,
        };
        if (hit) {
            seen += 1;
            if (seen == nth) return x[k] + (x[k + 1] - x[k]) * (-s0) / (s1 - s0);
        }
    }
    return nan;
}

/// First x after which |y - y_last| ≤ tol holds to the end of the step.
pub fn settle(x: []const f64, y: []const f64, tol: f64) f64 {
    assert(tol >= 0.0);
    assert(x.len == y.len);
    if (y.len == 0) return nan;
    const last = y[y.len - 1];
    var k = y.len;
    while (k > 0) {
        k -= 1;
        if (@abs(y[k] - last) > tol) {
            assert(k + 1 < y.len);
            return x[k + 1];
        }
    }
    return x[0];
}

fn z(re: []const f64, im: []const f64, i: usize) dmath.Cnum {
    assert(i < re.len);
    if (im.len != 0) assert(im.len == re.len);
    return .{ .re = re[i], .im = if (im.len == 0) 0.0 else im[i] };
}

fn db(re: []const f64, im: []const f64, i: usize) f64 {
    return 20.0 * libm.log10(dmath.norm(z(re, im, i)));
}

/// Gain margin (dB) at the first -180° phase crossing, or phase margin (°) at the first
/// unity-gain crossing; NaN when it does not exist. `phase` is caller scratch of re.len.
pub fn margin(which: Margin, re: []const f64, im: []const f64, phase: []f64) f64 {
    assert(im.len == 0 or im.len == re.len);
    assert(phase.len == re.len);
    const n = re.len;
    var prev: f64 = 0.0;
    for (0..n) |i| {
        const c = z(re, im, i);
        var p = libm.atan2(c.im, c.re) * dmath.rad_to_deg;
        if (i > 0) p -= 360.0 * @round((p - prev) / 360.0);
        phase[i] = p;
        prev = p;
    }
    if (n < 2) return nan;
    for (0..n - 1) |i| {
        if (which == .gain) {
            const p0 = phase[i] + 180.0;
            const p1 = phase[i + 1] + 180.0;
            if (p0 > 0.0 and p1 <= 0.0) {
                const t = p0 / (p0 - p1);
                return -(db(re, im, i) + t * (db(re, im, i + 1) - db(re, im, i)));
            }
        } else {
            const m0 = db(re, im, i);
            const m1 = db(re, im, i + 1);
            if (m0 >= 0.0 and m1 < 0.0) {
                const t = m0 / (m0 - m1);
                return 180.0 + phase[i] + t * (phase[i + 1] - phase[i]);
            }
        }
    }
    return nan;
}

/// What `fallsBelow` compares with: 1, or the first point's magnitude less 3 dB.
pub const Below = enum { unity, first };

/// x where |h| first falls through the level of `below`: linear in dB and, over positive x,
/// in log x; NaN when it never does.
pub fn fallsBelow(below: Below, x: []const f64, re: []const f64, im: []const f64) f64 {
    assert(x.len == re.len);
    assert(im.len == 0 or im.len == re.len);
    if (re.len < 2) return nan;
    const half = 10.0 * libm.log10(2.0);
    const level = if (below == .unity) 0.0 else db(re, im, 0) - half;
    for (0..re.len - 1) |k| {
        const y0 = db(re, im, k) - level;
        const y1 = db(re, im, k + 1) - level;
        if (!(y0 >= 0.0 and y1 < 0.0)) continue;
        const t = y0 / (y0 - y1);
        if (x[k] > 0.0 and x[k + 1] > 0.0) return x[k] * libm.pow(x[k + 1] / x[k], t);
        return x[k] + t * (x[k + 1] - x[k]);
    }
    return nan;
}

/// The slope between 10 % and 90 % of the way from the first y to the last, signed; NaN when
/// the step has none.
pub fn slew(x: []const f64, y: []const f64) f64 {
    assert(x.len == y.len);
    if (y.len < 2) return nan;
    const y0 = y[0];
    const d = y[y.len - 1] - y0;
    if (d == 0.0) return nan;
    const edge: i64 = if (d > 0.0) 1 else -1;
    const span = cross(x, y, y0 + 0.9 * d, edge, 1) - cross(x, y, y0 + 0.1 * d, edge, 1);
    if (!(span > 0.0)) return nan;
    return 0.8 * d / span;
}

fn trapz(x: []const f64, y: []const f64) f64 {
    assert(x.len == y.len);
    assert(y.len >= 2);
    var s: f64 = -0.0;
    // tidy: allow(float-reduction-single-chain) strict sequential sum
    for (1..y.len) |i| s += (x[i] - x[i - 1]) * (y[i] + y[i - 1]) * 0.5;
    return s;
}

fn trapzSq(x: []const f64, y: []const f64) f64 {
    assert(x.len == y.len);
    assert(y.len >= 2);
    var s: f64 = -0.0;
    // tidy: allow(float-reduction-single-chain) strict sequential sum
    for (1..y.len) |i| s += (x[i] - x[i - 1]) * (y[i] * y[i] + y[i - 1] * y[i - 1]) * 0.5;
    return s;
}

test "step kernels" {
    var out: [3]f64 = undefined;
    integStep(&.{ 0, 1, 2 }, &.{ 0, 1, 2 }, &out);
    try std.testing.expectEqualSlices(f64, &.{ 0.0, 0.5, 2.0 }, &out);
    try std.testing.expectEqual(@as(f64, 2.5), cross(&.{ 0, 10 }, &.{ -5, 15 }, 0, 0, 1));
    try std.testing.expectEqual(@as(f64, 0), settle(&.{ 0, 1 }, &.{ 1, 1 }, 0));
}
