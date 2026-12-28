//! UTF-8 as Rust's `str::from_utf8` and `String::from_utf8_lossy` see it: the index of the
//! first invalid or truncated sequence (`Utf8Error::valid_up_to`), its length
//! (`error_len`), and lossy decoding that writes one U+FFFD per maximal invalid subpart.
//! Overlong forms, surrogates (`ED A0..BF`) and code points above U+10FFFF are invalid.
//! Owns nothing; allocation (lossy decoding) goes to the caller's list.

const std = @import("std");
const assert = std.debug.assert;

/// Why bytes are not UTF-8, as Rust's `Utf8Error`.
pub const Utf8Error = struct {
    /// Bytes before the bad sequence; they are valid UTF-8.
    valid_up_to: usize,
    /// Length of the invalid sequence (1-3), or null when the input ends inside a sequence.
    error_len: ?u8,
};

/// Returns null when `bytes` is UTF-8, else where and how it is not.
pub fn validate(bytes: []const u8) ?Utf8Error {
    var i: usize = 0;
    while (i < bytes.len) {
        i = skipAscii(bytes, i);
        if (i == bytes.len) break;
        const len = sequenceLen(bytes[i..]);
        if (len.bad) return .{ .valid_up_to = i, .error_len = if (len.truncated) null else len.n };
        assert(len.n >= 2);
        i += len.n;
    }
    assert(i == bytes.len);
    return null;
}

/// Returns `Utf8Error::valid_up_to` of `bytes`, or null when they are UTF-8.
pub fn validUpTo(bytes: []const u8) ?usize {
    assert(bytes.len < std.math.maxInt(usize));
    const e = validate(bytes) orelse return null;
    assert(e.valid_up_to < bytes.len);
    return e.valid_up_to;
}

/// Appends `bytes` to `out` with each invalid subpart replaced by U+FFFD, as Rust's
/// `String::from_utf8_lossy`.
// tidy: allow-fn(allocation-in-loop) appends to the caller's list, reserved up front
pub fn appendLossy(gpa: std.mem.Allocator, bytes: []const u8, out: *std.ArrayList(u8)) !void {
    const before = out.items.len;
    try out.ensureUnusedCapacity(gpa, bytes.len);
    var i: usize = 0;
    while (i < bytes.len) {
        const len = sequenceLen(bytes[i..]);
        if (len.bad) {
            try out.appendSlice(gpa, "\u{fffd}");
        } else {
            try out.appendSlice(gpa, bytes[i..][0..len.n]);
        }
        assert(len.n >= 1);
        i += len.n;
    }
    assert(out.items.len >= before + bytes.len);
}

/// One sequence at the start of a non-empty slice: its length, or the length of the
/// maximal invalid subpart when `bad` (at least 1).
const SeqLen = struct { n: u8, bad: bool, truncated: bool };

/// Rust's `run_utf8_validation` decision for the sequence at `b[0]`.
fn sequenceLen(b: []const u8) SeqLen {
    assert(b.len > 0);
    const first = b[0];
    const width: u8 = switch (first) {
        0x00...0x7f => return .{ .n = 1, .bad = false, .truncated = false },
        0xc2...0xdf => 2,
        0xe0...0xef => 3,
        0xf0...0xf4 => 4,
        else => return .{ .n = 1, .bad = true, .truncated = false },
    };
    // The second byte's range depends on the first (no overlongs, surrogates, > U+10FFFF).
    const lo: u8, const hi: u8 = switch (first) {
        0xe0 => .{ 0xa0, 0xbf },
        0xed => .{ 0x80, 0x9f },
        0xf0 => .{ 0x90, 0xbf },
        0xf4 => .{ 0x80, 0x8f },
        else => .{ 0x80, 0xbf },
    };
    var k: u8 = 1;
    while (k < width) : (k += 1) {
        if (k >= b.len) return .{ .n = k, .bad = true, .truncated = true };
        const c = b[k];
        const ok = if (k == 1) c >= lo and c <= hi else c >= 0x80 and c <= 0xbf;
        if (!ok) return .{ .n = k, .bad = true, .truncated = false };
    }
    assert(k == width);
    return .{ .n = width, .bad = false, .truncated = false };
}

/// Returns the index of the first non-ASCII byte at or after `i`.
// tidy: hot
fn skipAscii(bytes: []const u8, start: usize) usize {
    const lanes = std.simd.suggestVectorLength(u8) orelse 16;
    const V = @Vector(lanes, u8);
    const high: V = @splat(0x80);
    var i = start;
    while (i + lanes <= bytes.len) : (i += lanes) {
        const v: V = bytes[i..][0..lanes].*;
        // rare: a vector with a non-ASCII byte ends the fast path.
        if (@reduce(.Or, v & high) != 0) break;
    }
    // predictable: ASCII text stays in this loop until the first multi-byte character.
    while (i < bytes.len and bytes[i] < 0x80) i += 1;
    assert(i <= bytes.len);
    assert(i >= start);
    return i;
}

/// The obvious validator: one sequence at a time, no ASCII fast path (oracle for `validate`).
fn validateSlow(bytes: []const u8) ?Utf8Error {
    assert(bytes.len < std.math.maxInt(usize));
    var i: usize = 0;
    while (i < bytes.len) {
        const len = sequenceLen(bytes[i..]);
        if (len.bad) return .{ .valid_up_to = i, .error_len = if (len.truncated) null else len.n };
        i += len.n;
    }
    return null;
}

test "valid_up_to and error_len match Rust" {
    const t = std.testing;
    try t.expectEqual(@as(?usize, null), validUpTo("schemify µ \u{1f600}"));
    const cases = [_]struct { []const u8, usize, ?u8 }{
        .{ "ab\xff", 2, 1 },
        .{ "a\xc0\xaf", 1, 1 },
        .{ "a\xed\xa0\x80", 1, 1 },
        .{ "\xf4\x90\x80\x80", 0, 1 },
        .{ "x\xf0\x9f\x98", 1, null },
        .{ "x\xe2\x82", 1, null },
        .{ "x\xe2\x82y", 1, 2 },
        .{ "\xf0\x9f\x98y", 0, 3 },
        .{ "\x80", 0, 1 },
    };
    for (cases) |c| {
        const e = validate(c[0]).?;
        try t.expectEqual(c[1], e.valid_up_to);
        try t.expectEqual(c[2], e.error_len);
    }
}

test "lossy decoding replaces maximal subparts" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try appendLossy(gpa, "a\xf0\x9f\x98b\xffc\xe2\x82", &out);
    try std.testing.expectEqualStrings("a\u{fffd}b\u{fffd}c\u{fffd}", out.items);
}

test "fast validator matches the obvious one and std" {
    var rng = std.Random.DefaultPrng.init(7);
    const r = rng.random();
    var buf: [96]u8 = undefined;
    for (0..20000) |n| {
        const len = n % buf.len;
        for (buf[0..len]) |*b| b.* = if (r.uintLessThan(u8, 4) == 0) r.int(u8) else 'a';
        const fast = validate(buf[0..len]);
        try std.testing.expectEqual(validateSlow(buf[0..len]), fast);
        try std.testing.expectEqual(std.unicode.utf8ValidateSlice(buf[0..len]), fast == null);
    }
}
