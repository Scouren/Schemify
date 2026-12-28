//! Deterministic math: `Cnum`, the complex `cnum` value and FFT sample, with textbook operators,
//! and the real and complex elementary functions over `libm`. Pure; a zero divisor or a pole gives
//! non-finite parts, which callers turn into X010.

const std = @import("std");
const assert = std.debug.assert;
const libm = @import("libm.zig");
const Builtin = @import("builtin.zig").Builtin;

/// π (`0x400921FB54442D18`).
pub const pi: f64 = @bitCast(@as(u64, 0x400921FB54442D18));
/// π/2.
const frac_pi_2: f64 = @bitCast(@as(u64, 0x3FF921FB54442D18));
/// ln 10.
const ln_10: f64 = @bitCast(@as(u64, 0x40026BB1BBB55516));
/// Rust `to_degrees`'s factor 180/π.
pub const rad_to_deg: f64 = @bitCast(@as(u64, 0x404CA5DC1A63C1F8));

comptime {
    assert(pi == std.math.pi);
    assert(frac_pi_2 == std.math.pi / 2.0);
    assert(ln_10 == std.math.ln10);
}

/// A complex number over two f64s.
pub const Cnum = struct {
    re: f64,
    im: f64,

    /// re + i·im.
    pub fn init(re: f64, im: f64) Cnum {
        return .{ .re = re, .im = im };
    }

    /// The conjugate re - i·im.
    pub fn conj(a: Cnum) Cnum {
        return .{ .re = a.re, .im = -a.im };
    }

    /// a + b.
    pub fn add(a: Cnum, b: Cnum) Cnum {
        return .{ .re = a.re + b.re, .im = a.im + b.im };
    }

    /// a - b.
    pub fn sub(a: Cnum, b: Cnum) Cnum {
        return .{ .re = a.re - b.re, .im = a.im - b.im };
    }

    /// a · b, textbook.
    pub fn mul(a: Cnum, b: Cnum) Cnum {
        return .{ .re = a.re * b.re - a.im * b.im, .im = a.re * b.im + a.im * b.re };
    }

    /// a / b, textbook (no scaling).
    pub fn div(a: Cnum, b: Cnum) Cnum {
        const d = b.re * b.re + b.im * b.im;
        return .{ .re = (a.re * b.re + a.im * b.im) / d, .im = (a.im * b.re - a.re * b.im) / d };
    }

    /// a · k.
    pub fn scale(a: Cnum, k: f64) Cnum {
        return .{ .re = a.re * k, .im = a.im * k };
    }

    /// a / k.
    pub fn divScalar(a: Cnum, k: f64) Cnum {
        return .{ .re = a.re / k, .im = a.im / k };
    }

    /// -a.
    pub fn neg(a: Cnum) Cnum {
        return .{ .re = -a.re, .im = -a.im };
    }
};

/// |z| through `libm.hypot`.
pub fn norm(z: Cnum) f64 {
    const m = libm.hypot(z.re, z.im);
    assert(m >= 0 or std.math.isNan(m));
    return m;
}

/// Real elementary function `b` at x. Asserts `b.elementary()`.
pub fn real(b: Builtin, x: f64) f64 {
    assert(b.elementary());
    const r = switch (b) {
        .sqrt => @sqrt(x),
        .exp => libm.exp(x),
        .ln => libm.log(x),
        .log10 => libm.log10(x),
        .sin => libm.sin(x),
        .cos => libm.cos(x),
        .tan => libm.tan(x),
        .asin => libm.asin(x),
        .acos => libm.acos(x),
        .atan => libm.atan(x),
        .sinh => libm.sinh(x),
        .cosh => libm.cosh(x),
        .tanh => libm.tanh(x),
        else => unreachable, // elementary asserted above
    };
    // Every elementary function propagates NaN (libm's special cases).
    if (std.math.isNan(x)) assert(std.math.isNan(r));
    return r;
}

/// Complex elementary function `b` at z (principal branches). Asserts `b.elementary()`.
// tidy: allow(recursion) depth ≤ 2: tan/tanh/acos call sin/cos/sinh/cosh/asin, which do not recurse
pub fn complex(b: Builtin, z: Cnum) Cnum {
    assert(b.elementary());
    const i = Cnum.init(0.0, 1.0);
    const one = Cnum.init(1.0, 0.0);
    return switch (b) {
        .sqrt => csqrt(z),
        .exp => cexp(z),
        .ln => cln(z),
        .log10 => cln(z).divScalar(ln_10),
        .sin => .{ .re = libm.sin(z.re) * libm.cosh(z.im), .im = libm.cos(z.re) * libm.sinh(z.im) },
        .cos => .{
            .re = libm.cos(z.re) * libm.cosh(z.im),
            .im = -libm.sin(z.re) * libm.sinh(z.im),
        },
        .tan => complex(.sin, z).div(complex(.cos, z)),
        .sinh => .{
            .re = libm.sinh(z.re) * libm.cos(z.im),
            .im = libm.cosh(z.re) * libm.sin(z.im),
        },
        .cosh => .{
            .re = libm.cosh(z.re) * libm.cos(z.im),
            .im = libm.sinh(z.re) * libm.sin(z.im),
        },
        .tanh => complex(.sinh, z).div(complex(.cosh, z)),
        .asin => i.neg().mul(cln(i.mul(z).add(csqrt(one.sub(z.mul(z)))))),
        .acos => Cnum.init(frac_pi_2, 0.0).sub(complex(.asin, z)),
        .atan => i.scale(0.5).mul(cln(one.sub(i.mul(z))).sub(cln(one.add(i.mul(z))))),
        else => unreachable, // elementary asserted above
    };
}

/// a^b, principal branch; 0^b is 0 for Re b > 0, else NaN.
pub fn cpow(a: Cnum, b: Cnum) Cnum {
    if (a.re == 0.0 and a.im == 0.0) {
        if (b.re > 0.0) return Cnum.init(0.0, 0.0);
        return Cnum.init(std.math.nan(f64), std.math.nan(f64));
    }
    const r = cexp(b.mul(cln(a)));
    // a^0 = 1 for every nonzero finite a.
    const b_zero = b.re == 0.0 and b.im == 0.0;
    assert(!b_zero or !std.math.isFinite(a.re) or !std.math.isFinite(a.im) or r.re == 1.0);
    return r;
}

fn cexp(z: Cnum) Cnum {
    const e = libm.exp(z.re);
    assert(e >= 0 or std.math.isNan(e));
    return .{ .re = e * libm.cos(z.im), .im = e * libm.sin(z.im) };
}

fn cln(z: Cnum) Cnum {
    const arg = libm.atan2(z.im, z.re);
    assert(@abs(arg) <= pi or std.math.isNan(arg));
    return .{ .re = libm.log(norm(z)), .im = arg };
}

/// Principal square root, Kahan's formulation with power-of-two prescaling near the ends of
/// the f64 range.
fn csqrt(z: Cnum) Cnum {
    if (z.re == 0.0 and z.im == 0.0) return .{ .re = 0.0, .im = z.im };
    const m = @max(@abs(z.re), @abs(z.im));
    const k: i32 = if (m < std.math.floatMin(f64) * 4.0)
        54
    else if (m > std.math.floatMax(f64) / 8.0) -4 else 0;
    const s = Cnum.init(libm.scalbn(z.re, k), libm.scalbn(z.im, k));
    const t = @sqrt((@abs(s.re) + norm(s)) * 0.5);
    assert(!(t <= 0.0)); // z ≠ 0, so the root's magnitude is positive (or NaN)
    const root = if (s.re >= 0.0)
        Cnum.init(t, s.im / (2.0 * t))
    else
        Cnum.init(@abs(s.im) / (2.0 * t), std.math.copysign(t, s.im));
    const back = @divTrunc(-k, 2);
    const r = Cnum.init(libm.scalbn(root.re, back), libm.scalbn(root.im, back));
    assert(r.re >= 0.0 or std.math.isNan(r.re));
    return r;
}

// ---- tests ----

const Lcg = struct {
    s: u64 = 0x9e37_79b9_7f4a_7c15,

    fn next(l: *Lcg) f64 {
        l.s = l.s *% 6364136223846793005 +% 1442695040888963407;
        const m = @as(f64, @floatFromInt(l.s >> 11)) / @as(f64, @floatFromInt(@as(u64, 1) << 53));
        const e = (@as(f64, @floatFromInt(l.s & 0xff)) - 128.0) / 8.0;
        return (m * 2.0 - 1.0) * libm.pow(10.0, e);
    }
};

test "a zero divisor gives non-finite parts" {
    const q = Cnum.init(1.0, 1.0).div(Cnum.init(0.0, 0.0));
    try std.testing.expect(!std.math.isFinite(q.re));
    try std.testing.expect(!std.math.isFinite(q.im));
    var l: Lcg = .{};
    for (0..1000) |_| {
        const a = Cnum.init(l.next(), l.next());
        const b = Cnum.init(l.next(), l.next());
        // a - b is a + (-b) bit for bit; a + b commutes.
        try std.testing.expectEqual(a.sub(b), a.add(b.neg()));
        try std.testing.expectEqual(a.add(b), b.add(a));
    }
}

fn near(a: Cnum, b: Cnum, tol: f64) bool {
    assert(tol > 0);
    return norm(a.sub(b)) <= tol * (1.0 + norm(b));
}

test "complex functions agree with their real forms and identities" {
    const zs = [_]Cnum{
        Cnum.init(0.3, -1.7), Cnum.init(-2.5, 0.4),  Cnum.init(1.0, 0.0),
        Cnum.init(0.0, -3.0), Cnum.init(-0.7, -0.2),
    };
    for (zs) |z| {
        try std.testing.expect(near(complex(.exp, complex(.ln, z)), z, 1e-12));
        const s = complex(.sqrt, z);
        try std.testing.expect(near(s.mul(s), z, 1e-12));
        try std.testing.expect(near(complex(.sin, complex(.asin, z)), z, 1e-12));
        try std.testing.expect(near(complex(.tan, complex(.atan, z)), z, 1e-12));
        try std.testing.expect(near(complex(.cos, complex(.acos, z)), z, 1e-12));
    }
    try std.testing.expectEqual(Cnum.init(0, 0), cpow(Cnum.init(0, 0), Cnum.init(2, 0)));
    const sq = cpow(Cnum.init(0, 1), Cnum.init(2, 0));
    try std.testing.expectEqual(@as(f64, -1.0), sq.re);
    try std.testing.expectEqual(@as(f64, 1.2246467991473532e-16), sq.im);
}

test "sqrt of a subnormal is its root" {
    const y: f64 = @bitCast(@as(u64, 1));
    const r = @sqrt(y);
    const h = r * std.math.sqrt1_2;
    const cases = [_][2]Cnum{
        .{ Cnum.init(0, y), Cnum.init(h, h) },  .{ Cnum.init(0, -y), Cnum.init(h, -h) },
        .{ Cnum.init(-y, 0), Cnum.init(0, r) }, .{ Cnum.init(y, 0), Cnum.init(r, 0) },
    };
    for (cases) |c| {
        const got = complex(.sqrt, c[0]);
        const eps = std.math.floatEps(f64);
        try std.testing.expect(@abs(got.re - c[1].re) <= 4 * eps * @abs(c[1].re));
        try std.testing.expect(@abs(got.im - c[1].im) <= 4 * eps * @abs(c[1].im));
    }
}

fn ilogb(x: f64) i32 {
    assert(std.math.isFinite(x));
    assert(x != 0);
    const b: u64 = @bitCast(x);
    const e: i32 = @intCast((b >> 52) & 0x7ff);
    if (e != 0) return e - 1023;
    return -1023 - @as(i32, @intCast(@clz(b << 12)));
}

test "sqrt squares back across the f64 range" {
    const exps = [_]i32{ -1074, -1060, -1030, -1022, -1000, -500, -1, 0, 1, 500, 1000, 1023 };
    var parts: [25]f64 = undefined;
    var n: usize = 0;
    for (exps) |e| for ([_]f64{ 1.0, 1.75 }) |m| {
        const p = libm.scalbn(m, e);
        if (std.math.isFinite(p)) {
            parts[n] = p;
            n += 1;
        }
    };
    parts[n] = 0.0;
    n += 1;
    for (parts[0..n]) |a| for (parts[0..n]) |b| {
        for ([_][2]f64{ .{ a, b }, .{ -a, b }, .{ a, -b }, .{ -a, -b } }) |p| {
            const z = Cnum.init(p[0], p[1]);
            if (z.re == 0 and z.im == 0) continue;
            const root = complex(.sqrt, z);
            try std.testing.expect(std.math.isFinite(root.re) and std.math.isFinite(root.im));
            try std.testing.expect(root.re >= 0.0);
            const k = ilogb(@max(@abs(root.re), @abs(root.im)));
            const s = Cnum.init(libm.scalbn(root.re, -k), libm.scalbn(root.im, -k));
            const zs = Cnum.init(libm.scalbn(z.re, -2 * k), libm.scalbn(z.im, -2 * k));
            try std.testing.expect(norm(s.mul(s).sub(zs)) <= 8 * std.math.floatEps(f64) * norm(zs));
        }
    };
}

test "real functions agree with std within two ulps" {
    for ([_]f64{ 0.1, 0.5, 1.0, 2.5, -0.9 }) |x| {
        const want = [3]f64{ @exp(x), @sin(x), std.math.atan(x) };
        const got = [3]f64{ real(.exp, x), real(.sin, x), real(.atan, x) };
        for (want, got) |w, g| {
            try std.testing.expect(@abs(g - w) <= 2 * std.math.floatEps(f64) * @max(@abs(w), 1.0));
        }
    }
}
