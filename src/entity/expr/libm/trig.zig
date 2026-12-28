//! sin, cos, tan and their kernels on [-π/4, π/4]. Line-for-line port of Rust `libm 0.2.16`
//! (FreeBSD k_sin.c, k_cos.c, k_tan.c, s_sin.c, s_cos.c, s_tan.c): bit-identical on every target.
//! Pure; NaN and infinities give NaN as in C.

const std = @import("std");
const assert = std.debug.assert;
const remPio2 = @import("rem_pio2.zig").remPio2;

const s1: f64 = -1.66666666666666324348e-01;
const s2: f64 = 8.33333333332248946124e-03;
const s3: f64 = -1.98412698298579493134e-04;
const s4: f64 = 2.75573137070700676789e-06;
const s5: f64 = -2.50507602534068634195e-08;
const s6: f64 = 1.58969099521155010221e-10;

const c1: f64 = 4.16666666666666019037e-02;
const c2: f64 = -1.38888888888741095749e-03;
const c3: f64 = 2.48015872894767294178e-05;
const c4: f64 = -2.75573143513906633035e-07;
const c5: f64 = 2.08757232129817482790e-09;
const c6: f64 = -1.13596475577881948265e-11;

const t = [13]f64{
    3.33333333333334091986e-01, 1.33333333333201242699e-01,
    5.39682539762260521377e-02, 2.18694882948595424599e-02,
    8.86323982359930005737e-03, 3.59207910759131235356e-03,
    1.45620945432529025516e-03, 5.88041240820264096874e-04,
    2.46463134818469906812e-04, 7.81794442939557092300e-05,
    7.14072491382608190305e-05, -1.85586374855275456654e-05,
    2.59073051863633712884e-05,
};
const pio4: f64 = 7.85398163397448278999e-01;
const pio4_lo: f64 = 3.06161699786838301793e-17;

fn high(x: f64) u32 {
    return @truncate(@as(u64, @bitCast(x)) >> 32);
}

/// sin on [-π/4, π/4]; y is the tail of x, iy = 0 when y is zero.
pub fn kSin(x: f64, y: f64, iy: i32) f64 {
    assert(iy == 0 or iy == 1);
    assert(@abs(x) < 0.786); // |x| ≤ π/4 (reduced)
    const z = x * x;
    const w = z * z;
    const r = s2 + z * (s3 + z * s4) + z * w * (s5 + z * s6);
    const v = z * x;
    if (iy == 0) return x + v * (s1 + z * r);
    return x - ((z * (0.5 * y - v * r) - y) - v * s1);
}

/// cos on [-π/4, π/4]; y is the tail of x.
pub fn kCos(x: f64, y: f64) f64 {
    assert(!std.math.isInf(x));
    assert(@abs(x) < 0.786);
    const z = x * x;
    const w = z * z;
    const r = z * (c1 + z * (c2 + z * c3)) + w * w * (c4 + z * (c5 + z * c6));
    const hz = 0.5 * z;
    const w1 = 1.0 - hz;
    const c = w1 + (((1.0 - w1) - hz) + (z * r - x * y));
    assert(c >= 0.7); // cos on [-π/4, π/4] ≥ √2/2
    assert(c <= 1.0);
    return c;
}

fn zeroLowWord(x: f64) f64 {
    return @bitCast(@as(u64, @bitCast(x)) & 0xFFFF_FFFF_0000_0000);
}

/// tan (odd = 0) or -1/tan (odd = 1) on [-π/4, π/4]; y is the tail of x.
fn kTan(x_in: f64, y_in: f64, odd: i32) f64 {
    assert(odd == 0 or odd == 1);
    assert(@abs(x_in) < 0.786);
    var x = x_in;
    var y = y_in;
    const hx = high(x);
    const big = (hx & 0x7fffffff) >= 0x3FE59428;
    if (big) {
        if ((hx >> 31) != 0) {
            x = -x;
            y = -y;
        }
        x = (pio4 - x) + (pio4_lo - y);
        y = 0.0;
    }
    const z = x * x;
    const w = z * z;
    var r = t[1] + w * (t[3] + w * (t[5] + w * (t[7] + w * (t[9] + w * t[11]))));
    var v = z * (t[2] + w * (t[4] + w * (t[6] + w * (t[8] + w * (t[10] + w * t[12])))));
    const s = z * x;
    r = y + z * (s * (r + v) + y) + s * t[0];
    const w2 = x + r;
    if (big) {
        const sg: f64 = 1.0 - 2.0 * @as(f64, @floatFromInt(odd));
        v = sg - 2.0 * (x + (r - w2 * w2 / (w2 + sg)));
        return if ((hx >> 31) != 0) -v else v;
    }
    if (odd == 0) return w2;
    const w0 = zeroLowWord(w2);
    v = r - (w0 - x);
    const a = -1.0 / w2;
    const a0 = zeroLowWord(a);
    return a0 + a * (1.0 + a0 * w0 + a0 * v);
}

/// sin(x).
pub fn sin(x: f64) f64 {
    const ix = high(x) & 0x7fffffff;
    if (ix <= 0x3fe921fb) {
        if (ix < 0x3e500000) return x;
        return kSin(x, 0.0, 0);
    }
    if (ix >= 0x7ff00000) return x - x;
    const r = remPio2(x);
    assert(!std.math.isNan(r.y0));
    const v = switch (r.n & 3) {
        0 => kSin(r.y0, r.y1, 1),
        1 => kCos(r.y0, r.y1),
        2 => -kSin(r.y0, r.y1, 1),
        else => -kCos(r.y0, r.y1),
    };
    assert(@abs(v) <= 1.0);
    return v;
}

/// cos(x).
pub fn cos(x: f64) f64 {
    const ix = high(x) & 0x7fffffff;
    if (ix <= 0x3fe921fb) {
        // |x| < 2^-27·√2: `x as i32 == 0` holds for every such x.
        if (ix < 0x3e46a09e) return 1.0;
        return kCos(x, 0.0);
    }
    if (ix >= 0x7ff00000) return x - x;
    const r = remPio2(x);
    assert(!std.math.isNan(r.y0));
    const v = switch (r.n & 3) {
        0 => kCos(r.y0, r.y1),
        1 => -kSin(r.y0, r.y1, 1),
        2 => -kCos(r.y0, r.y1),
        else => kSin(r.y0, r.y1, 1),
    };
    assert(@abs(v) <= 1.0);
    return v;
}

/// tan(x).
pub fn tan(x: f64) f64 {
    const ix = high(x) & 0x7fffffff;
    if (ix <= 0x3fe921fb) {
        if (ix < 0x3e400000) return x;
        return kTan(x, 0.0, 0);
    }
    if (ix >= 0x7ff00000) return x - x;
    const r = remPio2(x);
    assert(!std.math.isNan(r.y0));
    return kTan(r.y0, r.y1, r.n & 1);
}
