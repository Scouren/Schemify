//! Lexer: source text and a byte offset → the next `Token`. Streams one token at a time (the parser
//! holds the only lookahead); string literals are unescaped straight into the caller's pool.
//! Failures: X001 (number literals), X002 (string over 1 MiB), X009. `src` is valid UTF-8 (asserted
//! by the caller at the API boundary).

const std = @import("std");
const assert = std.debug.assert;
const text = @import("../text/text.zig");
const expr = @import("expr.zig");

const Span = expr.Span;
const Diag = expr.Diag;
const unicode = text.unicode;

/// Token kind.
pub const Tag = enum(u8) {
    int,
    num,
    str,
    ident,
    ns_ident,
    true_,
    false_,
    pi,
    plus,
    minus,
    star,
    slash,
    percent,
    caret,
    eq_eq,
    not_eq,
    lt,
    le,
    gt,
    ge,
    and_and,
    or_or,
    bang,
    question,
    colon,
    lparen,
    rparen,
    comma,
    eof,
};

/// One token; literals carry their value (`str` is a range of the caller's pool).
pub const Token = struct {
    tag: Tag,
    span: Span,
    int: i64 = 0,
    num: f64 = 0,
    str_start: u32 = 0,
    str_len: u32 = 0,
};

/// A lexed number literal (`int` or `num`) or why it is malformed; `end` is one past it.
pub const Number = struct {
    tag: enum { int, num, err },
    end: usize,
    int: i64 = 0,
    num: f64 = 0,
    reason: []const u8 = "",
};

const Scale = union(enum) { pow10: i32, mil };

const suffixes = [_]struct { []const u8, Scale }{
    .{ "f", .{ .pow10 = -15 } },     .{ "p", .{ .pow10 = -12 } },
    .{ "n", .{ .pow10 = -9 } },      .{ "u", .{ .pow10 = -6 } },
    .{ "\u{b5}", .{ .pow10 = -6 } }, .{ "\u{3bc}", .{ .pow10 = -6 } },
    .{ "m", .{ .pow10 = -3 } },      .{ "k", .{ .pow10 = 3 } },
    .{ "meg", .{ .pow10 = 6 } },     .{ "g", .{ .pow10 = 9 } },
    .{ "t", .{ .pow10 = 12 } },      .{ "mil", .mil },
};

fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn at(src: []const u8, i: usize) u8 {
    return if (i < src.len) src[i] else 0;
}

/// Lexes the token at or after `pos` (blanks skipped); spans are absolute offsets in `src`.
pub fn next(
    gpa: std.mem.Allocator,
    src: []const u8,
    pos: usize,
    pool: *std.ArrayList(u8),
    d: *Diag,
) expr.Error!Token {
    assert(pos <= src.len);
    var i = pos;
    while (i < src.len and isBlank(src[i])) i += 1;
    if (i == src.len) return .{ .tag = .eof, .span = Span.init(i, i) };
    const c = src[i];
    const n = at(src, i + 1);
    const one: ?Tag = switch (c) {
        '+' => .plus,
        '-' => .minus,
        '*' => .star,
        '/' => .slash,
        '%' => .percent,
        '^' => .caret,
        '?' => .question,
        ':' => .colon,
        '(' => .lparen,
        ')' => .rparen,
        ',' => .comma,
        '!' => if (n == '=') null else .bang,
        '<' => if (n == '=') null else .lt,
        '>' => if (n == '=') null else .gt,
        else => null,
    };
    assert(i < src.len);
    assert(!isBlank(c));
    if (one) |t| return .{ .tag = t, .span = Span.init(i, i + 1) };
    const two: ?Tag = switch (c) {
        '=' => if (n == '=') .eq_eq else null,
        '!' => .not_eq,
        '<' => .le,
        '>' => .ge,
        '&' => if (n == '&') .and_and else null,
        '|' => if (n == '|') .or_or else null,
        else => null,
    };
    if (two) |t| {
        assert(i + 2 <= src.len);
        return .{ .tag = t, .span = Span.init(i, i + 2) };
    }
    if (isDigit(c) or (c == '.' and isDigit(n))) return numberToken(src, i, d);
    if (c == '"') return string(gpa, src, i, pool, d);
    if (std.ascii.isAlphabetic(c) or c == '_') return ident(src, i);
    const ch = unicode.decode(src, i);
    const hint = switch (c) {
        '=' => " (comparison is `==`)",
        '&' => " (logical and is `&&`)",
        '|' => " (logical or is `||`)",
        else => "",
    };
    const sp = Span.init(i, i + ch[1]);
    return d.fail(.X009, sp, "unexpected character `{s}`{s}", .{ src[i .. i + ch[1]], hint });
}

fn ident(src: []const u8, start: usize) Token {
    assert(std.ascii.isAlphabetic(src[start]) or src[start] == '_');
    const end = wordEnd(src, start + 1);
    const ns_name = std.ascii.isAlphabetic(at(src, end + 1)) or at(src, end + 1) == '_';
    if (at(src, end) == '.' and ns_name) {
        return .{ .tag = .ns_ident, .span = Span.init(start, wordEnd(src, end + 2)) };
    }
    const w = src[start..end];
    const tag: Tag = if (std.mem.eql(u8, w, "true"))
        .true_
    else if (std.mem.eql(
        u8,
        w,
        "false",
    )) .false_ else if (std.mem.eql(u8, w, "pi")) .pi else .ident;
    assert(end > start);
    return .{ .tag = tag, .span = Span.init(start, end) };
}

fn wordEnd(src: []const u8, from: usize) usize {
    assert(from <= src.len);
    var i = from;
    while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_')) i += 1;
    assert(i >= from);
    return i;
}

fn numberToken(src: []const u8, start: usize, d: *Diag) expr.Error!Token {
    assert(start < src.len);
    const lit = number(src, start);
    if (lit.tag == .err) {
        const end = @max(lit.end, start + 1);
        return d.fail(.X001, Span.init(start, end), "{s}: `{s}`", .{ lit.reason, src[start..end] });
    }
    assert(lit.end > start);
    const sp = Span.init(start, lit.end);
    if (lit.tag == .int) return .{ .tag = .int, .span = sp, .int = lit.int };
    return .{ .tag = .num, .span = sp, .num = lit.num };
}

fn digitsEnd(src: []const u8, from: usize) usize {
    assert(from <= src.len);
    var i = from;
    while (i < src.len and isDigit(src[i])) i += 1;
    assert(i == src.len or !isDigit(src[i]));
    return i;
}

/// The number literal at `start`: `digits[.digits][(e|E)[+-]digits][suffix]` or `.digits…`. Digits
/// only, in i64 range, is an int; everything else a num.
pub fn number(src: []const u8, start: usize) Number {
    assert(start < src.len);
    var i = digitsEnd(src, start);
    var plain = true;
    if (at(src, i) == '.') {
        const frac = i + 1;
        i = digitsEnd(src, frac);
        if (i == frac) return .{ .tag = .err, .end = i, .reason = "digit expected after `.`" };
        plain = false;
    }
    if (i == start) return .{ .tag = .err, .end = i + 1, .reason = "digit expected" };
    const mant_end = i;
    var exp: i64 = 0;
    if (at(src, i) == 'e' or at(src, i) == 'E') {
        var j = i + 1;
        const neg = at(src, j) == '-';
        if (at(src, j) == '+' or at(src, j) == '-') j += 1;
        if (isDigit(at(src, j))) {
            const exp_end = digitsEnd(src, j);
            for (src[j..exp_end]) |c| exp = @min(exp * 10 + (c - '0'), 1_000_000);
            if (neg) exp = -exp;
            i = exp_end;
            plain = false;
        }
    }
    const tail_start = i;
    while (i < src.len) {
        const ch = unicode.decode(src, i);
        if (!(unicode.isAlphanumeric(ch[0]) or ch[0] == '_')) break;
        i += ch[1];
    }
    const tail = src[tail_start..i];
    var scale: Scale = .{ .pow10 = 0 };
    if (tail.len > 0) {
        const found = for (suffixes) |s| {
            if (std.ascii.eqlIgnoreCase(s[0], tail)) break s[1];
        } else null;
        scale = found orelse return .{
            .tag = .err,
            .end = i,
            .reason = "bad SI suffix (trailing letters are not accepted)",
        };
    }
    const mant = src[start..mant_end];
    assert(mant.len > 0);
    assert(exp >= -1_000_000);
    assert(exp <= 1_000_000);
    if (plain and tail.len == 0) {
        if (digitsI64(mant)) |v| return .{ .tag = .int, .end = i, .int = v };
    }
    const v = switch (scale) {
        .pow10 => |p| decimal(mant, exp + p),
        .mil => decimal(mant, exp) * 25.4e-6,
    };
    if (!std.math.isFinite(v)) return .{ .tag = .err, .end = i, .reason = "number out of range" };
    assert(v >= 0);
    return .{ .tag = .num, .end = i, .num = v };
}

/// A digits-only string as i64; null on overflow (Rust `str::parse::<i64>` of digits).
fn digitsI64(s: []const u8) ?i64 {
    assert(s.len > 0);
    var v: i64 = 0;
    for (s) |c| {
        assert(isDigit(c));
        const m = @mulWithOverflow(v, 10);
        if (m[1] != 0) return null;
        const a = @addWithOverflow(m[0], c - '0');
        if (a[1] != 0) return null;
        v = a[0];
    }
    return v;
}

/// Correctly rounded `mant × 10^exp`: the text `{mant}e{exp}` parsed as Rust does. Digits past
/// the 800th significant one only matter as a sticky nonzero digit (f64 ties need ≤ 768), so
/// the text fits a stack buffer.
fn decimal(mant: []const u8, exp: i64) f64 {
    assert(mant.len > 0);
    var buf: [832]u8 = undefined;
    var n: usize = 0;
    var e = exp;
    var dot = false;
    var sticky = false;
    for (mant) |c| {
        if (c == '.') {
            dot = true;
            continue;
        }
        if (dot) e -= 1;
        if (n == 0 and c == '0') continue;
        if (n < 800) {
            buf[n] = c;
            n += 1;
        } else {
            e += 1;
            sticky = sticky or c != '0';
        }
    }
    assert(n <= 800);
    if (n == 0) return 0.0;
    assert(buf[0] != '0'); // leading zeros were skipped
    if (sticky) {
        buf[n] = '1';
        n += 1;
        e -= 1;
    }
    // tidy: allow(swallowed-error) ≤ 21 bytes
    const tail = std.fmt.bufPrint(buf[n..], "e{d}", .{e}) catch unreachable;
    // tidy: allow(swallowed-error) digits+exponent
    return std.fmt.parseFloat(f64, buf[0 .. n + tail.len]) catch unreachable;
}

const bad_escape = "bad escape (allowed: \\\" \\\\ \\n \\t \\u{{…}})";

/// `"…"` at `start`, unescaped into `pool`.
fn string(
    gpa: std.mem.Allocator,
    src: []const u8,
    start: usize,
    pool: *std.ArrayList(u8),
    d: *Diag,
) expr.Error!Token {
    assert(src[start] == '"');
    const pool_start = pool.items.len;
    // Unescaping only shrinks: the literal fits in what is left of the source.
    try pool.ensureUnusedCapacity(gpa, src.len - start);
    var i = start + 1;
    const end = while (true) { // bounded: i advances every pass; the end of src returns
        if (i >= src.len) return d.fail(
            .X009,
            Span.init(start, src.len),
            "unterminated string",
            .{},
        );
        const at_ = i;
        const ch = unicode.decode(src, i);
        i += ch[1];
        switch (ch[0]) {
            '"' => break at_ + 1,
            '\\' => {
                const e = at(src, i);
                const esc: u21 = switch (e) {
                    '"' => '"',
                    '\\' => '\\',
                    'n' => '\n',
                    't' => '\t',
                    'u' => try unicodeEscape(src, at_, &i, d),
                    else => return d.fail(.X009, Span.init(at_, at_ + 1), bad_escape, .{}),
                };
                if (e != 'u') i += 1;
                appendCodepoint(pool, esc);
            },
            else => pool.appendSliceAssumeCapacity(src[at_..i]),
        }
        if (pool.items.len - pool_start > expr.max_str_bytes) {
            return d.fail(.X002, Span.init(start, at_), "string literal longer than 1 MiB", .{});
        }
    };
    const len = pool.items.len - pool_start;
    assert(len <= expr.max_str_bytes);
    assert(src[end - 1] == '"');
    assert(len <= end - start - 2);
    return .{
        .tag = .str,
        .span = Span.init(start, end),
        .str_start = @intCast(pool_start),
        .str_len = @intCast(len),
    };
}

fn appendCodepoint(pool: *std.ArrayList(u8), cp: u21) void {
    var b: [4]u8 = undefined;
    // tidy: allow(swallowed-error) a scalar value
    const n = std.unicode.utf8Encode(cp, &b) catch unreachable;
    assert(n <= pool.capacity - pool.items.len);
    pool.appendSliceAssumeCapacity(b[0..n]);
    assert(n >= 1);
}

/// `\u{X…}`: `bs` is the backslash offset, `i.*` the `u`; on success `i.*` is past the `}`.
fn unicodeEscape(src: []const u8, bs: usize, i: *usize, d: *Diag) expr.Error!u21 {
    assert(src[i.*] == 'u');
    var j = i.* + 1;
    if (at(src, j) != '{') return badU(src, bs, 2, d);
    j += 1;
    var v: u32 = 0;
    var k: usize = 0;
    while (k < 7) : (k += 1) {
        const c = if (j < src.len) unicode.decode(src, j) else .{ @as(u21, 0), @as(u3, 0) };
        if (j < src.len and c[0] == '}' and k > 0) {
            if (v > 0x10FFFF or (v >= 0xD800 and v <= 0xDFFF)) return badU(src, bs, k + 4, d);
            i.* = j + 1;
            return @intCast(v);
        }
        if (j < src.len and k < 6 and c[0] < 0x80 and std.ascii.isHex(@intCast(c[0]))) {
            // tidy: allow(swallowed-error) hex
            v = v * 16 + (std.fmt.charToDigit(@intCast(c[0]), 16) catch unreachable);
            j += c[1];
            continue;
        }
        return badU(src, bs, k + 3, d);
    }
    assert(k == 7);
    return badU(src, bs, 10, d);
}

fn badU(src: []const u8, bs: usize, len: usize, d: *Diag) expr.Error {
    assert(len >= 2);
    assert(bs < src.len);
    return d.fail(.X009, Span.init(bs, @min(bs + len, src.len)), "bad \\u{{…}} escape", .{});
}

test "numbers" {
    try std.testing.expectEqual(@as(i64, 42), number("42", 0).int);
    try std.testing.expectEqual(@as(f64, 2.5e-12), number("2.5p", 0).num);
    try std.testing.expectEqual(@as(f64, 1e20), number("99999999999999999999", 0).num);
    try std.testing.expectEqual(@as(f64, 0.5), number(".5", 0).num);
    try std.testing.expect(number("1kk", 0).tag == .err);
}
