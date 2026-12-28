//! Engineering-prefix labels for axis ticks and readouts: `3.3n`, `12k`, `-4.7µ`. Display only: the
//! prefixes are SI (`M` is mega), unlike SPICE input. The digits and range rule are `eng()`'s own
//! (expr `formatEng`), so a label and an `eng()` value agree digit for digit. Writes into a caller
//! buffer; never allocates.

const std = @import("std");
const assert = std.debug.assert;
const expr = @import("../expr/expr.zig");

const num_text = expr.num_text;

/// Longest `formatSi` text.
pub const si_max = num_text.eng_text_max;

/// SI prefixes for the exponents -15, -12, …, 12.
const prefixes = [10][]const u8{ "f", "p", "n", "µ", "m", "", "k", "M", "G", "T" };

/// `value` with `digits` significant digits (clamped to 1..=17) and an engineering prefix:
/// `3.3e-9` is `3.3n`, `999.96e3` is `1M` (rounding carries). Past the table the mantissa
/// grows up to three digits (`0.001f`, `999999T`), then the text is scientific (`1e-20`).
/// Every finite value is at most `digits + 7` bytes. Zero (either sign) is `0`; NaN and the
/// infinities print as Rust does (`NaN`, `inf`, `-inf`).
pub fn formatSi(buf: *[si_max]u8, value: f64, digits: usize) []const u8 {
    if (value == 0) {
        buf[0] = '0';
        return buf[0..1];
    }
    if (!std.math.isFinite(value)) {
        const s = if (std.math.isNan(value)) "NaN" else if (value > 0) "inf" else "-inf";
        @memcpy(buf[0..s.len], s);
        return buf[0..s.len];
    }
    const dg: u32 = @intCast(std.math.clamp(digits, 1, 17));
    const s = num_text.formatEng(buf, value, dg, &prefixes);
    assert(std.mem.indexOfAny(u8, s, "123456789") != null);
    assert(s.len <= dg + 7);
    return s;
}

/// `formatSi` appended to `out`.
pub fn appendSi(out: *std.ArrayList(u8), gpa: std.mem.Allocator, value: f64, digits: usize) !void {
    assert(digits < std.math.maxInt(u32));
    var b: [si_max]u8 = undefined;
    const s = formatSi(&b, value, digits);
    assert(s.len > 0);
    try out.appendSlice(gpa, s);
}

fn expectSi(want: []const u8, x: f64, digits: usize) !void {
    var b: [si_max]u8 = undefined;
    try std.testing.expectEqualStrings(want, formatSi(&b, x, digits));
}

test "format engineering" {
    try expectSi("3.3n", 3.3e-9, 3);
    try expectSi("12k", 12_000.0, 3);
    try expectSi("0", 0.0, 3);
    try expectSi("1", 1.0, 3);
    try expectSi("-4.7µ", -4.7e-6, 3);
    try expectSi("33.33G", 33.33e9, 4);
    try expectSi("1M", 999.96e3, 3);
    try expectSi("0", -0.0, 3);
    try expectSi("0.4f", 4e-16, 2);
    try expectSi("1f", 9.9996e-16, 4);
    try expectSi("1500T", 1.5e15, 3);
    try expectSi("NaN", std.math.nan(f64), 3);
    try expectSi("-inf", -std.math.inf(f64), 3);
    try expectSi("1k", 1234.5, 0);
}

test "beyond the prefixes is scientific" {
    const cases = [_]struct { f64, usize, []const u8 }{
        .{ 1e-20, 4, "1e-20" },                      .{ -1.234e-19, 4, "-1.234e-19" },
        .{ 1e-18, 4, "0.001f" },                     .{ -1e-18, 1, "-0.001f" },
        .{ 9.99e-19, 3, "9.99e-19" },                .{ 9.9996e-19, 4, "0.001f" },
        .{ 999.94e15, 4, "999900T" },                .{ 999.95e15, 4, "1e18" },
        .{ 1e18, 4, "1e18" },                        .{ 1e300, 4, "1e300" },
        .{ @bitCast(
            @as(u64, 1),
        ), 4, "4.941e-324" },
        .{ std.math.floatMin(f64), 3, "2.23e-308" },
        .{ std.math.floatMax(
            f64,
        ), 4, "1.797e308" },
        .{ std.math.floatMax(f64), 1, "1e308" },
        .{ -std.math.floatMax(
            f64,
        ), 17, "-1.7976931348623157e308" },
        .{ std.math.floatMax(f64), 3, "1.79e308" },
    };
    for (cases) |c| try expectSi(c[2], c[0], c[1]);
}

// The sweep: every decade, five mantissas, every digit count, both signs, plus the neighbours of
// the table edges: at most `digits + 7` bytes, and read back by `parseNum` (`M` as `meg`) within
// half a unit of the last digit.
test "every finite value is narrow and reads back" {
    const edges = [_]f64{ 1e-18, 1e18, std.math.floatMin(f64), std.math.floatMax(f64), @bitCast(
        @as(u64, 1),
    ) };
    const mants = [_]f64{ 1.0, 1.5, 4.7, 9.99949, 9.9996 };
    var e: i32 = -324;
    while (e <= 308) : (e += 1) {
        for (mants) |m| try sweepOne(m * std.math.pow(f64, 10, @floatFromInt(e)));
    }
    for (edges) |x| {
        const b: u64 = @bitCast(x);
        for ([_]u64{ b - 1, b, b + 1 }) |nb| try sweepOne(@bitCast(nb));
    }
}

fn sweepOne(v: f64) !void {
    if (!std.math.isFinite(v) or v == 0) return;
    for (1..18) |digits| {
        for ([_]f64{ v, -v }) |x| {
            var b: [si_max]u8 = undefined;
            const s = formatSi(&b, x, digits);
            try std.testing.expect(s.len <= digits + 7);
            var sp: [si_max + 3]u8 = undefined;
            const spice = if (s[s.len - 1] == 'M')
                try std.fmt.bufPrint(&sp, "{s}meg", .{s[0 .. s.len - 1]})
            else
                s;
            const back = num_text.parseNum(spice).ok;
            const u: f64 = if (v > 1e308) 1.0 else 0.5;
            const tol = u * std.math.pow(f64, 10, 1 - @as(f64, @floatFromInt(digits))) * v +
                4.0 * std.math.floatEps(f64) * v;
            try std.testing.expect(@abs(back - x) <= tol + @as(f64, @bitCast(@as(u64, 1))));
        }
    }
}
