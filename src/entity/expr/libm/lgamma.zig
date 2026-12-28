//! lgamma, log1p. Line-for-line port of Rust `libm 0.2.16` (FreeBSD e_lgamma_r.c, s_log1p.c):
//! bit-identical on every target. Pure; poles are +inf, domain errors are NaN.

const std = @import("std");
const assert = std.debug.assert;
const trig = @import("trig.zig");
const log = @import("exp.zig").log;

const pi: f64 = 3.14159265358979311600e+00;
const a0: f64 = 7.72156649015328655494e-02;
const a1: f64 = 3.22467033424113591611e-01;
const a2: f64 = 6.73523010531292681824e-02;
const a3: f64 = 2.05808084325167332806e-02;
const a4: f64 = 7.38555086081402883957e-03;
const a5: f64 = 2.89051383673415629091e-03;
const a6: f64 = 1.19270763183362067845e-03;
const a7: f64 = 5.10069792153511336608e-04;
const a8: f64 = 2.20862790713908385557e-04;
const a9: f64 = 1.08011567247583939954e-04;
const a10: f64 = 2.52144565451257326939e-05;
const a11: f64 = 4.48640949618915160150e-05;
const tc: f64 = 1.46163214496836224576e+00;
const tf: f64 = -1.21486290535849611461e-01;
const tt: f64 = -3.63867699703950536541e-18;
const t0: f64 = 4.83836122723810047042e-01;
const t1: f64 = -1.47587722994593911752e-01;
const t2: f64 = 6.46249402391333854778e-02;
const t3: f64 = -3.27885410759859649565e-02;
const t4: f64 = 1.79706750811820387126e-02;
const t5: f64 = -1.03142241298341437450e-02;
const t6: f64 = 6.10053870246291332635e-03;
const t7: f64 = -3.68452016781138256760e-03;
const t8: f64 = 2.25964780900612472250e-03;
const t9: f64 = -1.40346469989232843813e-03;
const t10: f64 = 8.81081882437654011382e-04;
const t11: f64 = -5.38595305356740546715e-04;
const t12: f64 = 3.15632070903625950361e-04;
const t13: f64 = -3.12754168375120860518e-04;
const t14: f64 = 3.35529192635519073543e-04;
const uu0: f64 = -7.72156649015328655494e-02;
const uu1: f64 = 6.32827064025093366517e-01;
const uu2: f64 = 1.45492250137234768737e+00;
const uu3: f64 = 9.77717527963372745603e-01;
const uu4: f64 = 2.28963728064692451092e-01;
const uu5: f64 = 1.33810918536787660377e-02;
const v1: f64 = 2.45597793713041134822e+00;
const v2: f64 = 2.12848976379893395361e+00;
const v3: f64 = 7.69285150456672783825e-01;
const v4: f64 = 1.04222645593369134254e-01;
const v5: f64 = 3.21709242282423911810e-03;
const s0: f64 = -7.72156649015328655494e-02;
const s1: f64 = 2.14982415960608852501e-01;
const s2: f64 = 3.25778796408930981787e-01;
const s3: f64 = 1.46350472652464452805e-01;
const s4: f64 = 2.66422703033638609560e-02;
const s5: f64 = 1.84028451407337715652e-03;
const s6: f64 = 3.19475326584100867617e-05;
const r1: f64 = 1.39200533467621045958e+00;
const r2: f64 = 7.21935547567138069525e-01;
const r3: f64 = 1.71933865632803078993e-01;
const r4: f64 = 1.86459191715652901344e-02;
const r5: f64 = 7.77942496381893596434e-04;
const r6: f64 = 7.32668430744625636189e-06;
const w0: f64 = 4.18938533204672725052e-01;
const w1: f64 = 8.33333333333329678849e-02;
const w2: f64 = -2.77777777728775536470e-03;
const w3: f64 = 7.93650558643019558500e-04;
const w4: f64 = -5.95187557450339963135e-04;
const w5: f64 = 8.36339918996282139126e-04;
const w6: f64 = -1.63092934096575273989e-03;

/// sin(πx) for x > 2^-100; the sign at a zero is arbitrary.
fn sinPi(x_in: f64) f64 {
    assert(x_in > 0);
    var x = 2.0 * (x_in * 0.5 - @floor(x_in * 0.5)); // x mod 2.0
    var n: i32 = @intFromFloat(x * 4.0);
    assert(n >= 0);
    assert(n < 8);
    n = @divTrunc(n + 1, 2);
    x -= @as(f64, @floatFromInt(n)) * 0.5;
    x *= pi;
    return switch (n) {
        1 => trig.kCos(x, 0.0),
        2 => trig.kSin(-x, 0.0, 0),
        3 => -trig.kCos(x, 0.0),
        else => trig.kSin(x, 0.0, 0),
    };
}

/// lgamma(x) for 0 < x < 2 (x not 1), `ix` its high word without the sign.
fn belowTwo(x: f64, ix: u32) f64 {
    assert(x > 0);
    assert(x < 2);
    assert(ix < 0x40000000);
    var r: f64 = 0;
    var y: f64 = undefined;
    var i: u2 = undefined;
    if (ix <= 0x3feccccc) {
        r = -log(x); // lgamma(x) = lgamma(x+1) - log(x)
        if (ix >= 0x3FE76944) {
            y = 1.0 - x;
            i = 0;
        } else if (ix >= 0x3FCDA661) {
            y = x - (tc - 1.0);
            i = 1;
        } else {
            y = x;
            i = 2;
        }
    } else if (ix >= 0x3FFBB4C3) {
        y = 2.0 - x; // [1.7316, 2]
        i = 0;
    } else if (ix >= 0x3FF3B4C4) {
        y = x - tc; // [1.23, 1.73]
        i = 1;
    } else {
        y = x - 1.0;
        i = 2;
    }
    switch (i) {
        0 => {
            const z = y * y;
            const p1 = a0 + z * (a2 + z * (a4 + z * (a6 + z * (a8 + z * a10))));
            const p2 = z * (a1 + z * (a3 + z * (a5 + z * (a7 + z * (a9 + z * a11)))));
            const p = y * p1 + p2;
            r += p - 0.5 * y;
        },
        1 => {
            const z = y * y;
            const w = z * y;
            const p1 = t0 + w * (t3 + w * (t6 + w * (t9 + w * t12)));
            const p2 = t1 + w * (t4 + w * (t7 + w * (t10 + w * t13)));
            const p3 = t2 + w * (t5 + w * (t8 + w * (t11 + w * t14)));
            const p = z * p1 - (tt - w * (p2 + y * p3));
            r += tf + p;
        },
        else => {
            const p1 = y * (uu0 + y * (uu1 + y * (uu2 + y * (uu3 + y * (uu4 + y * uu5)))));
            const p2 = 1.0 + y * (v1 + y * (v2 + y * (v3 + y * (v4 + y * v5))));
            r += -0.5 * y + p1 / p2;
        },
    }
    return r;
}

/// lgamma(x) for 2 ≤ x < 8: lgamma(1+s) = log(s) + lgamma(s) down to [2, 3].
fn belowEight(x: f64) f64 {
    assert(x >= 2);
    assert(x < 8);
    const i: i32 = @intFromFloat(x);
    const y = x - @as(f64, @floatFromInt(i));
    const p = y * (s0 + y * (s1 + y * (s2 + y * (s3 + y * (s4 + y * (s5 + y * s6))))));
    const q = 1.0 + y * (r1 + y * (r2 + y * (r3 + y * (r4 + y * (r5 + y * r6)))));
    var r = 0.5 * y + p / q;
    var z: f64 = 1.0;
    if (i >= 7) z *= y + 6.0;
    if (i >= 6) z *= y + 5.0;
    if (i >= 5) z *= y + 4.0;
    if (i >= 4) z *= y + 3.0;
    if (i >= 3) {
        z *= y + 2.0;
        r += log(z);
    }
    assert(z >= 1.0);
    return r;
}

/// ln|Γ(x)|: +inf at 0 and the negative integers, x·x for ±inf and NaN.
pub fn lgamma(x_in: f64) f64 {
    var x = x_in;
    const u: u64 = @bitCast(x);
    const sign = (u >> 63) != 0;
    const ix: u32 = @as(u32, @truncate(u >> 32)) & 0x7fffffff;
    if (ix >= 0x7ff00000) return x * x;
    if (ix < (0x3ff - 70) << 20) {
        if (sign) x = -x; // |x| < 2^-70: -log(|x|)
        return -log(x);
    }
    var nadj: f64 = 0.0;
    if (sign) {
        x = -x;
        var t = sinPi(x);
        if (t == 0.0) return 1.0 / (x - x); // a negative integer
        if (!(t > 0.0)) t = -t;
        nadj = log(pi / (t * x));
    }
    assert(x > 0);
    var r: f64 = undefined;
    if ((ix == 0x3ff00000 or ix == 0x40000000) and (u & 0xffffffff) == 0) {
        r = 0.0;
    } else if (ix < 0x40000000) {
        r = belowTwo(x, ix);
    } else if (ix < 0x40200000) {
        r = belowEight(x);
    } else if (ix < 0x43900000) {
        const t = log(x); // 8 ≤ x < 2^58
        const z = 1.0 / x;
        const y = z * z;
        const w = w0 + z * (w1 + y * (w2 + y * (w3 + y * (w4 + y * (w5 + y * w6)))));
        r = (x - 0.5) * (t - 1.0) + w;
    } else {
        r = x * (log(x) - 1.0);
    }
    if (sign) r = nadj - r;
    return r;
}

const ln2_hi: f64 = 6.93147180369123816490e-01;
const ln2_lo: f64 = 1.90821492927058770002e-10;
const lg1: f64 = 6.666666666666735130e-01;
const lg2: f64 = 3.999999999940941908e-01;
const lg3: f64 = 2.857142874366239149e-01;
const lg4: f64 = 2.222219843214978396e-01;
const lg5: f64 = 1.818357216161805012e-01;
const lg6: f64 = 1.531383769920937332e-01;
const lg7: f64 = 1.479819860511658591e-01;

/// ln(1 + x), accurate near 0: -inf at -1, NaN below.
pub fn log1p(x: f64) f64 {
    var ui: u64 = @bitCast(x);
    var f: f64 = 0;
    var c: f64 = 0;
    const hx: u32 = @truncate(ui >> 32);
    var k: i32 = 1;
    if (hx < 0x3fda827a or (hx >> 31) > 0) {
        if (hx >= 0xbff00000) { // x ≤ -1
            if (x == -1.0) return x / 0.0;
            return (x - x) / 0.0;
        }
        if (hx << 1 < 0x3ca00000 << 1) return x; // |x| < 2^-53
        if (hx <= 0xbfd2bec4) { // √2/2 ≤ 1+x < √2
            k = 0;
            c = 0;
            f = x;
        }
    } else if (hx >= 0x7ff00000) {
        return x;
    }
    if (k > 0) {
        ui = @bitCast(1.0 + x);
        var hu: u32 = @truncate(ui >> 32);
        hu += 0x3ff00000 - 0x3fe6a09e;
        k = @as(i32, @intCast(hu >> 20)) - 0x3ff;
        if (k < 54) {
            const v: f64 = @bitCast(ui);
            c = if (k >= 2) 1.0 - (v - x) else x - (v - 1.0);
            c /= v;
        } else {
            c = 0;
        }
        hu = (hu & 0x000fffff) + 0x3fe6a09e; // reduce u into [√2/2, √2]
        ui = (@as(u64, hu) << 32) | (ui & 0xffffffff);
        f = @as(f64, @bitCast(ui)) - 1.0;
    }
    assert(@abs(f) < 0.42 or std.math.isNan(f));
    const hfsq = 0.5 * f * f;
    const s = f / (2.0 + f);
    const z = s * s;
    const w = z * z;
    const tw1 = w * (lg2 + w * (lg4 + w * lg6));
    const tw2 = z * (lg1 + w * (lg3 + w * (lg5 + w * lg7)));
    const r = tw2 + tw1;
    const dk: f64 = @floatFromInt(k);
    return s * (hfsq + r) + (dk * ln2_lo + c) - hfsq + f + dk * ln2_hi;
}

fn golden(blob: []const u8, at: *usize, f: *const fn (f64) f64, name: []const u8) !void {
    assert(at.* + 4 <= blob.len);
    const n = std.mem.readInt(u32, blob[at.*..][0..4], .little);
    at.* += 4;
    assert(at.* + @as(usize, n) * 16 <= blob.len);
    var bad: u32 = 0;
    for (0..n) |_| {
        const x: f64 = @bitCast(std.mem.readInt(u64, blob[at.*..][0..8], .little));
        const want = std.mem.readInt(u64, blob[at.*..][8..16], .little);
        at.* += 16;
        const got: u64 = @bitCast(f(x));
        if (got == want) continue;
        // tidy: allow(print-in-loop) at most 8 lines, only on a failing test
        if (bad < 8) std.debug.print(
            "{s}({x}) = {x}, main {x}\n",
            .{ name, @as(u64, @bitCast(x)), got, want },
        );
        bad += 1;
    }
    try std.testing.expectEqual(0, bad);
}

test "lgamma and log1p are bit-identical to the goldens" {
    const gpa = std.testing.allocator;
    const blob = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "tests/fixtures/expr/lgamma/lgamma_log1p.bin",
        gpa,
        .limited(16 << 20),
    );
    defer gpa.free(blob);
    var at: usize = 0;
    try golden(blob, &at, lgamma, "lgamma");
    try golden(blob, &at, log1p, "log1p");
    try std.testing.expectEqual(blob.len, at);
}
