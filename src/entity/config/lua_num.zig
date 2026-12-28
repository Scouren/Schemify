//! Lua's number <-> text conversions, in Zig so they are the same bytes on every target:
//! `c/lobject_num.c` points `lua_number2str`, `lua_integer2str` and `lua_str2number` of `lobject.c`
//! (`tostring`, `..`, `tonumber`, the lexer) here instead of the C library's `snprintf` and
//! `strtod`. Floats print as C's `%.14g` of the exact value, except nan, inf and -inf, which print
//! as the omnilua does (`nan`, `inf`, `-inf`; the sign of a nan never shows). Text reads as
//! C-locale `strtod` reads it (decimal or hex, correctly rounded), longest valid prefix first; Lua
//! refuses `inf`/`nan` words before it calls this.
//!
//! Failure: none; a prefix with no digits converts nothing (`*end` = start).

const std = @import("std");
const assert = std.debug.assert;
const text = @import("../text/text.zig");
const lua_fmt = @import("lua_fmt.zig");

/// Significant digits of `%.14g` (`LUAI_NUMFFORMAT`).
const PRECISION = 14;
/// Longest text `formatG` writes (`-1.2345678901235e-308`), within `MAXNUMBER2STR` (44).
const G_MAX = 24;

/// `lua_number2str`: `x` as `%.14g` into `buf` (`sz` bytes, NUL-terminated); its length.
export fn schemify_lua_number2str(buf: [*]u8, sz: usize, x: f64) c_int {
    assert(sz > G_MAX);
    var tmp: [G_MAX]u8 = undefined;
    const s = formatG(&tmp, x);
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return @intCast(s.len);
}

/// `lua_integer2str`: `i` in decimal into `buf` (`sz` bytes, NUL-terminated); its length.
export fn schemify_lua_integer2str(buf: [*]u8, sz: usize, i: i64) c_int {
    assert(sz > 20);
    const n = std.fmt.printInt(buf[0 .. sz - 1], i, 10, .lower, .{});
    buf[n] = 0;
    assert(n <= 20);
    return @intCast(n);
}

/// `lua_str2number` (`strtod`): the number the longest valid prefix of `s` spells, and in
/// `*end` where it stopped (`s` itself when nothing converts).
export fn schemify_lua_str2number(s: [*:0]const u8, end: ?*[*c]u8) f64 {
    const all = std.mem.span(s);
    const r = parse(all);
    assert(r.len <= all.len);
    if (end) |e| e.* = @constCast(s + r.len);
    return r.value;
}

/// `%.14g` of `x`.
fn formatG(buf: *[G_MAX]u8, x: f64) []const u8 {
    if (std.math.isNan(x)) return "nan";
    if (std.math.isInf(x)) return if (x > 0) "inf" else "-inf";
    var o: usize = 0;
    if (std.math.signbit(x)) {
        buf[0] = '-';
        o = 1;
    }
    if (x == 0) {
        buf[o] = '0';
        return buf[0 .. o + 1];
    }
    // `d.ddddddddddddde<exp>`: the 14 digits, rounded half to even.
    var e: [text.float.expLen(PRECISION - 1)]u8 = undefined;
    const sci = text.float.formatExp(&e, @abs(x), PRECISION - 1);
    const at = std.mem.indexOfScalar(u8, sci, 'e').?;
    var digits: [PRECISION]u8 = undefined;
    digits[0] = sci[0];
    @memcpy(digits[1..], sci[2..at]);
    const exp = lua_fmt.expOf(sci[at + 1 ..]);
    const n = if (exp >= -4 and exp < PRECISION)
        fixed(buf[o..], &digits, exp)
    else
        scientific(buf[o..], &digits, exp);
    assert(o + n <= G_MAX);
    return buf[0 .. o + n];
}

/// `%g`'s fixed form: the digits with the point after digit `exp + 1`, trailing zeros cut.
fn fixed(out: []u8, digits: *const [PRECISION]u8, exp: i32) usize {
    assert(exp >= -4);
    assert(exp < PRECISION);
    var n: usize = 0;
    if (exp < 0) {
        @memcpy(out[0..2], "0.");
        n = 2;
        for (0..@intCast(-exp - 1)) |_| {
            out[n] = '0';
            n += 1;
        }
        @memcpy(out[n..][0..PRECISION], digits);
        n += PRECISION;
    } else {
        const int: usize = @intCast(exp + 1);
        @memcpy(out[0..int], digits[0..int]);
        out[int] = '.';
        @memcpy(out[int + 1 ..][0 .. PRECISION - int], digits[int..]);
        n = PRECISION + 1;
    }
    return trimZeros(out[0..n]);
}

/// `%g`'s exponent form: `d.ddd` (trailing zeros cut), `e`, a sign and two or more digits.
fn scientific(out: []u8, digits: *const [PRECISION]u8, exp: i32) usize {
    assert(exp < -4 or exp >= PRECISION);
    out[0] = digits[0];
    out[1] = '.';
    @memcpy(out[2..][0 .. PRECISION - 1], digits[1..]);
    var n = trimZeros(out[0 .. PRECISION + 1]);
    out[n] = 'e';
    out[n + 1] = if (exp < 0) '-' else '+';
    n += 2;
    const mag = @abs(exp);
    if (mag < 10) {
        out[n] = '0';
        n += 1;
    }
    n += std.fmt.printInt(out[n..], mag, 10, .lower, .{});
    assert(n <= G_MAX);
    return n;
}

/// Length of `s` (which has a point) without its trailing zeros and then a bare point.
fn trimZeros(s: []const u8) usize {
    assert(std.mem.indexOfScalar(u8, s, '.') != null);
    var n = s.len;
    while (s[n - 1] == '0') n -= 1;
    if (s[n - 1] == '.') n -= 1;
    assert(n >= 1);
    return n;
}

/// What `strtod` reads from the front of `s`.
const Parsed = struct { value: f64, len: usize };

/// The longest prefix of `s` that `strtod` accepts: spaces, a sign, then decimal digits with
/// an optional point and `e` exponent, or `0x` hex digits with an optional point and `p`
/// exponent. An exponent marker without digits is not part of it.
fn parse(s: []const u8) Parsed {
    var i: usize = 0;
    while (i < s.len and isSpace(s[i])) i += 1;
    const start = i;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    const hex = i + 1 < s.len and s[i] == '0' and (s[i + 1] | 0x20) == 'x';
    const body = if (hex) i + 2 else i;
    var j = body;
    var nd: usize = 0;
    while (j < s.len and isDigit(s[j], hex)) : (j += 1) nd += 1;
    if (j < s.len and s[j] == '.') {
        j += 1;
        while (j < s.len and isDigit(s[j], hex)) : (j += 1) nd += 1;
    }
    if (nd == 0) {
        // `0x` with no hex digit reads as the `0` alone.
        if (hex) return .{ .value = if (s[start] == '-') -0.0 else 0.0, .len = i + 1 };
        return .{ .value = 0, .len = 0 };
    }
    if (j < s.len and (s[j] | 0x20) == (if (hex) @as(u8, 'p') else 'e')) {
        var k = j + 1;
        if (k < s.len and (s[k] == '+' or s[k] == '-')) k += 1;
        const digits_at = k;
        while (k < s.len and std.ascii.isDigit(s[k])) k += 1;
        if (k > digits_at) j = k;
    }
    const value = std.fmt.parseFloat(f64, s[start..j]) catch return .{ .value = 0, .len = 0 };
    assert(j > start);
    return .{ .value = value, .len = j };
}

fn isDigit(ch: u8, hex: bool) bool {
    return if (hex) std.ascii.isHex(ch) else std.ascii.isDigit(ch);
}

/// C's `isspace` in the C locale.
fn isSpace(ch: u8) bool {
    return ch == ' ' or (ch >= '\t' and ch <= '\r');
}

// The C library: the oracle of the two tests below.
extern fn snprintf(buf: [*]u8, n: usize, fmt: [*:0]const u8, ...) c_int;
extern fn strtod(s: [*:0]const u8, end: *[*c]u8) f64;

test "formatG is C's %.14g for finite values, the recorded text for nan and inf" {
    var buf: [G_MAX]u8 = undefined;
    const t = std.testing;
    try t.expectEqualStrings("nan", formatG(&buf, std.math.nan(f64)));
    try t.expectEqualStrings("nan", formatG(&buf, -std.math.nan(f64)));
    try t.expectEqualStrings("inf", formatG(&buf, std.math.inf(f64)));
    try t.expectEqualStrings("-inf", formatG(&buf, -std.math.inf(f64)));
    // Oracle: the C library's snprintf, over edge values and random bit patterns.
    const small = [_]f64{ 0, -0.0, 0.1, 1.0 / 3.0, 1e-4, 9.99999999999995e-5, 1e14, 0.5 };
    const big = [_]f64{ 1e21, 2e-308, 5e-324, 1e308, 2.5e-5, 99999999999999.5 };
    const edges = small ++ big ++ [_]f64{ 123456789012345.0, std.math.floatMax(f64) };
    var prng: std.Random.DefaultPrng = .init(0x5c4e_1f17);
    var cbuf: [64]u8 = undefined;
    for (0..20_000 + edges.len) |n| {
        const x = if (n < edges.len) edges[n] else @as(f64, @bitCast(prng.random().int(u64)));
        if (!std.math.isFinite(x)) continue;
        const len = snprintf(&cbuf, cbuf.len, "%.14g", x);
        try t.expectEqualStrings(cbuf[0..@intCast(len)], formatG(&buf, x));
    }
}

test "parse reads what strtod reads" {
    const t = std.testing;
    const decimal = [_][]const u8{ "10", "  10  ", "-1.5e3", ".5", "5.", "1e", "1e+", "+7" };
    const odd = [_][]const u8{ "1e400", "-1e-400", "1.5x", "\t\n 2", "e5", ".", "-", "1_0" };
    const hex = [_][]const u8{ "0x10", "0x1p4", "0x.8p1", "0x", "-0x", "0xg", "0x1P-2" };
    const cases = decimal ++ odd ++ hex ++ [_][]const u8{ "12e-3q", "0.0000000000000000000000001" };
    for (cases) |s| {
        var z: [64]u8 = undefined;
        @memcpy(z[0..s.len], s);
        z[s.len] = 0;
        var cend: [*c]u8 = undefined;
        const want = strtod(@ptrCast(&z), &cend);
        const got = parse(s);
        try t.expectEqual(@intFromPtr(cend) - @intFromPtr(&z), got.len);
        try t.expectEqual(@as(u64, @bitCast(want)), @as(u64, @bitCast(got.value)));
    }
}
