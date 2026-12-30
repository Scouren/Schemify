//! Axes: a visible range in data units (`Axis`, held by the viewer tables) and that range mapped
//! onto pixels (`Scale`, built per frame by the painter). Both work in transformed units `t`
//! (`t = v`, or `log10 v` on a log axis), so zoom, pan and box fractions mean the same on linear
//! and log axes. Transcendentals go through expr's ported libm. Owns nothing.

const std = @import("std");
const assert = std.debug.assert;
const expr = @import("../expr/expr.zig");

const libm = expr.libm;
const MinMax = expr.MinMax;
const Step = expr.Step;

/// How an axis maps a value `v` to its transformed units `t`.
pub const AxisScale = enum(u8) { linear, log };

/// One axis' visible range in data units; on a log axis both ends are positive.
pub const Axis = struct {
    lo: f64,
    hi: f64,
    scale: AxisScale,

    /// Finite, ordered, positive on a log axis, and wider than f64 resolves (1e-12
    /// relative). Every axis the viewer holds satisfies this.
    pub fn valid(a: Axis) bool {
        const t0 = a.t(a.lo);
        const t1 = a.t(a.hi);
        const ok = std.math.isFinite(a.lo) and std.math.isFinite(a.hi) and
            (a.scale == .linear or a.lo > 0) and t0 < t1 and resolvable(t0, t1);
        assert(!ok or a.lo < a.hi);
        return ok;
    }

    /// The data value at fraction `f` of the span (0 = `lo`, 1 = `hi`), in transformed units.
    pub fn at(a: Axis, f: f64) f64 {
        const t0 = a.t(a.lo);
        const t1 = a.t(a.hi);
        assert(std.math.isFinite(t0));
        const v = fromT(t0 + f * (t1 - t0), a.scale);
        assert(f != 0 or a.scale != .linear or v == a.lo);
        return v;
    }

    /// `v` in this axis' transformed units (`log10 v` on a log axis).
    pub fn t(a: Axis, v: f64) f64 {
        const r = toT(v, a.scale);
        assert(a.scale != .linear or @as(u64, @bitCast(r)) == @as(u64, @bitCast(v)));
        return r;
    }

    /// Exact field equality (Rust's derived `PartialEq`).
    pub fn eql(a: Axis, b: Axis) bool {
        assert(@sizeOf(Axis) == 24);
        return a.lo == b.lo and a.hi == b.hi and a.scale == b.scale;
    }

    /// The axis whose transformed ends are `t0`, `t1`, when that is valid.
    fn fromTs(t0: f64, t1: f64, scale: AxisScale) ?Axis {
        assert(@backingInt(scale) <= 1);
        const a: Axis = .{ .lo = fromT(t0, scale), .hi = fromT(t1, scale), .scale = scale };
        if (!a.valid()) return null;
        assert(a.scale == scale);
        return a;
    }
};

/// One axis mapped onto pixels: `v` goes to `t`, then linearly from `[t0, t1]` onto
/// `[p0, p1]`. `p1 < p0` flips the axis (screen y grows down).
pub const Scale = struct {
    t0: f64,
    t1: f64,
    p0: f32,
    p1: f32,
    scale: AxisScale,

    /// Maps data range `[lo, hi]` onto pixels `[p0, p1]`. Asserts `lo < hi` (finite, positive
    /// on log) and `p0 != p1` (finite).
    pub fn init(lo: f64, hi: f64, scale: AxisScale, p0: f32, p1: f32) Scale {
        assert(std.math.isFinite(lo));
        assert(std.math.isFinite(hi));
        assert(lo < hi);
        assert(scale == .linear or lo > 0);
        assert(std.math.isFinite(p0));
        assert(std.math.isFinite(p1));
        assert(p0 != p1);
        const s: Scale = .{
            .t0 = toT(lo, scale),
            .t1 = toT(hi, scale),
            .scale = scale,
            .p0 = p0,
            .p1 = p1,
        };
        assert(s.t0 < s.t1);
        return s;
    }

    /// Pixel of `v`, clamped to 64 axis lengths beyond the ends. On a log axis `v <= 0` (or
    /// NaN) maps to the far low end; on a linear axis NaN stays NaN (Rust `f64::clamp`).
    pub fn px(s: Scale, v: f64) f32 {
        assert(s.t0 < s.t1);
        const tv = switch (s.scale) {
            .linear => v,
            .log => if (v > 0) libm.log10(v) else return s.p0 - (s.p1 - s.p0) * @as(f32, far),
        };
        const f = clampNan((tv - s.t0) / (s.t1 - s.t0), -far, 1.0 + far);
        const p0: f64 = s.p0;
        const w: f64 = s.p1 - s.p0;
        return @floatCast(p0 + f * w);
    }

    /// Value at pixel `p` (the inverse of `px` inside the clamp). Subtractions in f32.
    pub fn value(s: Scale, p: f32) f64 {
        assert(s.p0 != s.p1);
        const num: f64 = p - s.p0;
        const den: f64 = s.p1 - s.p0;
        const f = num / den;
        return fromT(s.t0 + f * (s.t1 - s.t0), s.scale);
    }

    /// Exact field equality (the decimation cache key).
    pub fn eql(a: Scale, b: Scale) bool {
        assert(@sizeOf(Scale) == 32);
        return a.t0 == b.t0 and a.t1 == b.t1 and a.p0 == b.p0 and a.p1 == b.p1 and
            a.scale == b.scale;
    }
};

comptime {
    assert(@sizeOf(Axis) == 24);
    assert(@sizeOf(Scale) == 32);
}

/// The axis of an empty pane: `0 .. 1`, linear.
pub const unit: Axis = .{ .lo = 0, .hi = 1, .scale = .linear };

/// Axis lengths beyond either end that `Scale.px` still resolves.
const far: f64 = 64.0;

/// An axis covering `[lo, hi]` padded by `pad` spans each side (transformed units). A single
/// value widens to ±half its magnitude (0 to ±0.5), or a decade each way on a log axis;
/// `pad == 0` keeps the exact data ends. Null when empty, not finite, or not positive on log.
pub fn fitRange(lo: f64, hi: f64, scale: AxisScale, pad: f64) ?Axis {
    assert(std.math.isFinite(pad));
    assert(pad >= 0);
    if (!(std.math.isFinite(lo) and std.math.isFinite(hi)) or lo > hi or
        (scale == .log and lo <= 0)) return null;
    const t0 = toT(lo, scale);
    const t1 = toT(hi, scale);
    const wide = resolvable(t0, t1);
    if (wide and pad == 0) {
        const a: Axis = .{ .lo = lo, .hi = hi, .scale = scale };
        return if (a.valid()) a else null;
    }
    const d: f64 = if (!wide) switch (scale) {
        .linear => if (t0 == 0) 0.5 else @abs(t0) * 0.5,
        .log => 1.0,
    } else pad * (t1 - t0);
    const fitted = Axis.fromTs(t0 - d, t1 + d, scale);
    if (scale == .linear) if (fitted) |a| {
        assert(a.lo <= lo);
        assert(a.hi >= hi);
    };
    return fitted;
}

/// `a` zoomed by `factor` about fraction `at`; `a` unchanged when the result is invalid.
pub fn zoom(a: Axis, at: f64, factor: f64) Axis {
    assert(a.valid());
    if (!(std.math.isFinite(factor) and factor > 0 and std.math.isFinite(at))) return a;
    const t0 = a.t(a.lo);
    const t1 = a.t(a.hi);
    const c = t0 + at * (t1 - t0);
    const z = Axis.fromTs(c - (c - t0) * factor, c + (t1 - c) * factor, a.scale) orelse a;
    assert(z.scale == a.scale);
    return z;
}

/// `a` narrowed (or moved) to fractions `[f0, f1]` of its span; unchanged when invalid or
/// narrower than 1e-9 of the span.
pub fn window(a: Axis, f0: f64, f1: f64) Axis {
    assert(a.valid());
    if (!(std.math.isFinite(f0) and std.math.isFinite(f1)) or f1 - f0 < 1e-9) return a;
    const t0 = a.t(a.lo);
    const w = a.t(a.hi) - t0;
    const r = Axis.fromTs(t0 + f0 * w, t0 + f1 * w, a.scale) orelse a;
    assert(r.scale == a.scale);
    return r;
}

/// Min and max of `x` skipping NaN, the min over positive values on a log axis; `min` is
/// `+inf` (and `max` `-inf` off a log axis) when nothing qualifies.
pub fn span(x: []const f64, scale: AxisScale) MinMax {
    assert(@backingInt(scale) <= 1);
    const all = expr.minmax(x);
    if (scale == .linear or all.min > 0) return all;
    // ponytail: a second scalar pass, only on log axes whose data reaches zero.
    var m = std.math.inf(f64);
    for (x) |v| {
        if (v > 0) m = @min(m, v);
    }
    assert(m > 0);
    return .{ .min = m, .max = all.max };
}

/// Min and max of `ys` over the samples whose x is in `[x_lo, x_hi]`, step by step (`steps`
/// partition the columns, x running one way in each). `MinMax.empty` when nothing is in range. Used
/// by autoscale.
pub fn extent(xs: []const f64, ys: []const f64, steps: []const Step, x_lo: f64, x_hi: f64) MinMax {
    assert(xs.len == ys.len);
    var all = MinMax.empty;
    for (steps) |s| {
        assert(s.start <= s.end);
        assert(s.end <= xs.len);
        const x = xs[s.start..s.end];
        const y = ys[s.start..s.end];
        var a: usize = 0;
        var b: usize = x.len;
        // Rust `Option<&f64>` order: an empty step compares None <= None.
        if (x.len == 0 or x[0] <= x[x.len - 1]) {
            a = partitionLess(x, x_lo);
            b = @max(a, partitionLessEq(x, x_hi));
        } else { // a sweep that runs downwards
            a = std.sort.partitionPoint(f64, x, x_hi, above);
            b = @max(a, std.sort.partitionPoint(f64, x, x_lo, atLeast));
        }
        const m = expr.minmax(y[a..b]);
        all.min = @min(all.min, m.min);
        all.max = @max(all.max, m.max);
    }
    assert(!std.math.isNan(all.min));
    assert(!std.math.isNan(all.max));
    return all;
}

fn above(v: f64, x: f64) bool {
    return x > v;
}

fn atLeast(v: f64, x: f64) bool {
    return x >= v;
}

/// Count of the leading `x < v` (Rust `partition_point(|x| x < v)`; NaN compares false).
pub fn partitionLess(x: []const f64, v: f64) usize {
    assert(x.len < std.math.maxInt(usize));
    var lo: usize = 0;
    var hi: usize = x.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (x[mid] < v) lo = mid + 1 else hi = mid;
    }
    assert(lo <= x.len);
    return lo;
}

/// Count of the leading `x <= v` (Rust `partition_point(|x| x <= v)`).
pub fn partitionLessEq(x: []const f64, v: f64) usize {
    assert(x.len < std.math.maxInt(usize));
    var lo: usize = 0;
    var hi: usize = x.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (x[mid] <= v) lo = mid + 1 else hi = mid;
    }
    assert(lo <= x.len);
    return lo;
}

/// `y` at `x` by linear interpolation over `xs`, which ascend or (a sweep may run downwards)
/// descend; null outside them or on a non-finite neighbour.
pub fn interpolate(xs: []const f64, ys: []const f64, x: f64) ?f64 {
    assert(xs.len == ys.len);
    if (xs.len == 0) return null;
    const a, const b = .{ xs[0], xs[xs.len - 1] };
    if (!(x >= @min(a, b) and x <= @max(a, b))) return null;
    const before = struct {
        fn f(c: struct { f64, bool }, v: f64) bool {
            return if (c[1]) v > c[0] else v < c[0];
        }
    }.f;
    const at = std.sort.partitionPoint(f64, xs, .{ x, a > b }, before);
    const hi = @min(at, xs.len - 1);
    if (hi == 0 or xs[hi] == x) return if (std.math.isFinite(ys[hi])) ys[hi] else null;
    const t = (x - xs[hi - 1]) / (xs[hi] - xs[hi - 1]);
    const y = ys[hi - 1] + (ys[hi] - ys[hi - 1]) * t;
    return if (std.math.isFinite(y)) y else null;
}

/// `v` or `log10 v`.
fn toT(v: f64, scale: AxisScale) f64 {
    assert(@backingInt(scale) <= 1);
    return if (scale == .linear) v else libm.log10(v);
}

/// `t` or `10^t`.
fn fromT(t: f64, scale: AxisScale) f64 {
    assert(@backingInt(scale) <= 1);
    return if (scale == .linear) t else libm.pow(10.0, t);
}

/// True when `[t0, t1]` is wider than f64 resolves at its magnitude (1e-12 relative).
fn resolvable(t0: f64, t1: f64) bool {
    const r = t1 - t0 > 1e-12 * @max(@max(@abs(t0), @abs(t1)), 1e-300);
    assert(!r or t0 < t1);
    return r;
}

/// Rust `f64::clamp`: NaN stays NaN (Zig's `std.math.clamp` would map it to an end).
fn clampNan(x: f64, lo: f64, hi: f64) f64 {
    assert(lo <= hi);
    var r = x;
    if (r < lo) r = lo;
    if (r > hi) r = hi;
    assert(std.math.isNan(x) or (r >= lo and r <= hi));
    return r;
}

const testing = std.testing;

test "scale clamps and inverts" {
    const s = Scale.init(1.0, 1000.0, .log, 0.0, 300.0);
    try testing.expectEqual(@as(f32, 100.0), s.px(10.0));
    try testing.expect(@abs(s.value(200.0) - 100.0) < 1e-9);
    try testing.expectEqual(@as(f32, -300.0 * 64.0), s.px(0.0));
    try testing.expectEqual(@as(f32, -300.0 * 64.0), s.px(-1.0));
    try testing.expectEqual(@as(f32, 300.0 * 65.0), s.px(1e300));
    try testing.expectEqual(@as(f32, -300.0 * 64.0), s.px(std.math.nan(f64)));
    const y = Scale.init(-1.0, 1.0, .linear, 100.0, 0.0);
    try testing.expectEqual(@as(f32, 100.0), y.px(-1.0));
    try testing.expectEqual(@as(f32, 0.0), y.px(1.0));
    try testing.expect(std.math.isNan(y.px(std.math.nan(f64))));
}

fn expectAxis(want: ?Axis, got: ?Axis) !void {
    try testing.expectEqual(want == null, got == null);
    if (want) |w| try testing.expect(w.eql(got.?));
}

test "fitRange pads, widens and refuses" {
    try expectAxis(.{ .lo = 0, .hi = 20e-6, .scale = .linear }, fitRange(0, 20e-6, .linear, 0));
    try expectAxis(.{ .lo = -0.05, .hi = 1.05, .scale = .linear }, fitRange(0, 1, .linear, 0.05));
    try expectAxis(.{ .lo = 2, .hi = 6, .scale = .linear }, fitRange(4, 4, .linear, 0));
    try expectAxis(.{ .lo = -0.5, .hi = 0.5, .scale = .linear }, fitRange(0, 0, .linear, 0));
    const d = fitRange(10, 10, .log, 0).?;
    try testing.expect(@abs(d.lo - 1) < 1e-12 and @abs(d.hi - 100) < 1e-12);
    try expectAxis(null, fitRange(0, 1, .log, 0));
    try expectAxis(null, fitRange(2, 1, .linear, 0));
    const inf = std.math.inf(f64);
    try expectAxis(null, fitRange(inf, -inf, .linear, 0));
}

test "invalid zooms and windows keep the axis" {
    const a: Axis = .{ .lo = 1, .hi = 2, .scale = .linear };
    try testing.expect(zoom(a, 0.5, std.math.nan(f64)).eql(a));
    try testing.expect(zoom(a, 0.5, 0).eql(a));
    try testing.expect(zoom(a, 0.5, 1e-20).eql(a));
    try testing.expect(window(a, 0.5, 0.5).eql(a));
    try testing.expect(window(a, 0, std.math.inf(f64)).eql(a));
    try testing.expect(zoom(a, 0, 2).eql(.{ .lo = 1, .hi = 3, .scale = .linear }));
    try testing.expect(window(a, 1, 2).eql(.{ .lo = 2, .hi = 3, .scale = .linear }));
}

test "log span skips non-positive values" {
    const xs = [_]f64{ -1, 0, 3, 2 };
    try testing.expectEqual(MinMax{ .min = 2, .max = 3 }, span(&xs, .log));
    try testing.expectEqual(MinMax{ .min = -1, .max = 3 }, span(&xs, .linear));
    const one = [_]f64{-1};
    try testing.expectEqual(MinMax{ .min = std.math.inf(f64), .max = -1 }, span(&one, .log));
}

test "extent respects window and steps" {
    const xs = [_]f64{ 0, 1, 2, 0, 1, 2 };
    const ys = [_]f64{ 5, -1, 7, 3, 9, -4 };
    const two = [_]Step{ .{ .start = 0, .end = 3 }, .{ .start = 3, .end = 6 } };
    try testing.expectEqual(MinMax{ .min = -1, .max = 9 }, extent(&xs, &ys, &two, 0.5, 1.5));
    const all = [_]Step{.{ .start = 0, .end = 6 }};
    try testing.expectEqual(MinMax{ .min = -4, .max = 9 }, extent(&xs, &ys, &all, 0, 2));
    const first = [_]Step{.{ .start = 0, .end = 3 }};
    try testing.expectEqual(MinMax.empty, extent(&xs, &ys, &first, 5, 6));
    const down = [_]f64{ 0, -1, -2, -3, -4, -5 }; // a sweep that runs downwards
    try testing.expectEqual(MinMax{ .min = -1, .max = 7 }, extent(&down, &ys, &all, -2, -0.5));
    try testing.expectEqual(MinMax.empty, extent(&down, &ys, &all, 1, 2));
}

test "a value between two samples, of a sweep up or down" {
    const t = testing;
    const xs = [_]f64{ 0, 1, 2 };
    const ys = [_]f64{ 0, 10, 0 };
    try t.expectEqual(@as(?f64, 5), interpolate(&xs, &ys, 0.5));
    try t.expectEqual(@as(?f64, null), interpolate(&xs, &ys, 3));
    const down = [_]f64{ 0, -0.1, -0.2 };
    try t.expectEqual(@as(?f64, 5), interpolate(&down, &ys, -0.05));
    try t.expectEqual(@as(?f64, 0), interpolate(&down, &ys, -0.2));
}
