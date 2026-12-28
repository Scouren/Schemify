//! Facts of an extracted SPICE netlist: its cards and the capacitor cards' per-terminal values.
//! Includes are never followed.
//!
//! Lines: `*` comments, `+` continues, `$` and `;` start an inline comment. Whitespace is
//! Rust's (Unicode White_Space); the text is valid UTF-8 (the caller decodes lossily).
//! Bounded: at most `CARDS_MAX` cards are read.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per run or report, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const text = @import("../../entity/text/text.zig");
const expr = @import("../../entity/expr/expr.zig");

/// Cards one netlist may hold before the reader stops.
pub const CARDS_MAX: usize = 1 << 20;

/// The capacitor cards of a netlist.
pub const Caps = struct {
    coupling: u32 = 0,
    ground: u32 = 0,
    coupling_f: f64 = 0,
    ground_f: f64 = 0,
};

/// One card: its words.
const Card = []const []const u8;

/// The words of `s`, split on Rust whitespace, appended to `out`.
fn splitWords(
    a: Allocator,
    s: []const u8,
    out: *std.ArrayList([]const u8),
) Allocator.Error!void {
    assert(s.len <= std.math.maxInt(u32));
    var i: usize = 0;
    // Bounded by s.len: each pass advances.
    while (i < s.len) {
        while (i < s.len and isWs(s, i)) i += text.unicode.decode(s, i)[1];
        const start = i;
        while (i < s.len and !isWs(s, i)) i += text.unicode.decode(s, i)[1];
        if (i > start) try out.append(a, s[start..i]);
    }
    assert(i == s.len);
}

/// The words of `s` (Rust `split_whitespace`), in `a`.
pub fn words(a: Allocator, s: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try splitWords(a, s, &out);
    return out.items;
}

fn isWs(s: []const u8, i: usize) bool {
    if (s[i] < 0x80) return std.ascii.isWhitespace(s[i]) or s[i] == 0x0b or s[i] == 0x0c;
    return text.unicode.isWhitespace(text.unicode.decode(s, i)[0]);
}

/// The cards of `t`: continuations joined, comments dropped, split into words.
fn cards(a: Allocator, t: []const u8) Allocator.Error![]const Card {
    assert(t.len <= std.math.maxInt(u32));
    // One flat word list: a continuation extends the last card, which ends the list.
    var flat: std.ArrayList([]const u8) = .empty;
    var starts: std.ArrayList(usize) = .empty;
    var it = text.lines.lines(t);
    while (it.next()) |raw| {
        const cut = std.mem.indexOfAny(u8, raw, "$;") orelse raw.len;
        const line = text.unicode.trim(raw[0..cut]);
        if (line.len == 0 or line[0] == '*') continue;
        if (line[0] == '+') {
            if (starts.items.len > 0) try splitWords(a, line[1..], &flat);
        } else if (starts.items.len < CARDS_MAX) {
            try starts.append(a, flat.items.len);
            try splitWords(a, line, &flat);
        } else break;
    }
    const res = try a.alloc(Card, starts.items.len);
    for (res, starts.items, 0..) |*r, s0, i| {
        const s1 = if (i + 1 < starts.items.len) starts.items[i + 1] else flat.items.len;
        r.* = flat.items[s0..s1];
    }
    assert(res.len <= CARDS_MAX);
    return res;
}

/// Whether `net` is a ground node: `0`, `gnd`, a substrate (`sub`, `vsub`, `substrate`),
/// with or without trailing `!`s, ASCII case insensitive.
pub fn isGround(net: []const u8) bool {
    assert(net.len > 0);
    const n = std.mem.trimEnd(u8, net, "!");
    assert(n.len <= net.len);
    for ([_][]const u8{ "0", "gnd", "sub", "vsub", "substrate" }) |g| {
        if (std.ascii.eqlIgnoreCase(n, g)) return true;
    }
    return false;
}

/// Whether card `w` is a capacitor with its value (`C…` and at least four words).
fn isCap(w: Card) bool {
    return w.len >= 4 and std.ascii.toLower(w[0][0]) == 'c';
}

/// A capacitor card's value: the first of `w[3..]` `parseNum` takes after leading `c=` or
/// `C=`, else 0.
fn capValue(w: Card) f64 {
    assert(w[0].len > 0);
    assert(w.len >= 4);
    for (w[3..]) |v0| {
        var v = v0;
        while (std.mem.startsWith(u8, v, "c=")) v = v[2..];
        while (std.mem.startsWith(u8, v, "C=")) v = v[2..];
        switch (expr.num_text.parseNum(v)) {
            .ok => |x| return x,
            .err => {},
        }
    }
    return 0;
}

/// One terminal of a capacitor card that is not ground, with the card's value (farads).
pub const CapTerm = struct { net: []const u8, value: f64 };

/// A capacitor card: its two nodes and its value (farads).
pub const CapPair = struct { a: []const u8, b: []const u8, value: f64 };

/// Every capacitor card of `t`, appended to `out`.
pub fn capPairs(a: Allocator, t: []const u8, out: *std.ArrayList(CapPair)) Allocator.Error!void {
    assert(t.len <= std.math.maxInt(u32));
    for (try cards(a, t)) |w| {
        if (isCap(w)) try out.append(a, .{ .a = w[1], .b = w[2], .value = capValue(w) });
    }
    assert(out.items.len <= CARDS_MAX);
}

/// Each capacitor card's terminals that are not ground, appended to `out`.
pub fn capCards(a: Allocator, t: []const u8, out: *std.ArrayList(CapTerm)) Allocator.Error!void {
    assert(t.len <= std.math.maxInt(u32));
    const before = out.items.len;
    for (try cards(a, t)) |w| {
        if (!isCap(w)) continue;
        const v = capValue(w);
        for (w[1..3]) |n| if (!isGround(n)) try out.append(a, .{ .net = n, .value = v });
    }
    assert(out.items.len - before <= 2 * CARDS_MAX);
}
