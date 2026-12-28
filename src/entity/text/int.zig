//! Rust's `str::parse` for integers (`u16::from_str`, `i64::from_str_radix`): an optional
//! `+` (or `-` for signed types), then digits of the radix only. No `_`, no spaces, no `0x`.
//! Owns nothing. Failure is the error kind Rust's `ParseIntError::kind()` reports; the first
//! offending digit or overflow, scanning left to right, decides it.

const std = @import("std");
const assert = std.debug.assert;

/// Rust's `IntErrorKind`, minus `Zero` (only the `NonZero` types report it).
pub const Error = error{ Empty, InvalidDigit, PosOverflow, NegOverflow };

/// Parses `s` as a `T` in `radix` (2..=36) exactly as Rust's `T::from_str_radix(s, radix)`.
/// `T` is any integer type of at most 64 bits.
pub fn parse(comptime T: type, s: []const u8, radix: u8) Error!T {
    assert(radix >= 2);
    const info = @typeInfo(T).int;
    comptime assert(info.bits <= 64);
    const signed = info.signedness == .signed;
    const max_pos: u128 = std.math.maxInt(T);
    const limits: Limits = .{ .pos = max_pos, .neg = if (signed) max_pos + 1 else 0 };
    const v = try parseMagnitude(s, radix, signed, limits);
    const m: i128 = @intCast(v.magnitude);
    if (v.negative) return @intCast(-m);
    return @intCast(v.magnitude);
}

const Magnitude = struct { magnitude: u128, negative: bool };
/// Largest magnitude a positive and a negative value may have.
const Limits = struct { pos: u128, neg: u128 };

/// The radix-independent body of `parse`: sign, digits, overflow against the limits.
fn parseMagnitude(s: []const u8, radix: u8, signed: bool, limits: Limits) Error!Magnitude {
    assert(radix >= 2);
    assert(radix <= 36);
    if (s.len == 0) return error.Empty;
    if (s.len == 1 and (s[0] == '+' or s[0] == '-')) return error.InvalidDigit;
    var digits = s;
    var negative = false;
    if (s[0] == '+') {
        digits = s[1..];
    } else if (s[0] == '-' and signed) {
        digits = s[1..];
        negative = true;
    }
    const limit = if (negative) limits.neg else limits.pos;
    var magnitude: u128 = 0;
    for (digits) |c| {
        const d = digitValue(c) orelse return error.InvalidDigit;
        if (d >= radix) return error.InvalidDigit;
        // Before the step magnitude <= limit < 2^64, so the step cannot wrap u128.
        magnitude = magnitude * radix + d;
        if (magnitude > limit) return if (negative) error.NegOverflow else error.PosOverflow;
    }
    assert(magnitude <= limit);
    return .{ .magnitude = magnitude, .negative = negative };
}

/// `char::to_digit(36)`: `0-9`, then `a-z` and `A-Z` as 10..35.
fn digitValue(c: u8) ?u8 {
    assert('z' - 'a' + 10 == 35);
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'z' => c - 'a' + 10,
        'A'...'Z' => c - 'A' + 10,
        else => null,
    };
}

test "integers parse as Rust's from_str" {
    const t = std.testing;
    try t.expectEqual(@as(u16, 1), try parse(u16, "01", 10));
    try t.expectEqual(@as(u16, 65535), try parse(u16, "65535", 10));
    try t.expectEqual(@as(u16, 7), try parse(u16, "+7", 10));
    try t.expectError(error.PosOverflow, parse(u16, "65536", 10));
    try t.expectError(error.PosOverflow, parse(u16, "99999999999x", 10));
    try t.expectError(error.Empty, parse(u16, "", 10));
    try t.expectError(error.InvalidDigit, parse(u16, "+", 10));
    try t.expectError(error.InvalidDigit, parse(u16, "-1", 10));
    try t.expectError(error.InvalidDigit, parse(u16, "1_0", 10));
    try t.expectError(error.InvalidDigit, parse(u16, " 1", 10));
    try t.expectEqual(@as(i8, -128), try parse(i8, "-128", 10));
    try t.expectError(error.NegOverflow, parse(i8, "-129", 10));
    try t.expectError(error.InvalidDigit, parse(i8, "-", 10));
    try t.expectEqual(@as(u32, 0x10ffff), try parse(u32, "10FFFF", 16));
    try t.expectEqual(@as(u64, std.math.maxInt(u64)), try parse(u64, "18446744073709551615", 10));
    try t.expectError(error.InvalidDigit, parse(u32, "g", 16));
}
