//! Line- and token-oriented cursor over UTF-8 or UTF-16LE `.raw` text, with raw byte access for
//! binary sections. `unit` is the code-unit width (1 or 2 bytes). Lines come out as valid UTF-8
//! (invalid UTF-8 and lone surrogates become U+FFFD, as Rust's lossy decoding), into a caller-owned
//! buffer. Owns nothing.

const std = @import("std");
const assert = std.debug.assert;
const text = @import("../text/text.zig");
const plot = @import("plot.zig");

const Allocator = std.mem.Allocator;

/// The cursor.
pub const Reader = struct {
    bytes: []const u8,
    pos: usize,
    unit: u8,

    /// UTF-16LE when `bytes` opens with the `FF FE` BOM (skipped) or a zero second byte.
    pub fn init(bytes: []const u8) Reader {
        const bom = bytes.len >= 2 and bytes[0] == 0xff and bytes[1] == 0xfe;
        const utf16 = bom or (bytes.len >= 2 and bytes[1] == 0);
        const r: Reader = .{
            .bytes = bytes,
            .pos = if (bom) 2 else 0,
            .unit = if (utf16) 2 else 1,
        };
        assert(r.pos <= bytes.len);
        return r;
    }

    /// True when no whole code unit remains.
    pub fn atEnd(r: *const Reader) bool {
        assert(r.unit == 1 or r.unit == 2);
        const end = r.pos + r.unit > r.bytes.len;
        assert(end or r.remaining() >= r.unit);
        return end;
    }

    /// Bytes after the cursor.
    pub fn remaining(r: *const Reader) usize {
        const n = r.bytes.len - @min(r.pos, r.bytes.len);
        assert(n <= r.bytes.len);
        return n;
    }

    /// The code unit at the cursor (a byte or a UTF-16 unit), if a whole one remains.
    pub fn peek(r: *const Reader) ?u16 {
        assert(r.pos <= r.bytes.len);
        assert(r.unit == 1 or r.unit == 2);
        if (r.atEnd()) return null;
        if (r.unit == 1) return r.bytes[r.pos];
        return std.mem.readInt(u16, r.bytes[r.pos..][0..2], .little);
    }

    /// One text line without its `\r\n`, as UTF-8 in `buf` (or borrowed from the input when
    /// it already is); null at the end. Always consumes a unit; a trailing odd byte of
    /// UTF-16 is dropped.
    pub fn readLine(
        r: *Reader,
        gpa: Allocator,
        buf: *std.ArrayList(u8),
    ) error{OutOfMemory}!?[]const u8 {
        if (r.atEnd()) {
            r.pos = r.bytes.len;
            return null;
        }
        const start = r.pos;
        buf.clearRetainingCapacity();
        if (r.unit == 1) {
            const rest = r.bytes[r.pos..];
            const len = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
            r.pos += @min(len + 1, rest.len);
            assert(r.pos > start);
            var line = rest[0..len];
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
            if (text.utf8.validate(line) == null) return line;
            try text.utf8.appendLossy(gpa, line, buf);
            return buf.items;
        }
        var cur = r.*; // a local cursor: the loop does not store through `r`
        defer r.* = cur;
        // Bounded by the input: each pass consumes a unit.
        while (cur.peek()) |u| {
            cur.pos += 2;
            if (u == '\n') break;
            if (u == '\r') continue;
            // `char::from_u32`: a lone surrogate is no char.
            const cp: u21 = if (u >= 0xd800 and u <= 0xdfff) 0xfffd else u;
            var enc: [4]u8 = undefined;
            // tidy: allow(swallowed-error) not a surrogate, so it encodes
            const n = std.unicode.utf8Encode(cp, &enc) catch unreachable;
            try buf.appendSlice(gpa, enc[0..n]);
        }
        if (cur.atEnd()) cur.pos = cur.bytes.len;
        assert(cur.pos > start);
        return buf.items;
    }

    /// Skips the rest of the current line (after the last ASCII value).
    pub fn skipLine(r: *Reader) void {
        assert(r.unit == 1 or r.unit == 2);
        var cur = r.*;
        // Bounded by the input: each pass consumes a unit.
        while (cur.peek()) |u| {
            cur.pos += cur.unit;
            if (u == '\n') break;
        }
        assert(cur.pos <= cur.bytes.len);
        r.* = cur;
    }

    /// The next number token; separators are ASCII whitespace and `,`. Null at the end, for
    /// a token over 64 units or with a non-ASCII unit, or one Rust's `f64` parse refuses.
    pub fn number(r: *Reader) ?f64 {
        assert(r.unit == 1 or r.unit == 2);
        // ponytail: one unit at a time for both encodings; the float parse dominates.
        var cur = r.*;
        defer r.* = cur;
        while (cur.peek()) |u| {
            if (!(u < 0x80 and isSep(@intCast(u)))) break;
            cur.pos += cur.unit;
        }
        var buf: [64]u8 = undefined;
        var len: usize = 0;
        while (cur.peek()) |u| {
            if (u < 0x80 and isSep(@intCast(u))) break;
            if (len == buf.len or u > 0x7f) return null;
            buf[len] = @intCast(u);
            len += 1;
            cur.pos += cur.unit;
        }
        if (len == 0) return null;
        assert(r.pos <= r.bytes.len);
        return parseF64(buf[0..len]);
    }

    /// Consumes exactly `want` raw bytes; `Truncated` when fewer remain.
    pub fn takeBytes(r: *Reader, want: usize, d: *plot.Diag) plot.Error![]const u8 {
        assert(r.pos <= r.bytes.len);
        const avail = r.remaining();
        if (avail < want) return d.truncated(want, avail);
        const out = r.bytes[r.pos..][0..want];
        r.pos += want;
        assert(r.pos <= r.bytes.len);
        return out;
    }
};

/// The next Unicode-whitespace-separated word of valid UTF-8 `s` from `at`.
pub fn nextWord(s: []const u8, at: *usize) ?[]const u8 {
    assert(at.* <= s.len);
    var i = at.*;
    while (i < s.len) {
        const c = text.unicode.decode(s, i);
        if (!text.unicode.isWhitespace(c[0])) break;
        i += c[1];
    }
    if (i == s.len) {
        at.* = i;
        return null;
    }
    const start = i;
    while (i < s.len) {
        const c = text.unicode.decode(s, i);
        if (text.unicode.isWhitespace(c[0])) break;
        i += c[1];
    }
    at.* = i;
    assert(i > start);
    return s[start..i];
}

/// Token separator of the `Values:` section: ASCII whitespace (0x09..0x0D, space) or `,`.
fn isSep(u: u8) bool {
    const sep = u == ',' or u == ' ' or (u >= 0x09 and u <= 0x0d);
    assert(!sep or !(std.ascii.isAlphanumeric(u) or u == '+' or u == '-' or u == '.'));
    return sep;
}

/// Rust's `str::parse::<f64>`: `[+-]?` then `inf`, `infinity`, `nan` (any case) or
/// `digits[.digits][(e|E)[+-]?digits]` with a digit before or after the dot. Refuses what
/// Rust refuses (hex, `_`, a bare `e`, spaces); the value is correctly rounded either way.
pub fn parseF64(s: []const u8) ?f64 {
    assert(s.len <= 64);
    var body = s;
    const negative = body.len > 0 and body[0] == '-';
    if (body.len > 0 and (body[0] == '+' or body[0] == '-')) body = body[1..];
    const special: ?f64 = if (std.ascii.eqlIgnoreCase(body, "inf") or
        std.ascii.eqlIgnoreCase(body, "infinity"))
        std.math.inf(f64)
    else if (std.ascii.eqlIgnoreCase(body, "nan")) std.math.nan(f64) else null;
    if (special) |x| return if (negative) -x else x;
    if (!decimalGrammar(body)) return null;
    const x = std.fmt.parseFloat(f64, s) catch return null;
    assert(!std.math.isNan(x));
    return x;
}

/// The decimal part of Rust's float grammar.
fn decimalGrammar(s: []const u8) bool {
    assert(s.len <= 64);
    var i: usize = 0;
    var mantissa: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) mantissa += 1;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) mantissa += 1;
    }
    if (mantissa == 0) return false;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        const start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == start) return false;
    }
    assert(i <= s.len);
    return i == s.len;
}

test "parseF64 follows Rust's grammar" {
    const ok = [_]struct { []const u8, f64 }{
        .{ "1", 1 },                        .{ "+1.5", 1.5 }, .{ ".5", 0.5 },  .{ "5.", 5 },
        .{ "-3e2", -300 },                  .{ "1E+2", 100 }, .{ "0.1", 0.1 }, .{ "1e-400", 0 },
        .{ "-.3007519E-03", -3.007519e-4 },
    };
    for (ok) |c| try std.testing.expectEqual(c[1], parseF64(c[0]).?);
    for ([_][]const u8{ "inf", "-Infinity", "NaN", "+nan" }) |s| try std.testing.expect(
        parseF64(s) != null,
    );
    try std.testing.expect(std.math.isNegativeInf(parseF64("-inf").?));
    const bad = [_][]const u8{
        "",
        "+",
        ".",
        "e5",
        "1e",
        "1e+",
        "0x10",
        "1_000",
        " 1",
        "1 ",
        "1.2.3",
        "infx",
        "--1",
    };
    for (bad) |s| try std.testing.expect(parseF64(s) == null);
}

test "UTF-16 lines and odd tails" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var r = Reader.init(&.{ 0xff, 0xfe, 'a', 0, '\r', 0, '\n', 0, 0x00, 0xd8, 'b' });
    try std.testing.expectEqual(@as(u8, 2), r.unit);
    try std.testing.expectEqualStrings("a", (try r.readLine(gpa, &buf)).?);
    try std.testing.expectEqualStrings("\u{fffd}", (try r.readLine(gpa, &buf)).?);
    try std.testing.expect(try r.readLine(gpa, &buf) == null);
    var u = Reader.init("x\xffy\r\nz");
    try std.testing.expectEqualStrings("x\u{fffd}y", (try u.readLine(gpa, &buf)).?);
    try std.testing.expectEqualStrings("z", (try u.readLine(gpa, &buf)).?);
}
