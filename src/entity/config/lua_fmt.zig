//! `string.format`'s float conversions (`%a %A %e %E %f %g %G`) in Zig, so they are the same bytes
//! on every target: `c/lstrlib_step.c` sends every `l_sprintf` of `lstrlib.c` whose conversion is a
//! float here. Finite values print as glibc's `printf` prints them (flags `-+ #0`, width and
//! precision up to 99, exact decimal rounding half to even); nan and inf print as the omnilua
//! `string.format` does (`nan`, `inf`, `-inf`, upper case for `%E %G %A`, no sign on a nan for
//! `%e %f %g`, then its padding).
//!
//! Failure: none; the result is cut to the caller's buffer as `snprintf` cuts it.

const std = @import("std");
const assert = std.debug.assert;
const text = @import("../text/text.zig");

/// Longest result for Lua's formats: `%99.99f` of the largest double (309 + 1 + 99 digits).
const OUT_MAX = 512;

/// One `%...` conversion as `lstrlib.c` builds it (`checkformat` has validated it).
// tidy: allow-fn(bool-heavy-struct) printf's five flags, one parsed spec per call, never a row
const Spec = struct {
    left: bool = false,
    plus: bool = false,
    space: bool = false,
    alt: bool = false,
    zero: bool = false,
    width: u8 = 0,
    prec: ?u8 = null,
    conv: u8 = 0,
};

/// `snprintf(buf, sz, form, x)` for a float conversion `form`: the length of the full result.
export fn schemify_lua_format_float(buf: [*]u8, sz: usize, form: [*:0]const u8, x: f64) c_int {
    assert(sz != 0);
    var out: [OUT_MAX]u8 = undefined;
    const s = format(&out, parseSpec(std.mem.span(form)), x);
    const n = @min(s.len, sz - 1);
    @memcpy(buf[0..n], s[0..n]);
    buf[n] = 0;
    return @intCast(s.len);
}

fn parseSpec(form: []const u8) Spec {
    assert(form.len >= 2);
    assert(form[0] == '%');
    var s: Spec = .{ .conv = form[form.len - 1] };
    var i: usize = 1;
    while (std.mem.indexOfScalar(u8, "-+ #0", form[i]) != null) : (i += 1) {
        switch (form[i]) {
            '-' => s.left = true,
            '+' => s.plus = true,
            ' ' => s.space = true,
            '#' => s.alt = true,
            else => s.zero = true,
        }
    }
    while (std.ascii.isDigit(form[i])) : (i += 1) s.width = s.width * 10 + (form[i] - '0');
    if (form[i] == '.') {
        i += 1;
        var p: u8 = 0;
        while (std.ascii.isDigit(form[i])) : (i += 1) p = p * 10 + (form[i] - '0');
        s.prec = p;
    }
    assert(i == form.len - 1);
    return s;
}

/// The whole conversion of `x` under `s`, in `out`.
fn format(out: *[OUT_MAX]u8, s: Spec, x: f64) []const u8 {
    assert(std.mem.indexOfScalar(u8, "aAeEfFgG", s.conv) != null);
    if (!std.math.isFinite(x)) return special(out, s, x);
    var body: [OUT_MAX]u8 = undefined;
    const upper = std.ascii.isUpper(s.conv);
    const b = switch (std.ascii.toLower(s.conv)) {
        'a' => hexFloat(&body, s, @abs(x)),
        'e' => expForm(&body, s, @abs(x), s.prec orelse 6),
        'f' => fixedForm(&body, s, @abs(x), s.prec orelse 6),
        else => general(&body, s, @abs(x)),
    };
    if (upper) for (b) |*ch| {
        ch.* = std.ascii.toUpper(ch.*);
    };
    const sign: []const u8 = if (std.math.signbit(x)) "-" else if (s.plus) "+" else if (s.space)
        " "
    else
        "";
    const hex = std.ascii.toLower(s.conv) == 'a';
    const prefix: []const u8 = if (!hex) "" else if (upper) "0X" else "0x";
    return pad(out, s, sign, prefix, b, s.zero);
}

/// nan and inf as the omnilua prints them (`format_float`, `format_hex_float`, `pad_int`).
fn special(out: *[OUT_MAX]u8, s: Spec, x: f64) []const u8 {
    assert(!std.math.isFinite(x));
    const upper = std.ascii.isUpper(s.conv);
    const word: []const u8 = if (std.math.isNan(x))
        (if (upper) "NAN" else "nan")
    else if (upper) "INF" else "inf";
    const neg = std.math.isInf(x) and x < 0;
    // `%a` signs any non-negative body; the others only when `n >= 0`, false for a nan.
    const signs = std.ascii.toLower(s.conv) == 'a' or !std.math.isNan(x);
    const sign: []const u8 = if (neg) "-" else if (signs and s.plus) "+" else if (signs and s.space)
        " "
    else
        "";
    var body: [3]u8 = undefined;
    @memcpy(&body, word);
    return pad(out, s, sign, "", &body, s.zero);
}

/// `sign prefix body`, padded to the width: spaces after (`-`), zeros after the prefix
/// (`0`), else spaces before.
fn pad(
    out: *[OUT_MAX]u8,
    s: Spec,
    sign: []const u8,
    prefix: []const u8,
    body: []const u8,
    zeros: bool,
) []const u8 {
    const core = sign.len + prefix.len + body.len;
    assert(core <= OUT_MAX - 99);
    const fill = if (s.width > core) s.width - core else 0;
    var n: usize = 0;
    const front = !s.left and !zeros;
    if (front) n = put(out, n, ' ', fill);
    for ([_][]const u8{ sign, prefix }) |p| {
        @memcpy(out[n..][0..p.len], p);
        n += p.len;
    }
    if (!s.left and zeros) n = put(out, n, '0', fill);
    @memcpy(out[n..][0..body.len], body);
    n += body.len;
    if (s.left) n = put(out, n, ' ', fill);
    assert(n == @max(core, s.width));
    return out[0..n];
}

fn put(out: *[OUT_MAX]u8, at: usize, ch: u8, count: usize) usize {
    assert(at + count <= OUT_MAX);
    @memset(out[at..][0..count], ch);
    return at + count;
}

/// `%e` of `x` ≥ 0 with `p` decimals: `d.ddde±XX`.
fn expForm(body: *[OUT_MAX]u8, s: Spec, x: f64, p: u8) []u8 {
    assert(x >= 0);
    var e: [text.float.expLen(99)]u8 = undefined;
    const sci = text.float.formatExp(&e, x, p);
    const at = std.mem.indexOfScalar(u8, sci, 'e').?;
    return withExp(body, sci[0..at], s.alt, expOf(sci[at + 1 ..]));
}

/// `mantissa` (a point added for `#` when it has none), then `e±XX`.
fn withExp(body: *[OUT_MAX]u8, mantissa: []const u8, alt: bool, exp: i32) []u8 {
    var n = mantissa.len;
    @memcpy(body[0..n], mantissa);
    if (alt and std.mem.indexOfScalar(u8, mantissa, '.') == null) {
        body[n] = '.';
        n += 1;
    }
    body[n] = 'e';
    body[n + 1] = if (exp < 0) '-' else '+';
    n += 2;
    const mag = @abs(exp);
    if (mag < 10) n = put(body, n, '0', 1);
    n += std.fmt.printInt(body[n..], mag, 10, .lower, .{});
    assert(n <= OUT_MAX);
    return body[0..n];
}

/// `%f` of `x` ≥ 0 with `p` decimals (a point kept for `#` and `p` = 0).
fn fixedForm(body: *[OUT_MAX]u8, s: Spec, x: f64, p: u8) []u8 {
    assert(x >= 0);
    // `%.99g` of x in [1e-4, 1e-3) asks for 99 - 1 + 4 = 102 decimals (`general`).
    var f: [text.float.fixedLen(102)]u8 = undefined;
    assert(p <= 102);
    const t = text.float.formatFixed(&f, x, p);
    @memcpy(body[0..t.len], t);
    var n = t.len;
    if (s.alt and p == 0) {
        body[n] = '.';
        n += 1;
    }
    return body[0..n];
}

/// `%g` of `x` ≥ 0: `P` significant digits, fixed when the exponent is in [-4, P), trailing
/// zeros cut unless `#`.
fn general(body: *[OUT_MAX]u8, s: Spec, x: f64) []u8 {
    assert(x >= 0);
    const p: u8 = if (s.prec) |q| @max(q, 1) else 6;
    var e: [text.float.expLen(99)]u8 = undefined;
    const sci = text.float.formatExp(&e, x, p - 1);
    const at = std.mem.indexOfScalar(u8, sci, 'e').?;
    const exp = expOf(sci[at + 1 ..]);
    if (exp >= -4 and exp < p) {
        const decimals: u8 = @intCast(p - 1 - exp);
        const b = fixedForm(body, .{ .alt = s.alt }, x, decimals);
        return if (s.alt) b else b[0..trimZeros(b)];
    }
    var m: [104]u8 = undefined;
    @memcpy(m[0..at], sci[0..at]);
    const mantissa = if (s.alt) m[0..at] else m[0..trimZeros(m[0..at])];
    return withExp(body, mantissa, s.alt, exp);
}

/// `s` without trailing fraction zeros, then without a bare point (unchanged with no point).
fn trimZeros(s: []const u8) usize {
    if (std.mem.indexOfScalar(u8, s, '.') == null) return s.len;
    var n = s.len;
    while (s[n - 1] == '0') n -= 1;
    if (s[n - 1] == '.') n -= 1;
    assert(n >= 1);
    return n;
}

/// The exponent of Rust's `{:e}` text (`-7`, `21`); `lua_num` reads it too.
pub fn expOf(s: []const u8) i32 {
    assert(s.len != 0);
    const neg = s[0] == '-';
    var e: i32 = 0;
    for (s[@intFromBool(neg)..]) |ch| {
        assert(std.ascii.isDigit(ch));
        e = e * 10 + (ch - '0');
    }
    assert(e <= 400);
    return if (neg) -e else e;
}

/// `%a` of `x` ≥ 0 without `0x`: glibc's form (`1.8p+1`; subnormals `0.xxxp-1022`), all 13
/// fraction digits trimmed of zeros, or `p` digits rounded half to even (a carry may make
/// the lead digit `2`).
fn hexFloat(body: *[OUT_MAX]u8, s: Spec, x: f64) []u8 {
    assert(x >= 0);
    const bits: u64 = @bitCast(x);
    const biased: i32 = @intCast(bits >> 52);
    var frac: u64 = bits & ((1 << 52) - 1);
    var lead: u8 = if (biased == 0) 0 else 1;
    const exp: i32 = if (x == 0) 0 else if (biased == 0) -1022 else biased - 1023;
    var digits: u8 = 13;
    if (s.prec) |p| {
        if (p < 13) {
            const shift: u6 = @intCast(52 - 4 * @as(u8, p));
            const rem = frac & ((@as(u64, 1) << shift) - 1);
            const half = @as(u64, 1) << (shift - 1);
            frac >>= shift;
            if (rem > half or (rem == half and frac & 1 == 1)) frac += 1;
            if (frac >> @intCast(4 * @as(u8, p)) != 0) {
                lead += 1;
                frac = 0;
            }
            digits = p;
        }
    } else {
        while (digits > 0 and frac & 0xf == 0) : (digits -= 1) frac >>= 4;
    }
    var n: usize = 0;
    body[0] = '0' + lead;
    n = 1;
    const want = s.prec orelse digits;
    if (want > 0 or s.alt) {
        body[n] = '.';
        n += 1;
    }
    var i: u8 = 0;
    while (i < want) : (i += 1) {
        const k = @as(i32, digits) - 1 - i;
        const nib: u8 = if (k >= 0) @intCast((frac >> @intCast(4 * k)) & 0xf) else 0;
        body[n] = "0123456789abcdef"[nib];
        n += 1;
    }
    body[n] = 'p';
    body[n + 1] = if (exp < 0) '-' else '+';
    n += 2;
    n += std.fmt.printInt(body[n..], @abs(exp), 10, .lower, .{});
    assert(n <= OUT_MAX);
    return body[0..n];
}

fn number(out: []u8, v: u8) usize {
    return std.fmt.printInt(out, v, 10, .lower, .{});
}

// The C library: the oracle of the test below.
extern fn snprintf(buf: [*]u8, n: usize, fmt: [*:0]const u8, ...) c_int;

test "finite floats format as the C library formats them, for every spec Lua allows" {
    var prng: std.Random.DefaultPrng = .init(0xf0a7_5eed);
    const r = prng.random();
    var form: [16]u8 = undefined;
    var want: [OUT_MAX]u8 = undefined;
    var got: [OUT_MAX]u8 = undefined;
    const edges = [_]f64{ 0, -0.0, 1, 0.5, 1.9, 9.5, 0.05, 5e-324, 1e308, 123.456, 1e-5, 1e15 };
    for (0..60_000) |k| {
        const x = if (k < edges.len * 4) edges[k / 4] else @as(f64, @bitCast(r.int(u64)));
        if (!std.math.isFinite(x)) continue;
        var n: usize = 0;
        form[n] = '%';
        n += 1;
        for ("-+ #0") |flag| if (r.boolean() and r.boolean()) {
            form[n] = flag;
            n += 1;
        };
        if (r.boolean()) n += number(form[n..], r.intRangeAtMost(u8, 1, 99));
        if (r.boolean()) {
            form[n] = '.';
            n += 1;
            if (r.boolean()) n += number(form[n..], r.intRangeAtMost(u8, 0, 99));
        }
        form[n] = "aAeEfgG"[r.uintLessThan(usize, 7)];
        form[n + 1] = 0;
        const z: [*:0]const u8 = @ptrCast(&form);
        const len = snprintf(&want, want.len, z, x);
        const g = schemify_lua_format_float(&got, got.len, z, x);
        std.testing.expectEqualStrings(want[0..@intCast(len)], got[0..@intCast(g)]) catch |e| {
            std.debug.print("{s} of {e}\n", .{ form[0 .. n + 1], x });
            return e;
        };
    }
}

test "%.99g of a number just above 1e-4 formats as the C library formats it" {
    var want: [OUT_MAX]u8 = undefined;
    var got: [OUT_MAX]u8 = undefined;
    for ([_]f64{ 1e-4, 5e-4, 9.99e-4 }) |x| {
        const len = snprintf(&want, want.len, "%.99g", x);
        const g = schemify_lua_format_float(&got, got.len, "%.99g", x);
        try std.testing.expectEqualStrings(want[0..@intCast(len)], got[0..@intCast(g)]);
    }
}

test "nan and inf format as omnilua formats them" {
    const t = std.testing;
    const cases = [_]struct { []const u8, f64, []const u8 }{
        .{ "%f", std.math.nan(f64), "nan" },
        .{ "%+f", std.math.nan(f64), "nan" },
        .{ "%+a", std.math.nan(f64), "+nan" },
        .{ "%G", -std.math.nan(f64), "NAN" },
        .{ "%+e", std.math.inf(f64), "+inf" },
        .{ "%E", -std.math.inf(f64), "-INF" },
        .{ "%6g", std.math.inf(f64), "   inf" },
        .{ "%-6g", std.math.inf(f64), "inf   " },
        .{ "%06g", -std.math.inf(f64), "-00inf" },
        .{ "%A", std.math.inf(f64), "INF" },
    };
    var out: [OUT_MAX]u8 = undefined;
    for (cases) |c| try t.expectEqualStrings(c[2], format(&out, parseSpec(c[0]), c[1]));
}
