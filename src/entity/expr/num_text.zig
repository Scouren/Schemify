//! Number text: canonical `write_num`/`write_int`, `eng()` and `num()`, byte for byte (Rust
//! `core::fmt` floats, reproduced by text.float). Layer 0 writes into caller buffers and never
//! allocates; layer 1 appends to a caller list. Non-finite numbers have no text (asserted);
//! `parseNum` reports why text is not a number.

const std = @import("std");
const assert = std.debug.assert;
const text = @import("../text/text.zig");
const expr = @import("expr.zig");
const lex = @import("lex.zig");

const float = text.float;

/// Longest canonical number text.
pub const num_text_max = 32;
/// Longest `formatEng` text (digits + 7 plus a three-byte suffix).
pub const eng_text_max = 32;

/// `eng()`'s suffixes for the exponents -15, -12, …, 12.
pub const spice_suffixes = [10][]const u8{ "f", "p", "n", "u", "m", "", "k", "meg", "g", "t" };

/// Canonical text of finite `x`: an integer when integral with |x| < 1e15 (`-0` is `0`),
/// Display when 1e-4 ≤ |x| < 1e15, else LowerExp (`2.5e-15`, `1.2e15`).
pub fn formatNum(buf: *[num_text_max]u8, x: f64) []const u8 {
    assert(std.math.isFinite(x));
    const m = @abs(x);
    if (x - @trunc(x) == 0 and m < 1e15) return formatInt(buf, @intFromFloat(x));
    if (m >= 1e-4 and m < 1e15) {
        var d: [float.display_max]u8 = undefined;
        const s = float.formatDisplay(&d, x);
        assert(s.len <= num_text_max);
        @memcpy(buf[0..s.len], s);
        return buf[0..s.len];
    }
    return float.formatLowerExp(buf[0..float.lower_exp_max], x);
}

/// `formatNum` appended to `out`.
pub fn appendNum(out: *std.ArrayList(u8), gpa: std.mem.Allocator, x: f64) !void {
    var b: [num_text_max]u8 = undefined;
    const before = out.items.len;
    try out.appendSlice(gpa, formatNum(&b, x));
    assert(out.items.len > before);
}

/// Plain decimal of an int (`-9223372036854775808`).
pub fn formatInt(buf: *[num_text_max]u8, x: i64) []const u8 {
    // tidy: allow(swallowed-error) ≤ 20 bytes
    const s = std.fmt.bufPrint(buf, "{d}", .{x}) catch unreachable;
    assert(s.len <= 20); // i64: 19 digits and a sign
    assert(s.len > 0);
    return s;
}

/// `formatInt` appended to `out`.
pub fn appendInt(out: *std.ArrayList(u8), gpa: std.mem.Allocator, x: i64) !void {
    var b: [num_text_max]u8 = undefined;
    const before = out.items.len;
    try out.appendSlice(gpa, formatInt(&b, x));
    assert(out.items.len > before);
}

/// `parseNum`'s answer: the number, or why the text is not one.
pub const Parsed = union(enum) { ok: f64, err: []const u8 };

/// The `num()` grammar: one optional leading `-`/`+`, then a literal with nothing after it
/// (`-2.5meg`, `1e-12`, `10n`).
pub fn parseNum(s: []const u8) Parsed {
    const body = if (s.len > 0 and (s[0] == '-' or s[0] == '+')) s[1..] else s;
    if (body.len == 0) return .{ .err = "empty" };
    const lit = lex.number(body, 0);
    if (lit.tag == .err) return .{ .err = lit.reason };
    if (lit.end != body.len) return .{ .err = "trailing text" };
    const v: f64 = if (lit.tag == .int) @floatFromInt(lit.int) else lit.num;
    assert(std.math.isFinite(v));
    assert(v >= 0);
    return .{ .ok = if (s[0] == '-') -v else v };
}

/// `parseNum` with the X001 text (`not a number: "1k2" (trailing text)`, span 0..0).
pub fn parseNumDiag(s: []const u8, d: *expr.Diag) expr.Error!f64 {
    switch (parseNum(s)) {
        .ok => |v| return v,
        .err => |why| {
            const q = text.unicode.DebugStr{ .s = s };
            return d.fail(.X001, .{}, "not a number: {f} ({s})", .{ q, why });
        },
    }
}

/// `{x:.(digits-1)e}` split into mantissa and exponent text.
const Exp = struct { text: []const u8, e_at: usize };

fn exact(buf: []u8, x: f64, frac: usize) Exp {
    const s = float.formatExp(buf, x, frac);
    const e = std.mem.lastIndexOfScalar(u8, s, 'e') orelse unreachable; // LowerExp has one
    assert(e > 0);
    assert(e + 1 < s.len);
    return .{ .text = s, .e_at = e };
}

/// Finite x in scientific notation with `digits` significant digits, trailing mantissa
/// zeros trimmed; truncated rather than rounded past f64::MAX. At most digits + 7 bytes.
fn formatScientific(buf: *[eng_text_max]u8, x: f64, digits: usize) []const u8 {
    assert(digits >= 1);
    assert(digits <= 17);
    var tmp: [64]u8 = undefined;
    var t = exact(&tmp, x, digits - 1);
    var mant = t.text[0..t.e_at];
    // tidy: allow(swallowed-error) LowerExp parses
    if (std.math.isInf(std.fmt.parseFloat(f64, t.text) catch unreachable)) {
        t = exact(&tmp, x, 16);
        mant = t.text[0 .. digits + 1 + @intFromBool(x < 0)];
    }
    if (std.mem.indexOfScalar(u8, mant, '.') != null) {
        mant = std.mem.trimEnd(u8, mant, "0");
        mant = std.mem.trimEnd(u8, mant, ".");
    }
    const e = t.text[t.e_at..];
    var n = mant.len;
    std.mem.copyForwards(u8, buf[0..n], mant);
    @memcpy(buf[n..][0..e.len], e);
    n += e.len;
    assert(n <= digits + 7);
    return buf[0..n];
}

/// Engineering notation with `suffixes` for -15, -12, …, 12, `digits` significant digits:
/// `4.7k`, `-123.5u`; up to three extra mantissa digits past the table (`0.001f`,
/// `999999t`), then scientific (`1e-20`). Asserts finite x and digits in 1..=17.
pub fn formatEng(
    buf: *[eng_text_max]u8,
    x: f64,
    digits: u32,
    suffixes: *const [10][]const u8,
) []const u8 {
    assert(std.math.isFinite(x));
    assert(digits >= 1 and digits <= 17); // tidy: allow(compound-assertion) one range check
    if (x == 0) {
        buf[0] = '0';
        return buf[0..1];
    }
    var tmp: [64]u8 = undefined;
    const t = exact(&tmp, @abs(x), digits - 1);
    // tidy: allow(swallowed-error) an int
    const exp = std.fmt.parseInt(i32, t.text[t.e_at + 1 ..], 10) catch unreachable;
    if (exp < -18 or exp >= 18) return formatScientific(buf, x, digits);
    var sig: [17]u8 = undefined;
    var ns: usize = 0;
    for (t.text[0..t.e_at]) |c| {
        if (c == '.') continue;
        sig[ns] = c;
        ns += 1;
    }
    assert(ns == digits);
    const e3 = std.math.clamp(@divFloor(exp, 3) * 3, -15, 12);
    const int_len = 1 + exp - e3;
    var num: [eng_text_max]u8 = undefined;
    var n: usize = 0;
    if (int_len <= 0) {
        const z: usize = @intCast(-int_len);
        @memcpy(num[0..2], "0.");
        @memset(num[2..][0..z], '0');
        @memcpy(num[2 + z ..][0..ns], sig[0..ns]);
        n = 2 + z + ns;
    } else if (int_len >= ns) {
        const il: usize = @intCast(int_len);
        @memcpy(num[0..ns], sig[0..ns]);
        @memset(num[ns..il], '0');
        n = il;
    } else {
        const il: usize = @intCast(int_len);
        @memcpy(num[0..il], sig[0..il]);
        num[il] = '.';
        @memcpy(num[il + 1 ..][0 .. ns - il], sig[il..ns]);
        n = ns + 1;
    }
    var body: []const u8 = num[0..n];
    if (std.mem.indexOfScalar(u8, body, '.') != null) {
        body = std.mem.trimEnd(u8, std.mem.trimEnd(u8, body, "0"), ".");
    }
    const suffix = suffixes[@intCast(@divExact(e3 + 15, 3))];
    var w = std.Io.Writer.fixed(buf);
    // tidy: allow(swallowed-error) fits
    w.print("{s}{s}{s}", .{ if (x < 0) "-" else "", body, suffix }) catch unreachable;
    assert(w.end > 0);
    return w.buffered();
}

test "canonical examples" {
    const cases = [_]struct { f64, []const u8 }{
        .{ 2.0, "2" },
        .{
            -40.0,
            "-40",
        },
        .{ -0.0, "0" },
        .{ 0.0, "0" },
        .{ 0.15, "0.15" },
        .{
            2.5e-3,
            "0.0025",
        },
        .{ 1e-4, "0.0001" },
        .{
            9.99e-5,
            "9.99e-5",
        },
        .{ 1e-12, "1e-12" },
        .{
            2.5e-15,
            "2.5e-15",
        },
        .{ 1.2e15, "1.2e15" },
        .{ 1e15, "1e15" },
        .{
            999_999_999_999_999.0,
            "999999999999999",
        },
        .{ 123_456.789, "123456.789" },
        .{ -1.5e300, "-1.5e300" },
        .{ 5e-324, "5e-324" },
    };
    var b: [num_text_max]u8 = undefined;
    for (cases) |c| try std.testing.expectEqualStrings(c[1], formatNum(&b, c[0]));
    try std.testing.expectEqualStrings("-9223372036854775808", formatInt(&b, std.math.minInt(i64)));
}
