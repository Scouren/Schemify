//! The markdown unit's tests: the tests with the same inputs, plus the buffer limits and the link
//! style this port adds.

const std = @import("std");
const t = std.testing;
const md = @import("markdown.zig");
const Block = md.Block;

fn parse(src: []const u8, out: []Block) []Block {
    return md.blocks(src, out);
}

fn joined(b: Block, buf: []u8) []const u8 {
    return md.join(b, buf);
}

test "blocks cover the subset" {
    const src = "# Sizing\n\nThe input pair sets $g_m$.\nSecond line.\n\n- one\n  more\n" ++
        "  - nested\n2. two\n\n```spice\n.op\n```\n\n$$\ng_m = \\frac{2 I_D}{V_{ov}}\n$$\n\n" ++
        "| a | b |\n|---|:-:|\n| 1 | 2 |\n\n> note\n\n---\n";
    var out: [16]Block = undefined;
    var buf: [256]u8 = undefined;
    const b = parse(src, &out);
    try t.expectEqual(@as(usize, 10), b.len);
    try t.expectEqual(md.Kind.heading, b[0].kind);
    try t.expectEqual(@as(u8, 1), b[0].level);
    try t.expectEqualStrings("Sizing", b[0].body);
    try t.expectEqual(md.Kind.para, b[1].kind);
    try t.expectEqualStrings("The input pair sets $g_m$. Second line.", joined(b[1], &buf));
    try t.expectEqual(md.Kind.item, b[2].kind);
    try t.expectEqual(@as(u8, 0), b[2].level);
    try t.expectEqualStrings("", b[2].head);
    try t.expectEqualStrings("one more", joined(b[2], &buf));
    try t.expectEqual(@as(u8, 1), b[3].level);
    try t.expectEqualStrings("nested", joined(b[3], &buf));
    try t.expectEqualStrings("2", b[4].head);
    try t.expectEqual(md.Kind.code, b[5].kind);
    try t.expectEqualStrings("spice", b[5].head);
    try t.expectEqualStrings(".op", b[5].body);
    try t.expectEqual(md.Kind.math, b[6].kind);
    try t.expectEqualStrings("g_m = \\frac{2 I_D}{V_{ov}}", b[6].body);
    try t.expectEqual(md.Kind.table, b[7].kind);
    try t.expectEqual(@as(u8, 1), b[7].level);
    var rows: [8][]const u8 = undefined;
    const r = md.tableRows(b[7], &rows);
    try t.expectEqual(@as(usize, 2), r.len);
    var cells: [md.COLUMNS_MAX][]const u8 = undefined;
    const head = md.cells(r[0], &cells);
    try t.expectEqual(@as(usize, 2), head.len);
    try t.expectEqualStrings("b", head[1]);
    try t.expectEqualStrings("2", md.cells(r[1], &cells)[1]);
    try t.expectEqual(md.Kind.quote, b[8].kind);
    try t.expectEqualStrings("note", joined(b[8], &buf));
    try t.expectEqual(md.Kind.rule, b[9].kind);
    // Negative space: nothing but text is a paragraph; empty input has no blocks.
    const p = parse("#nospace", &out);
    try t.expectEqual(md.Kind.para, p[0].kind);
    try t.expectEqual(@as(usize, 0), parse("\n\n  \n", &out).len);
}

test "inlines style and anchor math" {
    var text: [256]u8 = undefined;
    var spans: [32]md.Span = undefined;
    var s: md.Sink = .{ .text = &text, .spans = &spans };
    md.inlines("**gm** is *large* for `W` at $g_m$; $\\bad$ stays, gm_id_in too, " ++
        "\\*x\\* and [doc](u)", &.{}, &s);
    try t.expectEqualStrings(
        "gm is large for W at gₘ; $\\bad$ stays, gm_id_in too, *x* and doc",
        s.written(),
    );
    const st = s.styled();
    try t.expectEqual(md.Span{ .start = 0, .end = 2, .style = md.BOLD }, st[0]);
    try t.expectEqual(md.Span{ .start = 6, .end = 11, .style = md.ITALIC }, st[1]);
    try t.expectEqual(md.Span{ .start = 16, .end = 17, .style = md.CODE }, st[2]);
    const math_it = md.ITALIC | md.MATH;
    try t.expectEqual(md.Span{ .start = 21, .end = 22, .style = math_it }, st[3]); // g
    const doc = std.mem.indexOf(u8, s.written(), "doc").?;
    try t.expectEqual(md.LINK, st[st.len - 1].style);
    try t.expectEqual(@as(u32, @intCast(doc)), st[st.len - 1].start);
    // Prices stay literal: the closer is followed by a digit.
    s = .{ .text = &text, .spans = &spans };
    md.inlines("from $5 to $10", &.{}, &s);
    try t.expectEqualStrings("from $5 to $10", s.written());
    try t.expectEqual(@as(u32, 0), s.n);
}

test "links nest emphasis and notes number" {
    var text: [256]u8 = undefined;
    var spans: [32]md.Span = undefined;
    var s: md.Sink = .{ .text = &text, .spans = &spans };
    const src = "see [**bold** _it_ link](u) and[^b] then[^a], [^zz] ![fig](f.png)";
    md.inlines(src, &.{ "a", "b" }, &s);
    try t.expectEqualStrings("see bold it link and² then¹, [^zz] fig", s.written());
    const st = s.styled();
    try t.expectEqual(md.Span{ .start = 4, .end = 8, .style = md.BOLD | md.LINK }, st[0]);
    try t.expectEqual(md.Span{ .start = 8, .end = 9, .style = md.LINK }, st[1]);
    try t.expectEqual(md.Span{ .start = 9, .end = 11, .style = md.ITALIC | md.LINK }, st[2]);
    try t.expectEqual(md.Span{ .start = 11, .end = 16, .style = md.LINK }, st[3]);
    try t.expectEqual(@as(usize, 4), st.len);
    // The address of the link a place of the text is in.
    for ([_]struct { u32, []const u8 }{ .{ 3, "" }, .{ 4, "u" }, .{ 15, "u" }, .{ 16, "" } }) |x| {
        s = .{ .text = &text, .spans = &spans, .probe = x[0] };
        md.inlines(src, &.{ "a", "b" }, &s);
        try t.expectEqualStrings(x[1], s.target);
    }
    s = .{ .text = &text, .spans = &spans, .probe = 0 };
    md.inlines("[all](https://a.b/c)", &.{}, &s);
    try t.expectEqualStrings("https://a.b/c", s.target);
    // Negative space: `[x]` without a target and an unclosed `[` are literal.
    s = .{ .text = &text, .spans = &spans };
    md.inlines("[x] and [y", &.{}, &s);
    try t.expectEqualStrings("[x] and [y", s.written());
    var out: [8]Block = undefined;
    var buf: [128]u8 = undefined;
    const b = parse("Text[^n].\n\n[^n]: The note,\n  continued.\n![plot](img/a.png)\n", &out);
    try t.expectEqual(@as(usize, 3), b.len);
    try t.expectEqualStrings("Text[^n].", joined(b[0], &buf));
    try t.expectEqual(md.Kind.note, b[1].kind);
    try t.expectEqualStrings("n", b[1].head);
    try t.expectEqualStrings("The note, continued.", joined(b[1], &buf));
    try t.expectEqual(md.Kind.image, b[2].kind);
    try t.expectEqualStrings("plot", b[2].head);
    try t.expectEqualStrings("img/a.png", b[2].body);
    var labels: [4][]const u8 = undefined;
    try t.expectEqualStrings("n", md.noteLabels(b, &labels)[0]);
    try t.expectEqual(md.Kind.para, parse("![a](b) and text", &out)[0].kind);
    try t.expectEqual(md.Kind.para, parse("[^a b]: x", &out)[0].kind);
}

test "quotes, fences without a close, one-line display math, headings" {
    var out: [8]Block = undefined;
    var buf: [128]u8 = undefined;
    const b = parse("> a\n> b\n\n~~~\nx\n  y\n", &out);
    try t.expectEqualStrings("a b", joined(b[0], &buf));
    try t.expectEqualStrings("x\n  y", b[1].body);
    const m = parse("$$ x^2 $$\n### Title ##\n####### seven", &out);
    try t.expectEqual(md.Kind.math, m[0].kind);
    try t.expectEqualStrings("x^2", m[0].body);
    try t.expectEqual(@as(u8, 3), m[1].level);
    try t.expectEqualStrings("Title", m[1].body);
    try t.expectEqual(md.Kind.para, m[2].kind);
    // A table without a separator row has no header.
    const tb = parse("| a | b |\n| c | d |", &out);
    try t.expectEqual(@as(u8, 0), tb[0].level);
    var rows: [4][]const u8 = undefined;
    try t.expectEqual(@as(usize, 2), md.tableRows(tb[0], &rows).len);
}

test "buffers cut, never overflow" {
    var out: [2]Block = undefined;
    try t.expectEqual(@as(usize, 2), parse("a\n\nb\n\nc\n\nd", &out).len);
    var text: [5]u8 = undefined;
    var spans: [1]md.Span = undefined;
    var s: md.Sink = .{ .text = &text, .spans = &spans };
    md.inlines("**a** *b* c", &.{}, &s);
    try t.expect(s.full); // the second style had no room: the rest is dropped
    try t.expectEqual(@as(u32, 1), s.n);
    try t.expectEqualStrings("a b", s.written());
    // A cut never splits a character: "abc " plus half of μ is not written.
    s = .{ .text = &text, .spans = &spans };
    md.inlines("abc μ", &.{}, &s);
    try t.expect(s.full);
    try t.expectEqualStrings("abc ", s.written());
}

test "fuzz-ish: random bytes never crash and keep spans ordered" {
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    const alphabet = "#*_`$[]()!|>-+ 1.\\^{}\n\tab";
    var src: [200]u8 = undefined;
    var out: [64]Block = undefined;
    var text: [512]u8 = undefined;
    var join_buf: [512]u8 = undefined;
    var spans: [64]md.Span = undefined;
    for (0..2000) |_| {
        for (&src) |*c| c.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        for (parse(&src, &out)) |b| {
            if (b.kind == .code or b.kind == .table or b.kind == .math) continue;
            if (b.kind == .rule or b.kind == .image) continue;
            var s: md.Sink = .{ .text = &text, .spans = &spans };
            md.inlines(joined(b, &join_buf), &.{}, &s);
            var end: u32 = 0;
            for (s.styled()) |sp| {
                try t.expect(sp.start >= end and sp.end > sp.start and sp.end <= s.len);
                end = sp.end;
            }
        }
    }
}

/// Lines as `Lines` documents them: split at `\n`, a trailing `\r` dropped (even with no `\n`
/// after it, unlike Rust's `str::lines`), no empty line after the last `\n`.
fn rustLines(a: std.mem.Allocator, src: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |piece| {
        if (it.peek() == null and piece.len == 0) break; // after the last `\n`, or empty
        const cr = piece.len > 0 and piece[piece.len - 1] == '\r';
        try out.append(a, piece[0 .. piece.len - @intFromBool(cr)]);
    }
    return out.items;
}

test "Lines splits at newlines, drops a trailing CR, and peek is next without advancing" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(11);
    const r = prng.random();
    const alphabet = "ab\n\n\r \t";
    var src: [24]u8 = undefined;
    for (0..2000) |_| {
        const s = src[0..r.uintLessThan(usize, src.len + 1)];
        for (s) |*c| c.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        var l: md.Lines = .{ .src = s };
        for (try rustLines(a, s)) |want| {
            try t.expectEqualStrings(want, l.peek().?);
            try t.expectEqualStrings(want, l.next().?);
        }
        try t.expectEqual(null, l.peek());
        try t.expectEqual(null, l.next());
    }
}

test "Lines stops after LINES_MAX lines" {
    const src = try t.allocator.alloc(u8, 2 * (md.LINES_MAX + 3));
    defer t.allocator.free(src);
    for (0..src.len / 2) |i| @memcpy(src[2 * i ..][0..2], "x\n");
    var l: md.Lines = .{ .src = src };
    var n: usize = 0;
    while (l.next()) |line| : (n += 1) try t.expectEqualStrings("x", line);
    try t.expectEqual(md.LINES_MAX, n);
    try t.expectEqual(null, l.peek());
}
