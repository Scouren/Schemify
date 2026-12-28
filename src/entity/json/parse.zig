//! The JSON decoder (RFC 8259): one text into a `Tree`. Iterative: open containers live on a fixed
//! stack of `DEPTH_MAX` frames, so input depth never reaches the call stack. Children wait on a
//! scratch list until their bracket closes, then move to `kids` as one run.
//!
//! Error offsets and One addition: the text must be UTF-8, else `not_utf8` at 0. Cost: O(text)
//! time; the tree takes O(text) memory. Never asserts on input.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const tree = @import("tree.zig");
const Tree = tree.Tree;
const Node = tree.Node;

/// Deepest nesting of arrays and objects: a value at depth ≥ 64 is refused.
pub const DEPTH_MAX = 64;

/// What went wrong; `text` is the message.
pub const What = enum(u8) {
    trailing,
    too_deep,
    literal,
    value,
    comma_bracket,
    member_name,
    colon,
    comma_brace,
    digit,
    digit_after_dot,
    exponent,
    range,
    escape,
    control,
    unterminated,
    hex4,
    surrogate,
    not_utf8,

    pub fn text(w: What) []const u8 {
        assert(@backingInt(w) <= @backingInt(What.not_utf8));
        const t: []const u8 = switch (w) {
            .trailing => "trailing characters",
            .too_deep => "nested too deep",
            .literal => "unknown literal",
            .value => "expected a value",
            .comma_bracket => "expected `,` or `]`",
            .member_name => "expected a member name",
            .colon => "expected `:`",
            .comma_brace => "expected `,` or `}`",
            .digit => "expected a digit",
            .digit_after_dot => "expected a digit after `.`",
            .exponent => "expected an exponent",
            .range => "number out of range",
            .escape => "unknown escape",
            .control => "control character in a string",
            .unterminated => "unterminated string",
            .hex4 => "`\\u` needs four hex digits",
            .surrogate => "lone surrogate",
            .not_utf8 => "the text is not UTF-8",
        };
        assert(t.len > 0);
        return t;
    }
};

/// Why a text is not JSON: the byte offset and what was expected there.
pub const Error = struct { at: u32, what: What };

/// The root node, or the first error.
pub const Result = union(enum) { ok: Node, err: Error };

const Frame = struct { tag: tree.Tag, start: u32 };

const P = struct {
    s: []const u8,
    at: u32,
    t: *Tree,
    gpa: Allocator,

    fn fail(p: *const P, what: What) Result {
        assert(p.at <= p.s.len);
        assert(p.s.len < std.math.maxInt(u32));
        assert(p.at <= p.s.len);
        return .{ .err = .{ .at = p.at, .what = what } };
    }

    fn peek(p: *const P) ?u8 {
        assert(p.at <= p.s.len);
        assert(p.s.len < std.math.maxInt(u32));
        return if (p.at < p.s.len) p.s[p.at] else null;
    }

    fn ws(p: *P) void {
        assert(p.s.len < std.math.maxInt(u32));
        assert(p.at <= p.s.len);
        var i = p.at;
        while (i < p.s.len) : (i += 1) {
            switch (p.s[i]) {
                ' ', '\t', '\n', '\r' => {},
                else => break,
            }
        }
        assert(i <= p.s.len);
        p.at = i;
    }

    fn eat(p: *P, c: u8) bool {
        assert(p.at <= p.s.len);
        assert(c >= ' ');
        const hit = p.peek() == c;
        p.at += @intFromBool(hit);
        return hit;
    }

    fn digits(p: *P) u32 {
        assert(p.s.len < std.math.maxInt(u32));
        assert(p.at <= p.s.len);
        const start = p.at;
        var i = start;
        while (i < p.s.len and std.ascii.isDigit(p.s[i])) i += 1;
        assert(i >= start);
        p.at = i;
        return i - start;
    }
};

/// Decodes one JSON text (surrounding whitespace allowed) into `t`. Nodes appended before an
/// error stay in `t`; reset it to drop them. Errors are input faults, never asserts.
pub fn parse(t: *Tree, gpa: Allocator, text: []const u8) Allocator.Error!Result {
    assert(t.nums.items.len <= t.rows.len);
    if (text.len > std.math.maxInt(u32) - 1) return .{ .err = .{ .at = 0, .what = .range } };
    if (!std.unicode.utf8ValidateSlice(text)) return .{ .err = .{ .at = 0, .what = .not_utf8 } };
    var p: P = .{ .s = text, .at = 0, .t = t, .gpa = gpa };
    var pending: std.ArrayList(Node) = .empty;
    defer pending.deinit(gpa);
    p.ws();
    const r = try values(&p, &pending);
    const root = switch (r) {
        .ok => |n| n,
        .err => return r,
    };
    p.ws();
    if (p.at != text.len) return p.fail(.trailing);
    assert(pending.items.len == 0);
    return .{ .ok = root };
}

/// The value loop: parse one value; inside a container, take the separator and go again;
/// a closing bracket turns the frame into a node, which is the next value of its parent.
// tidy: allow-fn(member-accumulator) the cursor steps one token per pass; it aliases no input
fn values(p: *P, pending: *std.ArrayList(Node)) Allocator.Error!Result {
    assert(p.at <= p.s.len);
    assert(pending.items.len == 0);
    var stack: [DEPTH_MAX]Frame = undefined;
    var depth: u32 = 0;
    // Each pass consumes at least one byte or returns: bounded by the text.
    while (true) {
        assert(depth <= DEPTH_MAX);
        if (depth >= DEPTH_MAX) return p.fail(.too_deep);
        var node: Node = undefined;
        switch (p.peek() orelse 0) {
            '[', '{' => |c| {
                const tag: tree.Tag = if (c == '[') .arr else .obj;
                p.at += 1;
                stack[depth] = .{ .tag = tag, .start = @intCast(pending.items.len) };
                depth += 1;
                p.ws();
                if (!p.eat(if (tag == .arr) ']' else '}')) {
                    if (tag == .obj) if (try key(p, pending)) |e| return e;
                    continue;
                }
                depth -= 1;
                node = try close(p, pending, stack[depth]);
            },
            else => switch (try scalar(p)) {
                .ok => |n| node = n,
                .err => |e| return .{ .err = e },
            },
        }
        // Bounded by the depth: each pass closes one frame or leaves the loop.
        while (true) {
            if (depth == 0) return .{ .ok = node };
            try pending.append(p.gpa, node);
            p.ws();
            const top = stack[depth - 1];
            const closing: u8 = if (top.tag == .arr) ']' else '}';
            if (p.eat(closing)) {
                depth -= 1;
                node = try close(p, pending, top);
                continue;
            }
            if (!p.eat(',')) return p.fail(if (top.tag == .arr) .comma_bracket else .comma_brace);
            p.ws();
            if (top.tag == .obj) if (try key(p, pending)) |e| return e;
            break;
        }
    }
}

/// A member name and its `:`; the name's node waits on `pending` before its value.
fn key(p: *P, pending: *std.ArrayList(Node)) Allocator.Error!?Result {
    assert(p.at <= p.s.len);
    assert(pending.items.len <= p.t.rows.len);
    p.ws();
    if (p.peek() != '"') return p.fail(.member_name);
    const k = switch (try string(p)) {
        .ok => |n| n,
        .err => |e| return .{ .err = e },
    };
    try pending.append(p.gpa, k);
    p.ws();
    if (!p.eat(':')) return p.fail(.colon);
    p.ws();
    return null;
}

fn close(p: *P, pending: *std.ArrayList(Node), f: Frame) Allocator.Error!Node {
    assert(f.start <= pending.items.len);
    const run = pending.items[f.start..];
    assert(f.tag == .arr or run.len % 2 == 0);
    const at: u32 = @intCast(p.t.kids.items.len);
    try p.t.kids.appendSlice(p.gpa, run);
    pending.shrinkRetainingCapacity(f.start);
    return p.t.containerAt(p.gpa, f.tag, at);
}

fn scalar(p: *P) Allocator.Error!Result {
    assert(p.at <= p.s.len);
    assert(p.s.len < std.math.maxInt(u32));
    assert(p.at <= p.s.len);
    const c = p.peek() orelse return p.fail(.value);
    return switch (c) {
        'n' => literal(p, "null"),
        't' => literal(p, "true"),
        'f' => literal(p, "false"),
        '"' => string(p),
        '-', '0'...'9' => number(p),
        else => p.fail(.value),
    };
}

fn literal(p: *P, word: []const u8) Allocator.Error!Result {
    assert(p.s[p.at] == word[0]);
    assert(p.at < p.s.len);
    assert(word.len >= 4);
    if (!std.mem.startsWith(u8, p.s[p.at..], word)) return p.fail(.literal);
    p.at += @intCast(word.len);
    const n = switch (word[0]) {
        'n' => try p.t.nullValue(p.gpa),
        't' => try p.t.boolean(p.gpa, true),
        else => try p.t.boolean(p.gpa, false),
    };
    return .{ .ok = n };
}

fn number(p: *P) Allocator.Error!Result {
    assert(p.s[p.at] == '-' or std.ascii.isDigit(p.s[p.at]));
    assert(p.at < p.s.len);
    const start = p.at;
    _ = p.eat('-');
    switch (p.peek() orelse 0) {
        '0' => p.at += 1,
        '1'...'9' => _ = p.digits(),
        else => return p.fail(.digit),
    }
    if (p.eat('.') and p.digits() == 0) return p.fail(.digit_after_dot);
    if (p.eat('e') or p.eat('E')) {
        if (!p.eat('+')) _ = p.eat('-');
        if (p.digits() == 0) return p.fail(.exponent);
    }
    assert(p.at > start);
    const x = std.fmt.parseFloat(f64, p.s[start..p.at]) catch std.math.inf(f64);
    if (!std.math.isFinite(x)) return .{ .err = .{ .at = start, .what = .range } };
    return .{ .ok = try p.t.num(p.gpa, x) };
}

// tidy: allow-fn(member-accumulator) the cursor steps one token per pass; it aliases no input
fn string(p: *P) Allocator.Error!Result {
    assert(p.s[p.at] == '"');
    assert(p.at < p.s.len);
    assert(p.s[p.at] == '"');
    p.at += 1;
    const t = p.t;
    const at: u32 = @intCast(t.bytes.items.len);
    // Each pass consumes at least one byte or returns: bounded by the text.
    while (true) {
        const run = p.at;
        var i = run;
        while (i < p.s.len) : (i += 1) {
            const c = p.s[i];
            if (c == '"' or c == '\\' or c < 0x20) break;
        }
        p.at = i;
        try t.bytes.appendSlice(p.gpa, p.s[run..i]);
        const c = p.peek() orelse return p.fail(.unterminated);
        if (c == '"') {
            p.at += 1;
            return .{ .ok = try t.strAt(p.gpa, at) };
        }
        if (c != '\\') return p.fail(.control);
        p.at += 1;
        const e: u8 = switch (p.peek() orelse 0) {
            '"' => '"',
            '\\' => '\\',
            '/' => '/',
            'b' => 0x08,
            'f' => 0x0c,
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'u' => {
                p.at += 1;
                switch (unicode(p)) {
                    .ok => |cp| {
                        var buf: [4]u8 = undefined;
                        // tidy: allow(swallowed-error) `unicode` yields only scalar values
                        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
                        try t.bytes.appendSlice(p.gpa, buf[0..n]);
                    },
                    .err => |er| return .{ .err = er },
                }
                continue;
            },
            else => return p.fail(.escape),
        };
        p.at += 1;
        try t.bytes.append(p.gpa, e);
    }
}

const Code = union(enum) { ok: u21, err: Error };

fn hex4(p: *P) ?u16 {
    assert(p.s.len < std.math.maxInt(u32));
    assert(p.at <= p.s.len);
    if (p.s.len - p.at < 4) return null;
    const h = p.s[p.at..][0..4];
    var v: u16 = 0;
    for (h) |c| {
        const d: u16 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return null,
        };
        v = (v << 4) | d;
    }
    p.at += 4;
    assert(p.at <= p.s.len);
    return v;
}

/// The code point of a `\u` escape (its `\u` consumed), joining a surrogate pair.
fn unicode(p: *P) Code {
    assert(p.at >= 2);
    assert(p.at <= p.s.len);
    const hi = hex4(p) orelse return .{ .err = .{ .at = p.at, .what = .hex4 } };
    const lone: Code = .{ .err = .{ .at = p.at, .what = .surrogate } };
    if (hi >= 0xdc00 and hi < 0xe000) return lone;
    if (hi < 0xd800 or hi >= 0xdc00) return .{ .ok = hi };
    if (!(p.eat('\\') and p.eat('u'))) return .{ .err = .{ .at = p.at, .what = .surrogate } };
    const lo = hex4(p) orelse return .{ .err = .{ .at = p.at, .what = .hex4 } };
    if (lo < 0xdc00 or lo >= 0xe000) return .{ .err = .{ .at = p.at, .what = .surrogate } };
    const cp: u21 = 0x10000 + ((@as(u21, hi) - 0xd800) << 10) + (lo - 0xdc00);
    assert(cp <= 0x10ffff);
    return .{ .ok = cp };
}
