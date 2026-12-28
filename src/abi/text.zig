//! Line-record text <-> words, values, body lines and record chunks: the codec events and output
//! records use. Lexing never panics on any input; every failure is `error.Parse`. Values lex
//! without allocating; only a quoted value with an escape is decoded, into the caller's arena.
//! Numbers follow Rust's `FromStr` grammar, not Zig's (`_` separators, hex floats, `-0` on unsigned
//! refused).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const unicode = @import("../entity/text/text.zig").unicode;

/// Longest `\u{…}` escape, in hex digits.
const unicode_digits_max = 6;

/// Whether byte `b` may appear in a bare value (bytes >= 0x80 always may).
fn isBchar(b: u8) bool {
    return b > ' ' and b != '"' and b != '\\' and b != 0x7f;
}

fn isSpace(b: u8) bool {
    return b == ' ' or b == '\t';
}

fn trimStart(s: []const u8) []const u8 {
    return std.mem.trimStart(u8, s, " \t");
}

/// Whether `s` is a word: ASCII letter, then letters, digits or `_ - . :`.
pub fn isWord(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s[1..]) |b| {
        const ok = std.ascii.isAlphanumeric(b) or b == '_' or b == '-' or b == '.' or b == ':';
        if (!ok) return false;
    }
    assert(isBare(s));
    return true;
}

/// Whether `s` can be written bare: non-empty, all bchar, not starting with `#` or `|`.
pub fn isBare(s: []const u8) bool {
    if (s.len == 0 or s[0] == '#' or s[0] == '|') return false;
    for (s) |b| if (!isBchar(b)) return false;
    return true;
}

/// A line split into its leading word and the text after it (leading whitespace dropped).
pub const Split = struct { word: []const u8, rest: []const u8 };

/// Splits `line` (no leading whitespace) at its first space or TAB; the head must be a word.
pub fn splitWord(line: []const u8) error{Parse}!Split {
    const end = std.mem.indexOfAny(u8, line, " \t") orelse line.len;
    if (!isWord(line[0..end])) return error.Parse;
    const rest = trimStart(line[end..]);
    assert(end + rest.len <= line.len);
    return .{ .word = line[0..end], .rest = rest };
}

/// One lexed value. `escaped`: `bytes` was decoded into the arena (not a slice of the input).
pub const Value = struct { bytes: []const u8, escaped: bool };

/// A value found at the front of a text, before decoding.
const Lexed = struct {
    /// Bare bytes, or the bytes between the quotes.
    raw: []const u8,
    escaped: bool,
    after: []const u8,
};

/// Iterates the whitespace-separated values of a text. Stops after the first error.
pub const Values = struct {
    rest: []const u8,

    /// The next value; null at the end. Decodes an escaped quoted value into `arena`.
    pub fn next(v: *Values, arena: Allocator) error{ Parse, OutOfMemory }!?Value {
        const lexed = (try v.advance()) orelse return null;
        if (!lexed.escaped) return .{ .bytes = lexed.raw, .escaped = false };
        const out = try arena.alloc(u8, lexed.raw.len);
        const n = unescape(lexed.raw, out);
        assert(n <= lexed.raw.len);
        return .{ .bytes = out[0..n], .escaped = true };
    }

    /// The next value, or `error.Parse` when none is left.
    pub fn need(v: *Values, arena: Allocator) error{ Parse, OutOfMemory }!Value {
        return (try v.next(arena)) orelse error.Parse;
    }

    /// The next value, which must not need unescaping (identifiers). Never allocates.
    pub fn needPlain(v: *Values) error{Parse}![]const u8 {
        const lexed = (try v.advance()) orelse return error.Parse;
        if (lexed.escaped) return error.Parse;
        assert(lexed.raw.len <= v.rest.len + lexed.raw.len);
        return lexed.raw;
    }

    /// The next value parsed as integer `T` with Rust's `FromStr` grammar.
    pub fn needInt(v: *Values, comptime T: type) error{Parse}!T {
        var buf: [128]u8 = undefined;
        const s = try v.needSmall(&buf);
        return parseRustInt(T, s) orelse error.Parse;
    }

    /// Succeeds only when no value (well-formed or not) is left.
    pub fn end(v: *Values) error{Parse}!void {
        v.rest = trimStart(v.rest);
        if (v.rest.len != 0) return error.Parse;
        assert(v.rest.len == 0);
    }

    /// The unconsumed text, leading whitespace removed.
    pub fn restText(v: *const Values) []const u8 {
        const rest = trimStart(v.rest);
        assert(rest.len <= v.rest.len);
        return rest;
    }

    // ponytail: an escaped number over 128 bytes is refused (Rust would parse e.g. a
    // quoted 200-digit `0…01`); decode into an arena if a plugin ever needs that.
    fn needSmall(v: *Values, buf: []u8) error{Parse}![]const u8 {
        const lexed = (try v.advance()) orelse return error.Parse;
        if (!lexed.escaped) return lexed.raw;
        if (lexed.raw.len > buf.len) return error.Parse;
        const n = unescape(lexed.raw, buf);
        assert(n <= buf.len);
        return buf[0..n];
    }

    fn advance(v: *Values) error{Parse}!?Lexed {
        const rest = trimStart(v.rest);
        v.rest = rest;
        if (rest.len == 0) return null;
        const lexed = lexValue(rest) catch {
            v.rest = "";
            return error.Parse;
        };
        if (lexed.after.len != 0 and !isSpace(lexed.after[0])) {
            v.rest = "";
            return error.Parse;
        }
        assert(lexed.after.len < rest.len);
        v.rest = lexed.after;
        return lexed;
    }
};

/// Iterates the values of `text`.
pub fn values(text: []const u8) Values {
    return .{ .rest = text };
}

/// Succeeds when every value of `text` lexes. Never allocates.
pub fn lexAll(text: []const u8) error{Parse}!void {
    var it = values(text);
    var count: usize = 0;
    while (try it.advance()) |_| count += 1;
    assert(count <= text.len);
    assert(it.rest.len == 0);
}

fn lexValue(text: []const u8) error{Parse}!Lexed {
    assert(text.len > 0);
    assert(!isSpace(text[0]));
    if (text[0] == '"') return lexQuoted(text[1..]);
    var end: usize = 0;
    while (end < text.len and isBchar(text[end])) end += 1;
    if (end == 0 or text[0] == '#' or text[0] == '|') return error.Parse;
    return .{ .raw = text[0..end], .escaped = false, .after = text[end..] };
}

/// Validates a quoted value's body; `q` starts just after the opening quote.
fn lexQuoted(q: []const u8) error{Parse}!Lexed {
    var escaped = false;
    var i: usize = 0;
    while (i < q.len) {
        switch (q[i]) {
            '"' => return .{ .raw = q[0..i], .escaped = escaped, .after = q[i + 1 ..] },
            '\r', '\n' => return error.Parse,
            '\\' => {
                escaped = true;
                if (i + 1 >= q.len) return error.Parse;
                i += switch (q[i + 1]) {
                    '"', '\\', 'n', 't' => 2,
                    'u' => 2 + try lexUnicode(q[i + 2 ..], null),
                    else => return error.Parse,
                };
            },
            else => i += 1,
        }
    }
    return error.Parse;
}

/// Lexes `{1*6HEXDIG}` after `\u`; returns its length and, if wanted, the scalar value.
fn lexUnicode(s: []const u8, scalar: ?*u21) error{Parse}!usize {
    if (s.len == 0 or s[0] != '{') return error.Parse;
    var value: u32 = 0;
    var digits: usize = 0;
    while (digits <= unicode_digits_max) : (digits += 1) {
        if (1 + digits >= s.len) return error.Parse;
        const b = s[1 + digits];
        if (b == '}' and digits > 0) {
            if (value > 0x10ffff or (value >= 0xd800 and value <= 0xdfff)) return error.Parse;
            if (scalar) |out| out.* = @intCast(value);
            return digits + 2;
        }
        if (digits == unicode_digits_max) return error.Parse;
        value = value * 16 + (std.fmt.charToDigit(b, 16) catch return error.Parse);
    }
    unreachable;
}

/// Decodes a validated quoted body into `out` (at least `raw.len` bytes); returns its length.
fn unescape(raw: []const u8, out: []u8) usize {
    assert(out.len >= raw.len);
    var i: usize = 0;
    var n: usize = 0;
    while (i < raw.len) {
        if (raw[i] != '\\') {
            out[n] = raw[i];
            n += 1;
            i += 1;
            continue;
        }
        const e = raw[i + 1];
        if (e == 'u') {
            var scalar: u21 = 0;
            // tidy: allow(swallowed-error) `raw` was validated by lexQuoted
            const len = lexUnicode(raw[i + 2 ..], &scalar) catch unreachable;
            // tidy: allow(swallowed-error) a validated scalar always encodes
            n += std.unicode.utf8Encode(scalar, out[n..]) catch unreachable;
            i += 2 + len;
            continue;
        }
        out[n] = switch (e) {
            'n' => '\n',
            't' => '\t',
            else => e,
        };
        n += 1;
        i += 2;
    }
    assert(n <= i);
    return n;
}

/// Parses an integer with Rust's `FromStr`: optional `+` (and `-` for signed `T`), then one
/// or more ASCII digits; overflow is null.
pub fn parseRustInt(comptime T: type, s: []const u8) ?T {
    comptime assert(@typeInfo(T) == .int);
    var digits = s;
    var negative = false;
    if (s.len > 0 and (s[0] == '+' or (s[0] == '-' and @typeInfo(T).int.signedness == .signed))) {
        negative = s[0] == '-';
        digits = s[1..];
    }
    if (digits.len == 0) return null;
    var value: T = 0;
    for (digits) |b| {
        if (!std.ascii.isDigit(b)) return null;
        const d: T = @intCast(b - '0');
        value = std.math.mul(T, value, 10) catch return null;
        value = (if (negative) std.math.sub(T, value, d) else std.math.add(T, value, d)) catch
            return null;
    }
    assert(!negative or value <= 0);
    return value;
}

/// Parses an `f64` with Rust's `FromStr` grammar: `[+-]?` then `inf`, `infinity`, `nan`
/// (any case) or `digits[.digits][(e|E)[+-]?digits]` with a digit before or after the dot.
pub fn parseRustFloat(s: []const u8) ?f64 {
    var body = s;
    if (body.len > 0 and (body[0] == '+' or body[0] == '-')) body = body[1..];
    const special = std.ascii.eqlIgnoreCase(body, "inf") or
        std.ascii.eqlIgnoreCase(body, "infinity") or std.ascii.eqlIgnoreCase(body, "nan");
    if (!special and !decimalGrammar(body)) return null;
    const x = std.fmt.parseFloat(f64, s) catch return null;
    assert(special or !std.math.isNan(x));
    return x;
}

fn decimalGrammar(s: []const u8) bool {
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

/// Appends `v` as one value: bare when legal, else quoted with escapes. The output never
/// holds CR, LF or NUL and lexes back to exactly `v`.
// tidy: allow-fn(allocation-in-loop) appends into the caller's list; growth is amortized
pub fn pushValue(out: *std.ArrayList(u8), gpa: Allocator, v: []const u8) !void {
    const before = out.items.len;
    if (isBare(v)) {
        try out.appendSlice(gpa, v);
    } else {
        try out.append(gpa, '"');
        for (v) |b| switch (b) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0...8, 0x0b...0x1f, 0x7f => try out.print(gpa, "\\u{{{x}}}", .{b}),
            else => try out.append(gpa, b),
        };
        try out.append(gpa, '"');
    }
    const written = out.items[before..];
    assert(std.mem.indexOfAny(u8, written, "\r\n\x00") == null);
    assert(written.len >= v.len);
}

/// Rust `str::lines`: split after each LF; strip that LF and then one CR before it. A final
/// LF adds no line; a lone final CR is kept.
pub const RustLines = struct {
    rest: []const u8,

    pub fn next(l: *RustLines) ?[]const u8 {
        if (l.rest.len == 0) return null;
        const nl = std.mem.indexOfScalar(u8, l.rest, '\n') orelse {
            defer l.rest = "";
            return l.rest;
        };
        var line = l.rest[0..nl];
        l.rest = l.rest[nl + 1 ..];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        return line;
    }
};

/// Appends `body` as verbatim lines (`  | text`, `  |` for an empty line), Rust `str::lines`.
// tidy: allow-fn(allocation-in-loop) appends into the caller's list; growth is amortized
pub fn pushVerbatim(out: *std.ArrayList(u8), gpa: Allocator, body: []const u8) !void {
    const before = out.items.len;
    var it: RustLines = .{ .rest = body };
    while (it.next()) |line| {
        if (line.len == 0) {
            try out.appendSlice(gpa, "  |\n");
        } else {
            try out.appendSlice(gpa, "  | ");
            try out.appendSlice(gpa, line);
            try out.append(gpa, '\n');
        }
    }
    assert(out.items.len >= before);
    assert(out.items.len == before or out.items[out.items.len - 1] == '\n');
}

/// An indented attribute line: its word and the values text after it.
pub const Attr = struct { word: []const u8, values: []const u8 };

/// One line after a record's first line.
pub const BodyLine = union(enum) { blank, comment, attr: Attr, verbatim: []const u8 };

/// Classifies one body line (no LF inside).
pub fn bodyLine(line: []const u8) error{Parse}!BodyLine {
    assert(std.mem.indexOfScalar(u8, line, '\n') == null);
    const trimmed = trimStart(line);
    if (trimmed.len == 0) return .blank;
    if (trimmed.len == line.len) return error.Parse;
    if (trimmed[0] == '#') return .comment;
    if (trimmed[0] == '|') {
        const after = trimmed[1..];
        if (after.len == 0) return .{ .verbatim = "" };
        if (after[0] == ' ') return .{ .verbatim = after[1..] };
        return error.Parse;
    }
    const split = try splitWord(trimmed);
    return .{ .attr = .{ .word = split.word, .values = split.rest } };
}

/// Iterates the non-empty lines of a body: split at LF, one trailing CR dropped per line.
pub const Lines = struct {
    rest: ?[]const u8,

    /// The next non-empty line.
    pub fn next(l: *Lines) ?[]const u8 {
        while (l.rest) |rest| {
            const nl = std.mem.indexOfScalar(u8, rest, '\n');
            var line = rest[0 .. nl orelse rest.len];
            l.rest = if (nl) |i| rest[i + 1 ..] else null;
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
            if (line.len > 0) return line;
        }
        return null;
    }
};

/// Iterates the non-empty lines of `body`.
pub fn lines(body: []const u8) Lines {
    return .{ .rest = body };
}

/// Appends the verbatim lines of `body` joined with LF (blank and comment lines skipped).
/// On error `out` is left as it was.
pub fn verbatimBody(out: *std.ArrayList(u8), gpa: Allocator, body: []const u8) error{
    Parse,
    OutOfMemory,
}!void {
    const before = out.items.len;
    errdefer out.shrinkRetainingCapacity(before);
    var first = true;
    var it = lines(body);
    while (it.next()) |line| {
        switch (try bodyLine(line)) {
            .blank, .comment => {},
            .attr => return error.Parse,
            .verbatim => |content| {
                if (!first) try out.append(gpa, '\n');
                first = false;
                try out.appendSlice(gpa, content);
            },
        }
    }
    assert(out.items.len - before <= body.len);
}

/// Iterates the top-level records of a byte stream (see `chunks`).
pub const Chunks = struct {
    rest: []const u8,

    /// The next record chunk: a column-0 line plus the indented or blank lines after it,
    /// ending at the last non-blank one, without its terminator. Never empty.
    pub fn next(c: *Chunks) ?[]const u8 {
        const all = c.rest;
        var first: Line = undefined;
        // Bounded by the line count: every pass consumes one line or returns.
        while (c.rest.len > 0) {
            first = splitLine(c.rest);
            if (!isBlank(first.line) and first.line[0] != '#') break;
            c.rest = first.after;
        } else return null;
        const start = all.len - c.rest.len;
        var end = start + first.line.len;
        c.rest = first.after;
        while (c.rest.len > 0) {
            const l = splitLine(c.rest);
            if (!(isBlank(l.line) or isSpace(l.line[0]))) break;
            if (!isBlank(l.line)) end = all.len - c.rest.len + l.line.len;
            c.rest = l.after;
        }
        assert(start < end);
        assert(end <= all.len);
        return all[start..end];
    }
};

/// Splits a byte stream into top-level records; works on bytes so one bad record cannot
/// poison its neighbours.
pub fn chunks(bytes: []const u8) Chunks {
    return .{ .rest = bytes };
}

const Line = struct { line: []const u8, after: []const u8 };

fn splitLine(bytes: []const u8) Line {
    const nl = std.mem.indexOfScalar(u8, bytes, '\n') orelse return .{ .line = bytes, .after = "" };
    return .{ .line = bytes[0..nl], .after = bytes[nl + 1 ..] };
}

fn isBlank(line: []const u8) bool {
    for (line) |b| if (b != ' ' and b != '\t' and b != '\r') return false;
    return true;
}

/// Rust `str::trim`: Unicode White_Space removed at both ends. `s` must be valid UTF-8.
pub fn trimRust(s: []const u8) []const u8 {
    assert(std.unicode.utf8ValidateSlice(s));
    const t = unicode.trim(s);
    assert(t.len <= s.len);
    return t;
}

/// The longest prefix of `s` of at most `max` bytes that ends on a UTF-8 char boundary.
pub fn truncateUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and s[end] & 0xc0 == 0x80) end -= 1;
    assert(end <= max);
    assert(max - end < 4);
    return s[0..end];
}
