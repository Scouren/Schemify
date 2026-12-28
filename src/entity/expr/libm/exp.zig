//! exp, expm1, log, log10, sinh, cosh, tanh. Line-for-line port of Rust `libm 0.2.16` (FreeBSD
//! e_exp.c, s_expm1.c, e_log.c, e_log10.c; musl __expo2, sinh, cosh, tanh): bit-identical on every
//! target. Pure; overflow is inf, domain errors are NaN.

const std = @import("std");
const assert = std.debug.assert;
const scalbn = @import("pow.zig").scalbn;

fn bits(x: f64) u64 {
    return @bitCast(x);
}

fn high(x: f64) u32 {
    return @truncate(bits(x) >> 32);
}

const x1p1023: f64 = @bitCast(@as(u64, 0x7fe0000000000000));
const ln2hi: f64 = 6.93147180369123816490e-01;
const ln2lo: f64 = 1.90821492927058770002e-10;
const invln2: f64 = 1.44269504088896338700e+00;
const p1: f64 = 1.66666666666666019037e-01;
const p2: f64 = -2.77777777770155933842e-03;
const p3: f64 = 6.61375632143793436117e-05;
const p4: f64 = -1.65339022054652515390e-06;
const p5: f64 = 4.13813679705723846039e-08;

/// e^x.
pub fn exp(x_in: f64) f64 {
    var x = x_in;
    const half = [2]f64{ 0.5, -0.5 };
    var hx = high(x);
    const sign: i32 = @intCast(hx >> 31);
    hx &= 0x7fffffff;
    if (hx >= 0x4086232b) {
        if (std.math.isNan(x)) return x;
        if (x > 709.782712893383973096) return x * x1p1023;
        if (x < -708.39641853226410622) {
            if (x < -745.13321910194110842) return 0.0;
        }
    }
    var hi: f64 = 0;
    var lo: f64 = 0;
    var k: i32 = 0;
    if (hx > 0x3fd62e42) {
        if (hx >= 0x3ff0a2b2) {
            k = @intFromFloat(invln2 * x + half[@intCast(sign)]);
        } else {
            k = 1 - sign - sign;
        }
        const kf: f64 = @floatFromInt(k);
        hi = x - kf * ln2hi;
        lo = kf * ln2lo;
        x = hi - lo;
    } else if (hx > 0x3e300000) {
        hi = x;
    } else {
        return 1.0 + x;
    }
    const xx = x * x;
    const c = x - xx * (p1 + xx * (p2 + xx * (p3 + xx * (p4 + xx * p5))));
    const y = 1.0 + (x * c / (2.0 - c) - lo + hi);
    assert(!std.math.isNan(y));
    assert(y > 0); // e^r for |r| ≤ ln2/2
    return if (k == 0) y else scalbn(y, k);
}

const o_threshold: f64 = 7.09782712893383973096e+02;
const q1: f64 = -3.33333333333331316428e-02;
const q2: f64 = 1.58730158725481460165e-03;
const q3: f64 = -7.93650757867487942473e-05;
const q4: f64 = 4.00821782732936239552e-06;
const q5: f64 = -2.01099218183624371326e-07;

/// The reduced argument of expm1: x = k·ln2 + hi - lo, c the rounding error.
const Reduction = struct { x: f64, c: f64, k: i32 };

fn expm1Reduce(x: f64, hx: u32, sign: i32) Reduction {
    assert(hx > 0x3fd62e42);
    var hi: f64 = undefined;
    var lo: f64 = undefined;
    var k: i32 = undefined;
    if (hx < 0x3FF0A2B2) {
        if (sign == 0) {
            hi = x - ln2hi;
            lo = ln2lo;
            k = 1;
        } else {
            hi = x + ln2hi;
            lo = -ln2lo;
            k = -1;
        }
    } else {
        k = @intFromFloat(invln2 * x + (if (sign != 0) @as(f64, -0.5) else 0.5));
        const t: f64 = @floatFromInt(k);
        hi = x - t * ln2hi;
        lo = t * ln2lo;
    }
    const xr = hi - lo;
    assert(k != 0 or hi == x);
    return .{ .x = xr, .c = (hi - xr) - lo, .k = k };
}

/// e^x - 1, accurate near 0.
// tidy: allow-fn(missing-assertion) line-for-line libm port; the golden asserts every bit
pub fn expm1(x_in: f64) f64 {
    var x = x_in;
    const ui = bits(x);
    const hx: u32 = @truncate((ui >> 32) & 0x7fffffff);
    const sign: i32 = @intCast(ui >> 63);
    if (hx >= 0x4043687A) {
        if (std.math.isNan(x)) return x;
        if (sign != 0) return -1.0;
        if (x > o_threshold) return x * x1p1023;
    }
    var c: f64 = 0;
    var k: i32 = 0;
    if (hx > 0x3fd62e42) {
        const r = expm1Reduce(x, hx, sign);
        x = r.x;
        c = r.c;
        k = r.k;
    } else if (hx < 0x3c900000) {
        return x;
    }
    const hfx = 0.5 * x;
    const hxs = x * hfx;
    const r1 = 1.0 + hxs * (q1 + hxs * (q2 + hxs * (q3 + hxs * (q4 + hxs * q5))));
    const t = 3.0 - r1 * hfx;
    var e = hxs * ((r1 - t) / (6.0 - x * t));
    if (k == 0) return x - (x * e - hxs);
    e = x * (e - c) - c;
    e -= hxs;
    const r = expm1Scale(x, e, k);
    assert(!(r < -1.0)); // e^x - 1 > -1
    return r;
}

fn expm1Scale(x: f64, e: f64, k: i32) f64 {
    assert(k <= 1024); // x ≤ o_threshold
    assert(k != 0);
    if (k == -1) return 0.5 * (x - e) - 0.5;
    if (k == 1) {
        if (x < -0.25) return -2.0 * (e - (x + 0.5));
        return 1.0 + 2.0 * (x - e);
    }
    const twopk: f64 = @bitCast(@as(u64, @bitCast(@as(i64, 0x3ff + k))) << 52);
    if (k < 0 or k > 56) {
        var y = x - e + 1.0;
        if (k == 1024) {
            y = y * 2.0 * x1p1023;
        } else {
            y = y * twopk;
        }
        return y - 1.0;
    }
    const uf: f64 = @bitCast(@as(u64, @bitCast(@as(i64, 0x3ff - k))) << 52);
    if (k < 20) return (x - e + (1.0 - uf)) * twopk;
    return (x - (e + uf) + 1.0) * twopk;
}

/// exp(x)/2 for x ≥ log(DBL_MAX) (musl __expo2; `k_expo2` is the same function).
fn expo2(x: f64) f64 {
    const k: i32 = 2043;
    const kln2: f64 = @bitCast(@as(u64, 0x40962066151add8b));
    const scale: f64 = @bitCast(@as(u64, @as(u32, 0x3ff + @divTrunc(k, 2)) << 20) << 32);
    assert(scale > 1);
    const r = exp(x - kln2) * scale * scale;
    assert(!(r < 0.0));
    return r;
}

const lg1: f64 = 6.666666666666735130e-01;
const lg2: f64 = 3.999999999940941908e-01;
const lg3: f64 = 2.857142874366239149e-01;
const lg4: f64 = 2.222219843214978396e-01;
const lg5: f64 = 1.818357216161805012e-01;
const lg6: f64 = 1.531383769920937332e-01;
const lg7: f64 = 1.479819860511658591e-01;

/// x reduced into [√2/2, √2] with k its power of two; `special` set when the answer is known.
const LogArg = struct { x: f64, k: i32, special: ?f64 };

fn logReduce(x_in: f64) LogArg {
    const x1p54: f64 = @bitCast(@as(u64, 0x4350000000000000));
    var x = x_in;
    var ui = bits(x);
    var hx: u32 = @truncate(ui >> 32);
    var k: i32 = 0;
    if (hx < 0x00100000 or (hx >> 31) != 0) {
        if (ui << 1 == 0) return .{ .x = x, .k = 0, .special = -1.0 / (x * x) };
        if ((hx >> 31) != 0) return .{ .x = x, .k = 0, .special = (x - x) / 0.0 };
        k -= 54;
        x *= x1p54;
        ui = bits(x);
        hx = @truncate(ui >> 32);
    } else if (hx >= 0x7ff00000) {
        return .{ .x = x, .k = 0, .special = x };
    } else if (hx == 0x3ff00000 and ui << 32 == 0) {
        return .{ .x = x, .k = 0, .special = 0.0 };
    }
    hx += 0x3ff00000 - 0x3fe6a09e;
    k += @as(i32, @intCast(hx >> 20)) - 0x3ff;
    hx = (hx & 0x000fffff) + 0x3fe6a09e;
    ui = (@as(u64, hx) << 32) | (ui & 0xffffffff);
    assert(hx >= 0x3fe6a09e);
    assert(hx < 0x3ff6a09e); // the reduced x is in [√2/2, √2)
    return .{ .x = @bitCast(ui), .k = k, .special = null };
}

/// Natural logarithm.
pub fn log(x_in: f64) f64 {
    const a = logReduce(x_in);
    if (a.special) |s| return s;
    assert(a.x > 0.7); // reduced into [√2/2, √2)
    assert(a.x < 1.42);
    const f = a.x - 1.0;
    const hfsq = 0.5 * f * f;
    const s = f / (2.0 + f);
    const z = s * s;
    const w = z * z;
    const t1 = w * (lg2 + w * (lg4 + w * lg6));
    const t2 = z * (lg1 + w * (lg3 + w * (lg5 + w * lg7)));
    const r = t2 + t1;
    const dk: f64 = @floatFromInt(a.k);
    assert(!std.math.isNan(r));
    return s * (hfsq + r) + dk * ln2lo - hfsq + f + dk * ln2hi;
}

const ivln10hi: f64 = 4.34294481878168880939e-01;
const ivln10lo: f64 = 2.50829467116452752298e-11;
const log10_2hi: f64 = 3.01029995663611771306e-01;
const log10_2lo: f64 = 3.69423907715893078616e-13;

/// Base-10 logarithm.
pub fn log10(x_in: f64) f64 {
    const a = logReduce(x_in);
    if (a.special) |sp| return sp;
    assert(a.x > 0.7);
    assert(a.x < 1.42);
    const f = a.x - 1.0;
    const hfsq = 0.5 * f * f;
    const s = f / (2.0 + f);
    const z = s * s;
    var w = z * z;
    const t1 = w * (lg2 + w * (lg4 + w * lg6));
    const t2 = z * (lg1 + w * (lg3 + w * (lg5 + w * lg7)));
    const r = t2 + t1;
    const hi: f64 = @bitCast(bits(f - hfsq) & (@as(u64, std.math.maxInt(u64)) << 32));
    const lo = f - hi - hfsq + s * (hfsq + r);
    var val_hi = hi * ivln10hi;
    const dk: f64 = @floatFromInt(a.k);
    const y = dk * log10_2hi;
    var val_lo = dk * log10_2lo + (lo + hi) * ivln10lo + lo * ivln10hi;
    w = y + val_hi;
    val_lo += (y - w) + val_hi;
    val_hi = w;
    assert(!std.math.isNan(val_hi));
    return val_lo + val_hi;
}

/// Hyperbolic sine.
pub fn sinh(x: f64) f64 {
    var ui = bits(x);
    var h: f64 = 0.5;
    if (ui >> 63 != 0) h = -h;
    ui &= ~@as(u64, 0) / 2;
    const absx: f64 = @bitCast(ui);
    const w: u32 = @truncate(ui >> 32);
    if (w < 0x40862e42) {
        const t = expm1(absx);
        if (w < 0x3ff00000) {
            if (w < 0x3ff00000 - (26 << 20)) return x;
            return h * (2.0 * t - t * t / (t + 1.0));
        }
        return h * (t + t / (t + 1.0));
    }
    assert(absx >= 709 or std.math.isNan(absx));
    return 2.0 * h * expo2(absx);
}

/// Hyperbolic cosine.
pub fn cosh(x_in: f64) f64 {
    const ix = bits(x_in) & 0x7fffffffffffffff;
    const x: f64 = @bitCast(ix);
    const w = ix >> 32;
    if (w < 0x3fe62e42) {
        if (w < 0x3ff00000 - (26 << 20)) return 1.0;
        const t = expm1(x);
        return 1.0 + t * t / (2.0 * (1.0 + t));
    }
    if (w < 0x40862e42) {
        const t = exp(x);
        const r = 0.5 * (t + 1.0 / t);
        assert(r >= 1.0); // cosh ≥ 1
        return r;
    }
    assert(x >= 709 or std.math.isNan(x));
    return expo2(x);
}

/// Hyperbolic tangent.
pub fn tanh(x_in: f64) f64 {
    var ui = bits(x_in);
    const sign = ui >> 63 != 0;
    ui &= ~@as(u64, 0) / 2;
    const x: f64 = @bitCast(ui);
    const w: u32 = @truncate(ui >> 32);
    var t: f64 = undefined;
    if (w > 0x3fe193ea) {
        if (w > 0x40340000) {
            t = 1.0 - 0.0 / x;
        } else {
            t = expm1(2.0 * x);
            t = 1.0 - 2.0 / (t + 2.0);
        }
    } else if (w > 0x3fd058ae) {
        t = expm1(2.0 * x);
        t = t / (t + 2.0);
    } else if (w >= 0x00100000) {
        t = expm1(-2.0 * x);
        t = -t / (t + 2.0);
    } else {
        t = x;
    }
    assert(!sign or !std.math.isNan(t) or std.math.isNan(x));
    assert(!(@abs(t) > 1.0)); // |tanh| ≤ 1
    return if (sign) -t else t;
}
