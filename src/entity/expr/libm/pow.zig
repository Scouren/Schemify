//! pow, hypot, scalbn. Line-for-line port of Rust `libm 0.2.16` (FreeBSD e_pow.c, musl hypot.c,
//! libm's generic scalbn): bit-identical on every target. Pure; overflow is inf, x<0 to a
//! non-integer power is NaN.

const std = @import("std");
const assert = std.debug.assert;

fn bits(x: f64) u64 {
    return @bitCast(x);
}

fn high(x: f64) u32 {
    return @truncate(bits(x) >> 32);
}

fn withLow(x: f64, lo: u32) f64 {
    return @bitCast((bits(x) & 0xFFFF_FFFF_0000_0000) | lo);
}

fn withHigh(x: f64, hi: u32) f64 {
    return @bitCast((bits(x) & 0xFFFF_FFFF) | (@as(u64, hi) << 32));
}

/// Shift left with Rust's bit semantics (bits shifted out are dropped, no overflow trap).
fn shl(x: i32, s: i32) i32 {
    assert(s >= 0);
    assert(s < 32);
    return @bitCast(@as(u32, @bitCast(x)) << @intCast(s));
}

/// x · 2^n, exact unless the result over- or underflows.
pub fn scalbn(x_in: f64, n_in: i32) f64 {
    const exp_max: i32 = 1023;
    const exp_min: i32 = -1022;
    var x = x_in;
    var n = n_in;
    const f_exp_max: f64 = @bitCast(@as(u64, 2046) << 52);
    const f_exp_min: f64 = @bitCast(@as(u64, 1) << 52);
    const f_pow_subnorm: f64 = @bitCast(@as(u64, 53 + 1023) << 52);
    if (n > exp_max) {
        x *= f_exp_max;
        n -= exp_max;
        if (n > exp_max) {
            x *= f_exp_max;
            n -= exp_max;
            if (n > exp_max) n = exp_max;
        }
    } else if (n < exp_min) {
        const mul = f_exp_min * f_pow_subnorm;
        const add = -exp_min - 53;
        x *= mul;
        n += add;
        if (n < exp_min) {
            x *= mul;
            n += add;
            if (n < exp_min) n = exp_min;
        }
    }
    assert(n >= exp_min);
    assert(n <= exp_max);
    const scale: f64 = @bitCast(@as(u64, @intCast(1023 + n)) << 52);
    return x * scale;
}

const split: f64 = 134217728.0 + 1.0;

fn sq(x: f64) [2]f64 {
    const xc = x * split;
    const xh = x - xc + xc;
    const xl = x - xh;
    const hi = x * x;
    const lo = xh * xh - hi + 2.0 * xh * xl + xl * xl;
    // hi + lo is x² to twice the precision: lo is below hi's last place.
    assert(!(@abs(lo) > @abs(hi)));
    return .{ hi, lo };
}

/// √(x² + y²) without undue overflow or underflow.
pub fn hypot(x_in: f64, y_in: f64) f64 {
    const x1p700: f64 = @bitCast(@as(u64, 0x6bb0000000000000));
    const x1p_700: f64 = @bitCast(@as(u64, 0x1430000000000000));
    var uxi = bits(x_in) & (std.math.maxInt(u64) >> 1);
    var uyi = bits(y_in) & (std.math.maxInt(u64) >> 1);
    if (uxi < uyi) {
        const uti = uxi;
        uxi = uyi;
        uyi = uti;
    }
    const ex: i64 = @intCast(uxi >> 52);
    const ey: i64 = @intCast(uyi >> 52);
    var x: f64 = @bitCast(uxi);
    var y: f64 = @bitCast(uyi);
    if (ey == 0x7ff) return y;
    if (ex == 0x7ff or uyi == 0) return x;
    if (ex - ey > 64) return x + y;
    var z: f64 = 1.0;
    if (ex > 0x3ff + 510) {
        z = x1p700;
        x *= x1p_700;
        y *= x1p_700;
    } else if (ey < 0x3ff - 450) {
        z = x1p_700;
        x *= x1p700;
        y *= x1p700;
    }
    const hx = sq(x);
    const hy = sq(y);
    assert(hx[0] >= hy[0]);
    assert(x >= y); // the larger magnitude is x after the swap
    return z * @sqrt(hy[1] + hx[1] + hy[0] + hx[0]);
}

const bp = [2]f64{ 1.0, 1.5 };
const dp_h = [2]f64{ 0.0, 5.84962487220764160156e-01 };
const dp_l = [2]f64{ 0.0, 1.35003920212974897128e-08 };
const two53: f64 = 9007199254740992.0;
const huge: f64 = 1.0e300;
const tiny: f64 = 1.0e-300;
const l1: f64 = 5.99999999999994648725e-01;
const l2: f64 = 4.28571428578550184252e-01;
const l3: f64 = 3.33333329818377432918e-01;
const l4: f64 = 2.72728123808534006489e-01;
const l5: f64 = 2.30660745775561754067e-01;
const l6: f64 = 2.06975017800338417784e-01;
const p1: f64 = 1.66666666666666019037e-01;
const p2: f64 = -2.77777777770155933842e-03;
const p3: f64 = 6.61375632143793436117e-05;
const p4: f64 = -1.65339022054652515390e-06;
const p5: f64 = 4.13813679705723846039e-08;
const lg2: f64 = 6.93147180559945286227e-01;
const lg2_h: f64 = 6.93147182464599609375e-01;
const lg2_l: f64 = -1.90465429995776804525e-09;
const ovt: f64 = 8.0085662595372944372e-017;
const cp: f64 = 9.61796693925975554329e-01;
const cp_h: f64 = 9.61796700954437255859e-01;
const cp_l: f64 = -7.02846165095275826516e-09;
const ivln2: f64 = 1.44269504088896338700e+00;
const ivln2_h: f64 = 1.44269502162933349609e+00;
const ivln2_l: f64 = 1.92596299112661746887e-08;

/// The decoded operands of `pow`: high/low words and absolute high words.
const Words = struct { hx: i32, lx: u32, hy: i32, ly: u32, ix: i32, iy: i32 };

fn words(x: f64, y: f64) Words {
    const hx: i32 = @bitCast(high(x));
    const hy: i32 = @bitCast(high(y));
    const w: Words = .{
        .hx = hx,
        .lx = @truncate(bits(x)),
        .hy = hy,
        .ly = @truncate(bits(y)),
        .ix = hx & 0x7fffffff,
        .iy = hy & 0x7fffffff,
    };
    assert(w.ix >= 0);
    assert(w.iy >= 0);
    return w;
}

/// 0 y not an integer, 1 odd integer, 2 even integer (only computed for x < 0).
fn yIsInt(w: Words) i32 {
    assert(w.iy >= 0);
    if (w.hx >= 0) return 0;
    if (w.iy >= 0x43400000) return 2;
    if (w.iy < 0x3ff00000) return 0;
    const k = (w.iy >> 20) - 0x3ff;
    if (k > 20) {
        const j: i32 = @bitCast(w.ly >> @intCast(52 - k));
        if (shl(j, 52 - k) == @as(i32, @bitCast(w.ly))) return 2 - (j & 1);
    } else if (w.ly == 0) {
        const j = w.iy >> @intCast(20 - k);
        if (shl(j, 20 - k) == w.iy) return 2 - (j & 1);
    }
    assert(w.iy >= 0x3ff00000); // |y| ≥ 1 here: smaller is never an integer
    return 0;
}

/// Answers for y = ±inf, ±1, 2, 0.5 and x = ±0, ±inf, ±1; null when none applies.
fn special(x: f64, y: f64, w: Words, yisint: i32) ?f64 {
    assert(yisint >= 0);
    assert(yisint <= 2);
    if (w.ly == 0) {
        if (w.iy == 0x7ff00000) {
            if (((w.ix - 0x3ff00000) | @as(i32, @bitCast(w.lx))) == 0) return 1.0;
            if (w.ix >= 0x3ff00000) return if (w.hy >= 0) y else 0.0;
            return if (w.hy >= 0) 0.0 else -y;
        }
        if (w.iy == 0x3ff00000) return if (w.hy >= 0) x else 1.0 / x;
        if (w.hy == 0x40000000) return x * x;
        if (w.hy == 0x3fe00000 and w.hx >= 0) return @sqrt(x);
    }
    if (w.lx == 0 and (w.ix == 0x7ff00000 or w.ix == 0 or w.ix == 0x3ff00000)) {
        var z = @abs(x);
        if (w.hy < 0) z = 1.0 / z;
        if (w.hx < 0) {
            if (((w.ix - 0x3ff00000) | yisint) == 0) {
                z = (z - z) / (z - z);
            } else if (yisint == 1) {
                z = -z;
            }
        }
        return z;
    }
    return null;
}

/// log2(|x|) as t1 + t2 for |y| > 2^31 with x near 1.
fn logNearOne(ax: f64) [2]f64 {
    const t = ax - 1.0;
    assert(@abs(t) < 2.0); // |x| near 1 (|y| > 2^31 path)
    const w = (t * t) * (0.5 - t * (0.3333333333333333333333 - t * 0.25));
    const u = ivln2_h * t;
    const v = t * ivln2_l - w * ivln2;
    const t1 = withLow(u + v, 0);
    assert(!std.math.isNan(t1));
    return .{ t1, v - (t1 - u) };
}

/// log2(|x|) as t1 + t2, extra precise.
fn log2Split(ax_in: f64, ix_in: i32) [2]f64 {
    var ax = ax_in;
    var ix = ix_in;
    var n: i32 = 0;
    assert(ax_in > 0);
    if (ix < 0x00100000) {
        ax *= two53;
        n -= 53;
        ix = @bitCast(high(ax));
    }
    n += (ix >> 20) - 0x3ff;
    const j = ix & 0x000fffff;
    var k: usize = 0;
    ix = j | 0x3ff00000;
    if (j <= 0x3988E) {
        k = 0;
    } else if (j < 0xBB67A) {
        k = 1;
    } else {
        k = 0;
        n += 1;
        ix -= 0x00100000;
    }
    ax = withHigh(ax, @bitCast(ix));
    const u = ax - bp[k];
    const v = 1.0 / (ax + bp[k]);
    const ss = u * v;
    const s_h = withLow(ss, 0);
    const ixu: u32 = @bitCast(ix);
    const t_h0 = withHigh(
        0.0,
        ((ixu >> 1) | 0x20000000) + 0x00080000 + (@as(u32, @intCast(k)) << 18),
    );
    const t_l0 = ax - (t_h0 - bp[k]);
    const s_l = v * ((u - s_h * t_h0) - s_h * t_l0);
    const s2 = ss * ss;
    var r = s2 * s2 * (l1 + s2 * (l2 + s2 * (l3 + s2 * (l4 + s2 * (l5 + s2 * l6)))));
    r += s_l * (s_h + ss);
    const s2h = s_h * s_h;
    const t_h = withLow(3.0 + s2h + r, 0);
    const t_l = r - ((t_h - 3.0) - s2h);
    const uu = s_h * t_h;
    const vv = s_l * t_h + t_l * ss;
    const p_h = withLow(uu + vv, 0);
    const p_l = vv - (p_h - uu);
    const z_h = cp_h * p_h;
    const z_l = cp_l * p_h + p_l * cp + dp_l[k];
    const tn: f64 = @floatFromInt(n);
    const t1 = withLow(((z_h + z_l) + dp_h[k]) + tn, 0);
    assert(!std.math.isNan(t1));
    return .{ t1, z_l - (((t1 - tn) - dp_h[k]) - z_h) };
}

/// x^y.
pub fn pow(x: f64, y: f64) f64 {
    const w = words(x, y);
    assert(w.ix == (w.hx & 0x7fffffff));
    if ((@as(u32, @bitCast(w.iy)) | w.ly) == 0) return 1.0;
    if (w.hx == 0x3ff00000 and w.lx == 0) return 1.0;
    if (w.ix > 0x7ff00000 or (w.ix == 0x7ff00000 and w.lx != 0) or
        w.iy > 0x7ff00000 or (w.iy == 0x7ff00000 and w.ly != 0))
    {
        return x + y;
    }
    const yisint = yIsInt(w);
    assert(yisint >= 0); // 0 not an integer, 1 odd, 2 even
    assert(yisint <= 2);
    if (special(x, y, w, yisint)) |z| return z;
    var s: f64 = 1.0;
    if (w.hx < 0) {
        if (yisint == 0) return (x - x) / (x - x);
        if (yisint == 1) s = -1.0;
    }
    var t: [2]f64 = undefined;
    if (w.iy > 0x41e00000) {
        if (w.iy > 0x43f00000) {
            if (w.ix <= 0x3fefffff) return if (w.hy < 0) huge * huge else tiny * tiny;
            if (w.ix >= 0x3ff00000) return if (w.hy > 0) huge * huge else tiny * tiny;
        }
        if (w.ix < 0x3fefffff) return if (w.hy < 0) s * huge * huge else s * tiny * tiny;
        if (w.ix > 0x3ff00000) return if (w.hy > 0) s * huge * huge else s * tiny * tiny;
        t = logNearOne(@abs(x));
    } else {
        t = log2Split(@abs(x), w.ix);
    }
    assert(s == 1.0 or s == -1.0);
    return exp2Split(y, t[0], t[1], s);
}

/// s · 2^(y·(t1 + t2)) with over/underflow handling.
fn exp2Split(y: f64, t1: f64, t2: f64, s: f64) f64 {
    assert(s == 1.0 or s == -1.0);
    const y1 = withLow(y, 0);
    const p_l = (y - y1) * t1 + y * t2;
    var p_h = y1 * t1;
    var z = p_l + p_h;
    var j: i32 = @bitCast(high(z));
    const i: i32 = @bitCast(@as(u32, @truncate(bits(z))));
    if (j >= 0x40900000) {
        if (((j - 0x40900000) | i) != 0) return s * huge * huge;
        if (p_l + ovt > z - p_h) return s * huge * huge;
    } else if ((j & 0x7fffffff) >= 0x4090cc00) {
        if (((@as(u32, @bitCast(j)) -% 0xc090cc00) | @as(u32, @bitCast(i))) != 0) {
            return s * tiny * tiny;
        }
        if (p_l <= z - p_h) return s * tiny * tiny;
    }
    const ia = j & 0x7fffffff;
    var k = (ia >> 20) - 0x3ff;
    var n: i32 = 0;
    if (ia > 0x3fe00000) {
        n = j + (@as(i32, 0x00100000) >> @intCast(k + 1));
        k = ((n & 0x7fffffff) >> 20) - 0x3ff;
        const t = withHigh(0.0, @bitCast(n & ~(@as(i32, 0x000fffff) >> @intCast(k))));
        n = ((n & 0x000fffff) | 0x00100000) >> @intCast(20 - k);
        if (j < 0) n = -n;
        p_h -= t;
    }
    const t = withLow(p_l + p_h, 0);
    const u = t * lg2_h;
    const v = (p_l - (t - p_h)) * lg2 + t * lg2_l;
    z = u + v;
    const w = v - (z - u);
    const tt = z * z;
    const t1b = z - tt * (p1 + tt * (p2 + tt * (p3 + tt * (p4 + tt * p5))));
    const r = (z * t1b) / (t1b - 2.0) - (w + z * w);
    z = 1.0 - (r - z);
    j = @bitCast(high(z));
    j +%= shl(n, 20);
    if ((j >> 20) <= 0) {
        z = scalbn(z, n);
    } else {
        z = withHigh(z, @bitCast(j));
    }
    assert(!std.math.isNan(z) or std.math.isNan(y));
    return s * z;
}
