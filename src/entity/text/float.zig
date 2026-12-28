//! Rust 1.95's f64 formatting, byte for byte: `{}` (Display, shortest round-trip digits, never an
//! exponent), `{:e}` (shortest with an exponent), `{:.N}` and `{:.Ne}` (exact: the binary value
//! rounded half to even, Dragon `format_exact` over a 1280-bit bignum, as Rust's `flt2dec`).
//! Shortest digits come from Zig's Ryu (`std.fmt.float.binaryToDecimal`), which gives Rust's digits
//! (golden over 10^6 values in src/entity/expr/test/golden_text.zig). Layer 0 only: every function
//! writes into a caller buffer; nothing allocates or fails. NaN prints `NaN`, infinities
//! `inf`/`-inf`, as Rust.

const std = @import("std");
const assert = std.debug.assert;

/// Longest `{}` text of an f64 (`-0.` + 323 zeros + 17 digits).
pub const display_max = 343;
/// Longest `{:e}` text of an f64 (`-1.2345678901234567e-308`).
pub const lower_exp_max = 24;

/// Bytes `formatExp` needs for `frac` digits after the point.
pub fn expLen(frac: usize) usize {
    return frac + 8;
}

/// Bytes `formatFixed` needs for `frac` digits after the point.
pub fn fixedLen(frac: usize) usize {
    return frac + 312;
}

/// Shortest round-trip digits of a finite nonzero |x|: value = 0.d₁d₂… × 10^exp.
const Shortest = struct {
    digits: [17]u8,
    len: u8,
    exp: i16,

    /// The digit characters.
    pub fn slice(s: *const Shortest) []const u8 {
        return s.digits[0..s.len];
    }
};

/// The shortest decimal digits that read back as |x| (closest to it among those).
pub fn shortest(x: f64) Shortest {
    assert(std.math.isFinite(x));
    assert(x != 0);
    const f = std.fmt.float;
    const d = f.binaryToDecimal(u64, @bitCast(@abs(x)), 52, 11, false, &f.Backend64_TablesFull);
    var m = d.mantissa;
    var e: i32 = d.exponent;
    // Ryu breaks an exact tie between two shortest candidates to even; Rust's Dragon rounds
    // it up ("rounding up when tie"). Ties need >= 15 digits and -24 <= e <= 22.
    if (m >= 100_000_000_000_000 and e >= -24 and e <= 22 and isTie(@abs(x), m, e)) m += 1;
    while (m % 10 == 0) {
        m /= 10;
        e += 1;
    }
    var out: Shortest = .{ .digits = undefined, .len = 0, .exp = 0 };
    var tmp: [20]u8 = undefined;
    var n: usize = 0;
    while (m != 0) : (n += 1) {
        tmp[n] = @intCast('0' + m % 10);
        m /= 10;
    }
    assert(n >= 1);
    assert(n <= 17);
    for (0..n) |i| out.digits[i] = tmp[n - 1 - i];
    out.len = @intCast(n);
    out.exp = @intCast(e + @as(i32, @intCast(n)));
    return out;
}

/// True when |x| is exactly (m + 1/2) · 10^e: 2·mant·2^q == (2m + 1) · 10^e.
fn isTie(x: f64, m: u64, e: i32) bool {
    assert(x > 0);
    assert(m < 1 << 62);
    const bits: u64 = @bitCast(x);
    const biased: i32 = @intCast(bits >> 52);
    const mant = (bits & 0xf_ffff_ffff_ffff) | (if (biased == 0) @as(
        u64,
        0,
    ) else 0x10_0000_0000_0000);
    const q1: i32 = (if (biased == 0) -1074 else biased - 1075) + 1;
    var l = Big.fromU64(mant);
    var r = Big.fromU64(2 * m + 1);
    if (q1 >= 0) l.mulPow2(@intCast(q1)) else r.mulPow2(@intCast(-q1));
    if (e >= 0) r.mulPow10(@intCast(e)) else l.mulPow10(@intCast(-e));
    return l.cmp(&r) == .eq;
}

/// A fixed 1280-bit unsigned integer, Rust's `Big32x40`: 40 base-2^32 limbs, little end first.
const Big = struct {
    size: usize,
    base: [40]u32,

    fn fromU64(v: u64) Big {
        var b: Big = .{ .size = 0, .base = @splat(0) };
        b.base[0] = @truncate(v);
        b.base[1] = @truncate(v >> 32);
        b.size = if (b.base[1] != 0) 2 else 1;
        return b;
    }

    fn isZero(b: *const Big) bool {
        for (b.base[0..b.size]) |d| if (d != 0) return false;
        return true;
    }

    fn mulSmall(b: *Big, k: u32) void {
        var carry: u64 = 0;
        for (b.base[0..b.size]) |*d| {
            const v = @as(u64, d.*) * k + carry;
            d.* = @truncate(v);
            carry = v >> 32;
        }
        if (carry != 0) {
            assert(b.size < 40);
            b.base[b.size] = @intCast(carry);
            b.size += 1;
        }
    }

    fn mulPow2(b: *Big, n: usize) void {
        const limbs = n / 32;
        const bits: u5 = @intCast(n % 32);
        assert(b.size + limbs + 1 <= 40);
        var i = b.size;
        while (i > 0) {
            i -= 1;
            b.base[i + limbs] = b.base[i];
        }
        @memset(b.base[0..limbs], 0);
        b.size += limbs;
        if (bits == 0) return;
        var carry: u32 = 0;
        for (b.base[limbs..b.size]) |*d| {
            const v = d.*;
            d.* = (v << bits) | carry;
            carry = v >> @intCast(32 - @as(u6, bits));
        }
        if (carry != 0) {
            b.base[b.size] = carry;
            b.size += 1;
        }
    }

    fn mulPow10(b: *Big, n_in: usize) void {
        var n = n_in;
        assert(n < 512);
        while (n >= 9) : (n -= 9) b.mulSmall(1_000_000_000);
        b.mulSmall(pow10[n]);
    }

    fn divRemSmall(b: *Big, k: u32) u32 {
        assert(k != 0);
        var rem: u64 = 0;
        var i = b.size;
        while (i > 0) {
            i -= 1;
            const v = (rem << 32) | b.base[i];
            b.base[i] = @intCast(v / k);
            rem = v % k;
        }
        return @intCast(rem);
    }

    fn add(b: *Big, o: *const Big) void {
        const n = @max(b.size, o.size);
        var carry: u64 = 0;
        for (0..n) |i| {
            const v = @as(u64, b.base[i]) + o.base[i] + carry;
            b.base[i] = @truncate(v);
            carry = v >> 32;
        }
        b.size = n;
        if (carry != 0) {
            assert(n < 40);
            b.base[n] = 1;
            b.size = n + 1;
        }
    }

    fn sub(b: *Big, o: *const Big) void {
        assert(b.cmp(o) != .lt);
        var borrow: u64 = 0;
        for (0..b.size) |i| {
            const v = @as(u64, b.base[i]) -% o.base[i] -% borrow;
            b.base[i] = @truncate(v);
            borrow = (v >> 32) & 1;
        }
        assert(borrow == 0);
        var n = b.size;
        while (n > 1 and b.base[n - 1] == 0) n -= 1;
        b.size = n;
    }

    fn cmp(b: *const Big, o: *const Big) std.math.Order {
        var i = @max(b.size, o.size);
        while (i > 0) {
            i -= 1;
            if (b.base[i] != o.base[i]) return std.math.order(b.base[i], o.base[i]);
        }
        return .eq;
    }
};

const pow10 = [10]u32{ 1, 10, 100, 1000, 10000, 100000, 1000000, 10000000, 100000000, 1000000000 };

/// Rust's `flt2dec::decode` of a finite nonzero |x| (only `mant · 2^exp` and `exp` matter).
const Decoded = struct { mant: u64, exp: i16 };

fn decode(x: f64) Decoded {
    const bits: u64 = @bitCast(x);
    const biased: i16 = @intCast((bits >> 52) & 0x7ff);
    const frac = bits & 0xf_ffff_ffff_ffff;
    assert(biased != 0x7ff);
    assert((bits << 1) != 0);
    if (biased == 0) return .{ .mant = frac << 1, .exp = -1075 };
    const mant = frac | 0x10_0000_0000_0000;
    const exp = biased - 1075;
    if (frac == 0) return .{ .mant = mant << 2, .exp = exp - 2 };
    return .{ .mant = mant << 1, .exp = exp - 1 };
}

fn estimateScalingFactor(mant: u64, exp: i16) i16 {
    assert(mant > 0);
    const nbits: i64 = 64 - @as(i64, @clz(mant - 1));
    return @intCast(((nbits + exp) * 1292913986) >> 32);
}

fn estimateMaxBufLen(exp: i16) usize {
    const e: i32 = exp;
    const v: i32 = if (exp < 0) -12 * e else 5 * e;
    return 21 + (@as(usize, @intCast(v)) >> 4);
}

/// `round_up`: adds one ulp to the digits; returns the carried-out digit, if any.
fn roundUp(d: []u8) ?u8 {
    var i = d.len;
    while (i > 0) {
        i -= 1;
        if (d[i] != '9') {
            d[i] += 1;
            @memset(d[i + 1 ..], '0');
            return null;
        }
    }
    if (d.len == 0) return '1';
    d[0] = '1';
    @memset(d[1..], '0');
    return '0';
}

/// Dragon `format_exact`: up to `buf.len` exact digits of |x| stopping at decimal position
/// `limit`, rounded half to even on the exact binary value. Returns (digit count, exponent).
fn formatExact(x: f64, buf: []u8, limit: i16) struct { usize, i16 } {
    const d = decode(x);
    var k = estimateScalingFactor(d.mant, d.exp);
    var mant = Big.fromU64(d.mant);
    var scale = Big.fromU64(1);
    if (d.exp < 0) scale.mulPow2(@intCast(-@as(i32, d.exp))) else mant.mulPow2(@intCast(d.exp));
    if (k >= 0) scale.mulPow10(@intCast(k)) else mant.mulPow10(@intCast(-@as(i32, k)));
    var probe = scale;
    var n = buf.len;
    while (n > 9) : (n -= 9) _ = probe.divRemSmall(pow10[9]);
    _ = probe.divRemSmall(pow10[n] << 1);
    probe.add(&mant);
    if (probe.cmp(&scale) != .lt) k += 1 else mant.mulSmall(10);
    const kl: i32 = @as(i32, k) - limit;
    var len: usize = if (k < limit) 0 else if (kl < buf.len) @intCast(kl) else buf.len;
    if (len > 0) {
        if (digits(&mant, &scale, buf[0..len])) return .{ len, k };
    }
    scale.mulSmall(5);
    const order = mant.cmp(&scale);
    if (order == .gt or (order == .eq and len > 0 and buf[len - 1] & 1 == 1)) {
        if (roundUp(buf[0..len])) |c| {
            k += 1;
            if (k > limit and len < buf.len) {
                buf[len] = c;
                len += 1;
            }
        }
    }
    assert(len <= buf.len);
    return .{ len, k };
}

/// Generates `out.len` digits; true when the value ran out exactly (rest filled with zeros).
fn digits(mant: *Big, scale: *const Big, out: []u8) bool {
    var s2 = scale.*;
    s2.mulPow2(1);
    var s4 = scale.*;
    s4.mulPow2(2);
    var s8 = scale.*;
    s8.mulPow2(3);
    for (out, 0..) |*c, i| {
        if (mant.isZero()) {
            @memset(out[i..], '0');
            return true;
        }
        var dg: u8 = 0;
        if (mant.cmp(&s8) != .lt) {
            mant.sub(&s8);
            dg += 8;
        }
        if (mant.cmp(&s4) != .lt) {
            mant.sub(&s4);
            dg += 4;
        }
        if (mant.cmp(&s2) != .lt) {
            mant.sub(&s2);
            dg += 2;
        }
        if (mant.cmp(scale) != .lt) {
            mant.sub(scale);
            dg += 1;
        }
        assert(dg < 10);
        c.* = '0' + dg;
        mant.mulSmall(10);
    }
    return false;
}

/// An append cursor over a caller buffer.
const Out = struct {
    buf: []u8,
    n: usize = 0,

    fn str(o: *Out, s: []const u8) void {
        @memcpy(o.buf[o.n..][0..s.len], s);
        o.n += s.len;
    }

    fn zeros(o: *Out, count: usize) void {
        @memset(o.buf[o.n..][0..count], '0');
        o.n += count;
    }

    fn int(o: *Out, v: u32) void {
        var tmp: [10]u8 = undefined;
        var i: usize = tmp.len;
        var x = v;
        while (true) { // bounded: x shrinks tenfold per pass (≤ 10 digits)
            i -= 1;
            tmp[i] = @intCast('0' + x % 10);
            x /= 10;
            if (x == 0) break; // bounded: x shrinks tenfold per step
        }
        o.str(tmp[i..]);
    }

    fn done(o: *const Out) []const u8 {
        return o.buf[0..o.n];
    }
};

/// Writes NaN/inf/sign; true when the text is complete (non-finite).
fn signOrSpecial(o: *Out, x: f64) bool {
    if (std.math.isNan(x)) {
        o.str("NaN");
        return true;
    }
    if (std.math.signbit(x)) o.str("-");
    if (std.math.isInf(x)) {
        o.str("inf");
        return true;
    }
    return false;
}

/// `digits_to_dec_str`: 0.<d> × 10^exp in plain decimal with at least `frac` decimals.
fn decStr(o: *Out, d: []const u8, exp: i16, frac: usize) void {
    assert(d.len > 0);
    assert(d[0] > '0');
    if (exp <= 0) {
        const minus: usize = @intCast(-@as(i32, exp));
        o.str("0.");
        o.zeros(minus);
        o.str(d);
        if (frac > d.len and frac - d.len > minus) o.zeros(frac - d.len - minus);
        return;
    }
    const e: usize = @intCast(exp);
    if (e < d.len) {
        o.str(d[0..e]);
        o.str(".");
        o.str(d[e..]);
        if (frac > d.len - e) o.zeros(frac - (d.len - e));
        return;
    }
    o.str(d);
    o.zeros(e - d.len);
    if (frac > 0) {
        o.str(".");
        o.zeros(frac);
    }
}

/// `digits_to_exp_str`: 0.<d> × 10^exp as `d.ddd` with at least `min_digits` digits, `e`, exp-1.
fn expStr(o: *Out, d: []const u8, exp: i16, min_digits: usize) void {
    assert(d.len > 0);
    assert(d[0] > '0');
    o.str(d[0..1]);
    if (d.len > 1 or min_digits > 1) {
        o.str(".");
        o.str(d[1..]);
        if (min_digits > d.len) o.zeros(min_digits - d.len);
    }
    const e: i32 = @as(i32, exp) - 1;
    if (e < 0) {
        o.str("e-");
        o.int(@intCast(-e));
    } else {
        o.str("e");
        o.int(@intCast(e));
    }
}

/// Rust `{}` of `x` (shortest digits, plain decimal: `0.1`, `1e300` as 301 digits, `-0`).
pub fn formatDisplay(buf: *[display_max]u8, x: f64) []const u8 {
    var o: Out = .{ .buf = buf };
    if (signOrSpecial(&o, x)) return o.done();
    if (x == 0) {
        o.str("0");
        return o.done();
    }
    const s = shortest(x);
    decStr(&o, s.slice(), s.exp, 0);
    assert(o.n <= display_max);
    return o.done();
}

/// Rust `{:e}` of `x` (shortest digits with an exponent: `1e-12`, `2.5e15`, `0e0`).
pub fn formatLowerExp(buf: *[lower_exp_max]u8, x: f64) []const u8 {
    var o: Out = .{ .buf = buf };
    if (signOrSpecial(&o, x)) return o.done();
    if (x == 0) {
        o.str("0e0");
        return o.done();
    }
    const s = shortest(x);
    expStr(&o, s.slice(), s.exp, 0);
    assert(o.n <= lower_exp_max);
    return o.done();
}

/// Rust `{:.frac$e}` of `x`: `frac + 1` significant digits of the exact value, half to even.
pub fn formatExp(buf: []u8, x: f64, frac: usize) []const u8 {
    assert(buf.len >= expLen(frac));
    var o: Out = .{ .buf = buf };
    if (signOrSpecial(&o, x)) return o.done();
    const ndigits = frac + 1;
    if (x == 0) {
        if (ndigits > 1) {
            o.str("0.");
            o.zeros(ndigits - 1);
            o.str("e0");
        } else {
            o.str("0e0");
        }
        return o.done();
    }
    var scratch: [1024]u8 = undefined;
    const maxlen = estimateMaxBufLen(decode(x).exp);
    const trunc = @min(ndigits, maxlen);
    const r = formatExact(x, scratch[0..trunc], std.math.minInt(i16));
    expStr(&o, scratch[0..r[0]], r[1], ndigits);
    assert(o.n <= buf.len);
    return o.done();
}

/// Rust `{:.frac$}` of `x`: exactly `frac` decimals of the exact value, half to even.
pub fn formatFixed(buf: []u8, x: f64, frac: usize) []const u8 {
    assert(buf.len >= fixedLen(frac));
    var o: Out = .{ .buf = buf };
    if (signOrSpecial(&o, x)) return o.done();
    var scratch: [1024]u8 = undefined;
    var r: struct { usize, i16 } = .{ 0, 0 };
    const limit: i16 = if (frac < 0x8000) -@as(i16, @intCast(frac)) else std.math.minInt(i16);
    if (x != 0) r = formatExact(x, scratch[0..estimateMaxBufLen(decode(x).exp)], limit);
    if (x == 0 or r[1] <= limit) {
        o.str("0");
        if (frac > 0) {
            o.str(".");
            o.zeros(frac);
        }
        return o.done();
    }
    decStr(&o, scratch[0..r[0]], r[1], frac);
    assert(o.n <= buf.len);
    return o.done();
}

test "examples" {
    var d: [display_max]u8 = undefined;
    var e: [lower_exp_max]u8 = undefined;
    var b: [400]u8 = undefined;
    try std.testing.expectEqualStrings(
        "0.30000000000000004",
        formatDisplay(&d, @as(f64, 0.1) + @as(f64, 0.2)),
    );
    try std.testing.expectEqualStrings("-0", formatDisplay(&d, -0.0));
    try std.testing.expectEqualStrings("1e-12", formatLowerExp(&e, 1e-12));
    try std.testing.expectEqualStrings("5e-324", formatLowerExp(&e, 5e-324));
    try std.testing.expectEqualStrings("9.99e0", formatExp(&b, 9.995, 2));
    try std.testing.expectEqualStrings("1.00e1", formatExp(&b, 9.996, 2));
    try std.testing.expectEqualStrings("2e0", formatExp(&b, 2.5, 0));
    try std.testing.expectEqualStrings("0.125", formatFixed(&b, 0.125, 3));
    try std.testing.expectEqualStrings("0.12", formatFixed(&b, 0.125, 2));
    try std.testing.expectEqualStrings("0", formatFixed(&b, 0.4, 0));
}
