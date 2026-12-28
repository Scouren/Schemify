//! asin, acos, atan, atan2. Line-for-line port of Rust `libm 0.2.16` (FreeBSD e_asin.c, e_acos.c,
//! s_atan.c, e_atan2.c): bit-identical on every target. Pure; out-of-domain is NaN.

const std = @import("std");
const assert = std.debug.assert;

const pio2_hi: f64 = 1.57079632679489655800e+00;
const pio2_lo: f64 = 6.12323399573676603587e-17;
const p_s0: f64 = 1.66666666666666657415e-01;
const p_s1: f64 = -3.25565818622400915405e-01;
const p_s2: f64 = 2.01212532134862925881e-01;
const p_s3: f64 = -4.00555345006794114027e-02;
const p_s4: f64 = 7.91534994289814532176e-04;
const p_s5: f64 = 3.47933107596021167570e-05;
const q_s1: f64 = -2.40339491173441421878e+00;
const q_s2: f64 = 2.02094576023350569471e+00;
const q_s3: f64 = -6.88283971605453293030e-01;
const q_s4: f64 = 7.70381505559019352791e-02;

fn bits(x: f64) u64 {
    return @bitCast(x);
}

fn high(x: f64) u32 {
    return @truncate(bits(x) >> 32);
}

fn low(x: f64) u32 {
    return @truncate(bits(x));
}

fn compR(z: f64) f64 {
    assert(z >= 0); // x² or (1 - |x|)/2
    assert(!std.math.isInf(z));
    const p = z * (p_s0 + z * (p_s1 + z * (p_s2 + z * (p_s3 + z * (p_s4 + z * p_s5)))));
    const q = 1.0 + z * (q_s1 + z * (q_s2 + z * (q_s3 + z * q_s4)));
    return p / q;
}

/// asin(x); |x| > 1 is NaN.
pub fn asin(x_in: f64) f64 {
    var x = x_in;
    const hx = high(x);
    const ix = hx & 0x7fffffff;
    if (ix >= 0x3ff00000) {
        if (((ix - 0x3ff00000) | low(x)) == 0) {
            return x * pio2_hi + @as(f64, @bitCast(@as(u64, 0x3870000000000000)));
        }
        return 0.0 / (x - x);
    }
    if (ix < 0x3fe00000) {
        if (ix >= 0x00100000 and ix < 0x3e500000) return x;
        return x + x * compR(x * x);
    }
    const z = (1.0 - @abs(x)) * 0.5;
    const s = @sqrt(z);
    const r = compR(z);
    if (ix >= 0x3fef3333) {
        x = pio2_hi - (2.0 * (s + s * r) - pio2_lo);
    } else {
        const f: f64 = @bitCast(bits(s) & 0xFFFF_FFFF_0000_0000);
        const c = (z - f * f) / (s + f);
        x = 0.5 * pio2_hi - (2.0 * s * r - (pio2_lo - 2.0 * c) - (0.5 * pio2_hi - 2.0 * f));
    }
    assert(!std.math.isInf(x));
    assert(@abs(x) < 1.5708); // |asin| ≤ π/2
    return if ((hx >> 31) != 0) -x else x;
}

/// acos(x); |x| > 1 is NaN.
pub fn acos(x: f64) f64 {
    const x1p_120f: f64 = @bitCast(@as(u64, 0x3870000000000000));
    const hx = high(x);
    const ix = hx & 0x7fffffff;
    if (ix >= 0x3ff00000) {
        if (((ix - 0x3ff00000) | low(x)) == 0) {
            if ((hx >> 31) != 0) return 2.0 * pio2_hi + x1p_120f;
            return 0.0;
        }
        return 0.0 / (x - x);
    }
    if (ix < 0x3fe00000) {
        if (ix <= 0x3c600000) return pio2_hi + x1p_120f;
        return pio2_hi - (x - (pio2_lo - x * compR(x * x)));
    }
    if ((hx >> 31) != 0) {
        const z = (1.0 + x) * 0.5;
        const s = @sqrt(z);
        const w = compR(z) * s - pio2_lo;
        return 2.0 * (pio2_hi - (s + w));
    }
    const z = (1.0 - x) * 0.5;
    const s = @sqrt(z);
    const df: f64 = @bitCast(bits(s) & 0xff_ff_ff_ff_00_00_00_00);
    const c = (z - df * df) / (s + df);
    const w = compR(z) * s + c;
    assert(z >= 0);
    assert(z <= 0.25); // x ∈ (0.5, 1): the result is in [0, π/3)
    return 2.0 * (df + w);
}

const atanhi = [4]f64{
    4.63647609000806093515e-01, 7.85398163397448278999e-01,
    9.82793723247329054082e-01, 1.57079632679489655800e+00,
};
const atanlo = [4]f64{
    2.26987774529616870924e-17, 3.06161699786838301793e-17,
    1.39033110312309984516e-17, 6.12323399573676603587e-17,
};
const at = [11]f64{
    3.33333333333329318027e-01,  -1.99999999998764832476e-01, 1.42857142725034663711e-01,
    -1.11111104054623557880e-01, 9.09088713343650656196e-02,  -7.69187620504482999495e-02,
    6.66107313738753120669e-02,  -5.83357013379057348645e-02, 4.97687799461593236017e-02,
    -3.65315727442169155270e-02, 1.62858201153657823623e-02,
};

/// atan(x).
pub fn atan(x_in: f64) f64 {
    var x = x_in;
    var ix = high(x);
    const sign = ix >> 31;
    ix &= 0x7fff_ffff;
    if (ix >= 0x4410_0000) {
        if (std.math.isNan(x)) return x;
        const z = atanhi[3] + @as(f64, @bitCast(@as(u64, 0x0380_0000)));
        return if (sign != 0) -z else z;
    }
    var id: i32 = -1;
    if (ix < 0x3fdc_0000) {
        if (ix < 0x3e40_0000) return x;
    } else {
        x = @abs(x);
        if (ix < 0x3ff30000) {
            if (ix < 0x3fe60000) {
                x = (2.0 * x - 1.0) / (2.0 + x);
                id = 0;
            } else {
                x = (x - 1.0) / (x + 1.0);
                id = 1;
            }
        } else if (ix < 0x40038000) {
            x = (x - 1.5) / (1.0 + 1.5 * x);
            id = 2;
        } else {
            x = -1.0 / x;
            id = 3;
        }
    }
    const z = x * x;
    const w = z * z;
    const sum1 = z * (at[0] + w * (at[2] + w * (at[4] + w * (at[6] + w * (at[8] + w * at[10])))));
    const sum2 = w * (at[1] + w * (at[3] + w * (at[5] + w * (at[7] + w * at[9]))));
    if (id < 0) return x - x * (sum1 + sum2);
    const k: usize = @intCast(id);
    const r = atanhi[k] - (x * (sum1 + sum2) - atanlo[k] - x);
    assert(!std.math.isNan(r));
    assert(r > 0); // atan of |x| ≥ 0.4375
    assert(r < 1.5708);
    return if (sign != 0) -r else r;
}

const pi: f64 = 3.1415926535897931160E+00;
const pi_lo: f64 = 1.2246467991473531772E-16;

/// atan2(y, x), the argument of x + iy in [-π, π].
pub fn atan2(y: f64, x: f64) f64 {
    if (std.math.isNan(x) or std.math.isNan(y)) return x + y;
    var ix = high(x);
    const lx = low(x);
    var iy = high(y);
    const ly = low(y);
    if (((ix -% 0x3ff00000) | lx) == 0) return atan(y);
    const m = ((iy >> 31) & 1) | ((ix >> 30) & 2);
    ix &= 0x7fffffff;
    iy &= 0x7fffffff;
    if ((iy | ly) == 0) {
        return switch (m) {
            0, 1 => y,
            2 => pi,
            else => -pi,
        };
    }
    if ((ix | lx) == 0) return if ((m & 1) != 0) -pi / 2.0 else pi / 2.0;
    if (ix == 0x7ff00000) {
        if (iy == 0x7ff00000) {
            return switch (m) {
                0 => pi / 4.0,
                1 => -pi / 4.0,
                2 => 3.0 * pi / 4.0,
                else => -3.0 * pi / 4.0,
            };
        }
        return switch (m) {
            0 => 0.0,
            1 => -0.0,
            2 => pi,
            else => -pi,
        };
    }
    if (ix +% (64 << 20) < iy or iy == 0x7ff00000) {
        return if ((m & 1) != 0) -pi / 2.0 else pi / 2.0;
    }
    const z = if ((m & 2) != 0 and iy +% (64 << 20) < ix) 0.0 else atan(@abs(y / x));
    assert(!std.math.isNan(z));
    assert(z >= 0); // atan of |y/x|, or the tiny-quotient zero
    return switch (m) {
        0 => z,
        1 => -z,
        2 => pi - (z - pi_lo),
        else => (z - pi_lo) - pi,
    };
}
