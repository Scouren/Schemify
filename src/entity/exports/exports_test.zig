//! The tests (svg elements, stroke weight and dash, PDF pages and xref, PDF/EPS text in the
//! embedded faces, true arcs, page sizes, bounds) plus the face reader's fallback order and
//! `subset`. Each decodes the writer's own output with an independent reader written from the
//! format's definition.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const testing = std.testing;
const canvas = @import("../canvas/canvas.zig");
const ex = @import("exports.zig");
const ops = @import("ops.zig");
const eps_mod = @import("eps.zig");
const pdf_mod = @import("pdf.zig");

const gpa = testing.allocator;
const CanvasPrims = canvas.CanvasPrims;
const Look = ex.Look;

fn look() Look {
    return .{ .palette = canvas.Palette.xschemDark(), .color = true, .transparent = true };
}

fn line(p: *CanvasPrims, x0: i32, y0: i32, x1: i32, y1: i32, layer: u8) !void {
    try p.line(gpa, .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1, .layer = layer });
}

/// A text at `(0, y)` in layer 3, `size` tall and turned `rot` quarter turns.
const At = struct { y: i32 = 0, size: i32 = 5_000, rot: u8 = 0 };

fn text(p: *CanvasPrims, at: At, s: []const u8) !void {
    try p.text(gpa, .{ .x = 0, .y = at.y, .size = at.size, .layer = 3, .rot = at.rot }, s);
}

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

fn pdfOf(p: *const CanvasPrims, b: [4]i32, page: ex.Page) ![]u8 {
    return ex.pdf(gpa, &.{.{ .prims = p, .bounds = b }}, look(), page);
}

fn ascii85Alloc(bytes: []const u8) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(gpa);
    errdefer w.deinit();
    try pdf_mod.ascii85(&w.writer, bytes);
    return w.toOwnedSlice();
}

/// Reference ASCII85 decoder: whitespace ignored, `z` = four zero bytes, `~>` ends.
fn ascii85Decode(s: []const u8) ![]u8 {
    try testing.expect(std.mem.endsWith(u8, s, "~>"));
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var group: [5]u32 = undefined;
    var n: usize = 0;
    for (s[0 .. s.len - 2]) |c| {
        if (std.ascii.isWhitespace(c)) continue;
        if (c == 'z') {
            try testing.expectEqual(@as(usize, 0), n);
            try out.appendSlice(gpa, &.{ 0, 0, 0, 0 });
            continue;
        }
        group[n] = c - 33;
        n += 1;
        if (n == 5) {
            try out.appendSlice(gpa, &group4(group[0..5]));
            n = 0;
        }
    }
    if (n > 0) {
        const keep = n - 1;
        while (n < 5) : (n += 1) group[n] = 84;
        try out.appendSlice(gpa, group4(group[0..5])[0..keep]);
    }
    return out.toOwnedSlice(gpa);
}

fn group4(g: []const u32) [4]u8 {
    var v: u64 = 0;
    for (g) |d| v = v * 85 + d;
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, @truncate(v), .big);
    return b;
}

test "ascii85 round trips" {
    for (0..14) |n| {
        var bytes: [13]u8 = undefined;
        for (bytes[0..n], 0..) |*b, i| b.* = @truncate(i * 37 + 11);
        const enc = try ascii85Alloc(bytes[0..n]);
        defer gpa.free(enc);
        const dec = try ascii85Decode(enc);
        defer gpa.free(dec);
        try testing.expectEqualSlices(u8, bytes[0..n], dec);
    }
    const zeros = try ascii85Alloc(&.{ 0, 0, 0, 0, 0 });
    defer gpa.free(zeros);
    const dz = try ascii85Decode(zeros);
    defer gpa.free(dz);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0 }, dz);
    for (ex.face.bytes()) |font| {
        const enc = try ascii85Alloc(font);
        defer gpa.free(enc);
        const dec = try ascii85Decode(enc);
        defer gpa.free(dec);
        try testing.expectEqualSlices(u8, font, dec);
        var lines = std.mem.splitScalar(u8, enc, '\n');
        while (lines.next()) |l| try testing.expect(l.len <= 80);
    }
}

test "svg writes one element per primitive" {
    var p: CanvasPrims = .{};
    defer p.deinit(gpa);
    try line(&p, 0, 0, 10_000, 0, 1);
    try p.rect(gpa, .{ .x0 = 0, .y0 = 0, .x1 = 5_000, .y1 = 5_000, .layer = 4 });
    try p.arc(gpa, .{ .cx = 0, .cy = 0, .r = 3_000, .start = 0, .sweep = 360_000, .layer = 4 });
    try p.arc(gpa, .{ .cx = 0, .cy = 0, .r = 3_000, .start = 0, .sweep = 90_000, .layer = 4 });
    try p.poly(gpa, &.{ .{ 0, 0 }, .{ 1_000, 1_000 }, .{ 2_000, 0 } }, true, 4, .plain);
    try text(&p, .{ .size = 10_000 }, "a<b");
    const b = [4]i32{ 0, 0, 10_000, 10_000 };
    const s = try ex.svg(gpa, &p, b, look());
    defer gpa.free(s);
    try testing.expectEqual([5]usize{ 1, 1, 2, 1, 1 }, ex.svgCounts(s));
    try testing.expect(std.mem.indexOf(u8, s, "a&lt;b") != null);
    try testing.expect(std.mem.indexOf(u8, s, "viewBox=\"0 0 10 10\"") != null);
    // A true arc: one `A` from (3, 0) to (0, 3), small, clockwise on screen.
    try testing.expect(std.mem.indexOf(u8, s, "d=\"M 3 0 A 3 3 0 0 1 0 3\"") != null);
    const again = try ex.svg(gpa, &p, b, look());
    defer gpa.free(again);
    try testing.expectEqualStrings(s, again);
    var hidden = look();
    hidden.palette.color[1] &= ~@as(u32, 0xff);
    const h = try ex.svg(gpa, &p, b, hidden);
    defer gpa.free(h);
    try testing.expectEqual(@as(usize, 0), ex.svgCounts(h)[0]);
}

test "exports honour stroke weight and dash" {
    var p: CanvasPrims = .{};
    defer p.deinit(gpa);
    try line(&p, 0, 0, 10_000, 0, 1);
    const b = [4]i32{ 0, 0, 10_000, 10_000 };
    const plain = try ex.svg(gpa, &p, b, look());
    defer gpa.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "linecap") == null);
    try testing.expect(std.mem.indexOf(u8, plain, "dasharray") == null);
    const dashed: canvas.Line = .{
        .x0 = 0,
        .y0 = 5_000,
        .x1 = 10_000,
        .y1 = 5_000,
        .layer = 1,
        .style = .new(2, 3),
    };
    try p.line(gpa, dashed);
    const s = try ex.svg(gpa, &p, b, look());
    defer gpa.free(s);
    const w = look().palette.width[1];
    var buf: [96]u8 = undefined;
    const sw = try std.fmt.bufPrint(&buf, "stroke-width=\"{d}\"", .{w * 2.0});
    try testing.expect(std.mem.indexOf(u8, s, sw) != null);
    const da = try std.fmt.bufPrint(&buf, "stroke-dasharray=\"{d} {d}\"", .{ 6.0 * w, 6.0 * w });
    try testing.expect(std.mem.indexOf(u8, s, da) != null);
    try testing.expect(std.mem.indexOf(u8, s, "stroke-linecap=\"round\"") != null);
    // PDF: the dash is set for the dashed row only and reset after it.
    const doc = try ex.pdf(gpa, &.{.{ .prims = &p, .bounds = b }}, look(), .{});
    defer gpa.free(doc);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, doc, "] 0 d\n"));
}

/// The text of PDF object `n` (`n 0 obj` .. `endobj`).
fn object(pdf: []const u8, n: usize) ![]const u8 {
    var buf: [32]u8 = undefined;
    const key = try std.fmt.bufPrint(&buf, "\n{d} 0 obj\n", .{n});
    const at = (std.mem.indexOf(u8, pdf, key) orelse return error.NoObject) + 1;
    const end = std.mem.indexOf(u8, pdf[at..], "endobj") orelse return error.NoEnd;
    return pdf[at..][0..end];
}

/// The body of PDF object `n`'s stream.
fn streamOf(pdf: []const u8, n: usize) ![]const u8 {
    const o = try object(pdf, n);
    const s = (std.mem.indexOf(u8, o, "stream\n") orelse return error.NoStream) + "stream\n".len;
    const e = std.mem.indexOf(u8, o, "endstream") orelse return error.NoEnd;
    return o[s..e];
}

/// The object number after `key` (`/ToUnicode 9 0 R` gives 9).
fn reference(s: []const u8, key: []const u8) !usize {
    const at = (std.mem.indexOf(u8, s, key) orelse return error.NoKey) + key.len;
    var it = std.mem.tokenizeAny(u8, s[at..], " \n");
    return std.fmt.parseInt(usize, it.next().?, 10);
}

test "pdf has one page per drawing and a valid xref" {
    var p: CanvasPrims = .{};
    defer p.deinit(gpa);
    try line(&p, 0, 0, 10_000, 0, 1);
    try text(&p, .{}, "(x)");
    const doc = try ex.pdf(gpa, &.{
        .{ .prims = &p, .bounds = .{ 0, 0, 10_000, 10_000 } },
        .{ .prims = &p, .bounds = .{ 0, 0, 1, 1 } },
    }, look(), .{});
    defer gpa.free(doc);
    try testing.expect(std.mem.startsWith(u8, doc, "%PDF-1.4\n"));
    try testing.expect(std.mem.endsWith(u8, doc, "%%EOF\n"));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, doc, "/Type /Page "));
    try testing.expect(std.mem.indexOf(u8, doc, "/MediaBox [0 0 842 595]") != null);
    // The xref offsets point at the objects they name: 2 + 2 pages x 2 + 5 font objects.
    const xref = std.mem.lastIndexOf(u8, doc, "\nxref\n").? + 1;
    var rows = std.mem.splitScalar(u8, doc[xref..], '\n');
    for (0..3) |_| _ = rows.next();
    var n: usize = 0;
    while (rows.next()) |r| {
        if (!std.mem.endsWith(u8, r, " n ")) break;
        n += 1;
        const off = try std.fmt.parseInt(usize, r[0..10], 10);
        var buf: [32]u8 = undefined;
        const want = try std.fmt.bufPrint(&buf, "{d} 0 obj", .{n});
        try testing.expect(std.mem.startsWith(u8, doc[off..], want));
    }
    try testing.expectEqual(@as(usize, 11), n);
    // Negative space: no texts, no font.
    var bare: CanvasPrims = .{};
    defer bare.deinit(gpa);
    try line(&bare, 0, 0, 1_000, 0, 1);
    const t = try pdfOf(&bare, .{ 0, 0, 1_000, 1_000 }, .{});
    defer gpa.free(t);
    try testing.expect(!has(t, "/Font"));
    try testing.expect(!has(t, "FontFile2"));
}

/// The `ToUnicode` map of the page font `/F<k>`: glyph id to the first character, by scan.
fn fontMap(pdf: []const u8, k: usize, map: *std.AutoHashMap(u16, u32)) !bool {
    const fonts_at = std.mem.indexOf(u8, pdf, "/Font << ") orelse return false;
    const fonts = pdf[fonts_at..][0..std.mem.indexOf(u8, pdf[fonts_at..], ">>").?];
    var buf: [16]u8 = undefined;
    const key = try std.fmt.bufPrint(&buf, "/F{d} ", .{k});
    if (std.mem.indexOf(u8, fonts, key) == null) return false;
    const font = try object(pdf, try reference(fonts, key));
    const cmap = try streamOf(pdf, try reference(font, "/ToUnicode "));
    var lines = std.mem.splitScalar(u8, cmap, '\n');
    while (lines.next()) |l| {
        if (l.len == 0 or l[0] != '<' or std.mem.startsWith(u8, l, "<0000> <FFFF>")) continue;
        var it = std.mem.tokenizeScalar(u8, l, ' ');
        const g = it.next().?;
        const u = it.next().?;
        const gid = try std.fmt.parseInt(u16, g[1 .. g.len - 1], 16);
        const hi = try std.fmt.parseInt(u16, u[1..5], 16);
        const cp: u32 = if (u.len > 6) 0x10000 + ((@as(u32, hi) - 0xD800) << 10) +
            (try std.fmt.parseInt(u16, u[5..9], 16) - 0xDC00) else hi;
        try map.put(gid, cp);
    }
    return true;
}

test "pdf text uses the embedded faces" {
    var p: CanvasPrims = .{};
    defer p.deinit(gpa);
    const texts = [_][]const u8{ "R1 = 10 kΩ", "µA → ±5 °C", "(x) \\ y", "ΔV ≤ 3" };
    for (texts, 0..) |t, k| {
        try text(&p, .{ .y = @as(i32, @intCast(k)) * 10_000, .rot = @intCast(k % 4) }, t);
    }
    try text(&p, .{ .y = 50_000 }, "漢");
    const b = [4]i32{ 0, 0, 50_000, 60_000 };
    const doc = try ex.pdf(gpa, &.{.{ .prims = &p, .bounds = b }}, look(), .{});
    defer gpa.free(doc);
    var m1 = std.AutoHashMap(u16, u32).init(gpa);
    defer m1.deinit();
    var m2 = std.AutoHashMap(u16, u32).init(gpa);
    defer m2.deinit();
    try testing.expect(try fontMap(doc, 1, &m1));
    try testing.expect(try fontMap(doc, 2, &m2));
    const maps = [2]*std.AutoHashMap(u16, u32){ &m1, &m2 };
    // Every `BT .. ET` text decodes back through the maps of each run's font.
    var lines = std.mem.splitScalar(u8, doc, '\n');
    var shown: std.ArrayList([]u8) = .empty;
    defer {
        for (shown.items) |s| gpa.free(s);
        shown.deinit(gpa);
    }
    while (lines.next()) |l| {
        if (!std.mem.startsWith(u8, l, "BT ")) continue;
        var out: std.ArrayList(u8) = .empty;
        var font: usize = 0;
        var toks = std.mem.tokenizeScalar(u8, l, ' ');
        while (toks.next()) |tok| {
            if (std.mem.startsWith(u8, tok, "/F")) {
                font = try std.fmt.parseInt(usize, tok[2..], 10);
            } else if (tok[0] == '<' and tok[tok.len - 1] == '>' and tok.len > 2) {
                var i: usize = 1;
                while (i + 4 <= tok.len - 1) : (i += 4) {
                    const id = try std.fmt.parseInt(u16, tok[i..][0..4], 16);
                    var enc: [4]u8 = undefined;
                    const cp = maps[font - 1].get(id) orelse 0xFFFD;
                    const n = try std.unicode.utf8Encode(@intCast(cp), &enc);
                    try out.appendSlice(gpa, enc[0..n]);
                }
            }
        }
        try shown.append(gpa, try out.toOwnedSlice(gpa));
    }
    try testing.expectEqual(@as(usize, 5), shown.items.len);
    for (texts, shown.items[0..4]) |want, got| try testing.expectEqualStrings(want, got);
    try testing.expectEqualStrings("\u{fffd}", shown.items[4]);
    // Both faces embedded, byte for byte.
    var found: usize = 0;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, doc, at, "/FontFile2 ")) |i| : (at = i + 1) {
        const data = try streamOf(doc, try reference(doc[i..], "/FontFile2 "));
        const dec = try ascii85Decode(std.mem.trimEnd(u8, data, "\n"));
        defer gpa.free(dec);
        const faces = ex.face.bytes();
        try testing.expect(std.mem.eql(u8, dec, faces[0]) or std.mem.eql(u8, dec, faces[1]));
        found += 1;
    }
    try testing.expectEqual(@as(usize, 2), found);
    try testing.expect(std.mem.indexOf(u8, doc, "Helvetica") == null);
    // Negative space: an ASCII-only drawing embeds Noto Sans alone.
    var ascii: CanvasPrims = .{};
    defer ascii.deinit(gpa);
    try text(&ascii, .{}, "R1 10k");
    const one = try ex.pdf(gpa, &.{.{ .prims = &ascii, .bounds = b }}, look(), .{});
    defer gpa.free(one);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, one, "/FontFile2 "));
    try testing.expect(has(one, "/F1 "));
    try testing.expect(!has(one, "/F2 "));
}

/// The decoded `sfnts` of every Type 42 font in `s`, checking the string rules on the way.
fn sfntsOf(s: []const u8, out: *std.ArrayList([]u8)) !void {
    var rest = s;
    while (std.mem.indexOf(u8, rest, "/sfnts [\n")) |i| {
        const at = i + "/sfnts [\n".len;
        const end = std.mem.indexOf(u8, rest[at..], "] def").? + at;
        var bytes: std.ArrayList(u8) = .empty;
        var parts = std.mem.splitScalar(u8, rest[at..end], '>');
        while (parts.next()) |part| {
            const lt = std.mem.indexOfScalar(u8, part, '<') orelse continue;
            var hex: std.ArrayList(u8) = .empty;
            defer hex.deinit(gpa);
            for (part[lt + 1 ..]) |c| if (!std.ascii.isWhitespace(c)) try hex.append(gpa, c);
            try testing.expect(hex.items.len % 4 == 0 and hex.items.len / 2 <= eps_mod.SFNTS_MAX);
            var k: usize = 0;
            while (k < hex.items.len) : (k += 2) {
                try bytes.append(gpa, try std.fmt.parseInt(u8, hex.items[k..][0..2], 16));
            }
        }
        try out.append(gpa, try bytes.toOwnedSlice(gpa));
        rest = rest[end..];
    }
}

test "eps has a bounding box, paths and a type 42 font" {
    var p: CanvasPrims = .{};
    defer p.deinit(gpa);
    try p.poly(gpa, &.{ .{ 0, 0 }, .{ 1_000, 0 }, .{ 1_000, 1_000 } }, false, 4, .plain);
    const b = [4]i32{ 0, 0, 1_000, 1_000 };
    const e = try ex.eps(gpa, &p, b, look(), .{});
    defer gpa.free(e);
    const head = "%!PS-Adobe-3.0 EPSF-3.0\n%%BoundingBox: 0 0 842 595\n";
    try testing.expect(std.mem.startsWith(u8, e, head));
    try testing.expect(has(e, "lineto"));
    try testing.expect(has(e, "stroke"));
    try testing.expect(std.mem.indexOf(u8, e, "FontType 42") == null);
    try text(&p, .{ .size = 500 }, "Ω1");
    const page: ex.Page = .{ .paper = 3, .portrait = true };
    const e2 = try ex.eps(gpa, &p, b, look(), page);
    defer gpa.free(e2);
    try testing.expect(std.mem.indexOf(u8, e2, "%%BoundingBox: 0 0 612 792\n") != null);
    var fonts: std.ArrayList([]u8) = .empty;
    defer {
        for (fonts.items) |f| gpa.free(f);
        fonts.deinit(gpa);
    }
    try sfntsOf(e2, &fonts);
    try testing.expectEqual(@as(usize, 1), fonts.items.len);
    try testing.expectEqualSlices(u8, ex.face.bytes()[0], fonts.items[0]);
    try text(&p, .{ .y = 500, .size = 500 }, "→");
    const e3 = try ex.eps(gpa, &p, b, look(), page);
    defer gpa.free(e3);
    var both: std.ArrayList([]u8) = .empty;
    defer {
        for (both.items) |f| gpa.free(f);
        both.deinit(gpa);
    }
    try sfntsOf(e3, &both);
    try testing.expectEqual(@as(usize, 2), both.items.len);
    try testing.expectEqualSlices(u8, ex.face.bytes()[1], both.items[1]);
    // Every glyph shown is named in its face's CharStrings and selected before it shows.
    var gl: std.ArrayList(ex.face.Glyph) = .empty;
    defer gl.deinit(gpa);
    try ex.face.glyphs(gpa, "Ω1→", &gl);
    try testing.expectEqual(@as(u8, 1), gl.items[2].face);
    for (gl.items) |g| {
        var buf: [48]u8 = undefined;
        try testing.expect(has(e3, try std.fmt.bufPrint(&buf, "/g{d} {d} def", .{ g.id, g.id })));
        try testing.expect(has(e3, try std.fmt.bufPrint(&buf, "/g{d} glyphshow", .{g.id})));
    }
    try testing.expect(std.mem.indexOf(u8, e3, "/SchemifyUI-KaTeXMain findfont") != null);
    try testing.expect(std.mem.indexOf(u8, e3, "Helvetica") == null);
}

test "arcs are beziers on the circle" {
    const r = 100_000;
    const cases = [_]struct { i64, i64, usize }{
        .{ 0, 90_000, 1 }, .{ 30_000, 100_000, 2 }, .{ 0, 360_000, 4 }, .{ 45_000, -270_000, 3 },
    };
    for (cases) |c| {
        var buf: [13][2]i32 = undefined;
        const pts = ops.arcBeziers(&buf, 1_000, -2_000, r, c[0], c[1]);
        try testing.expectEqual(1 + 3 * c[2], pts.len);
        const p0 = ex.look.arcPoint(1_000, -2_000, r, c[0]);
        const p1 = ex.look.arcPoint(1_000, -2_000, r, c[0] + c[1]);
        try testing.expectEqual([2]i32{ @intCast(p0[0]), @intCast(p0[1]) }, pts[0]);
        try testing.expectEqual([2]i32{ @intCast(p1[0]), @intCast(p1[1]) }, pts[pts.len - 1]);
        var s: usize = 0;
        while (s + 3 < pts.len) : (s += 3) {
            const q = pts[s..][0..4];
            const mid = struct {
                fn at(v: [4][2]i32, k: usize) f64 {
                    const f = struct {
                        fn x(i: [2]i32, kk: usize) f64 {
                            return @floatFromInt(i[kk]);
                        }
                    }.x;
                    const a = 0.125 * (f(v[0], k) + f(v[3], k));
                    return a + 0.375 * (f(v[1], k) + f(v[2], k));
                }
            };
            const dx = mid.at(q.*, 0) - 1_000.0;
            const dy = mid.at(q.*, 1) + 2_000.0;
            try testing.expect(@abs(@sqrt(dx * dx + dy * dy) - r) < r * 3e-4);
        }
    }
    var p: CanvasPrims = .{};
    defer p.deinit(gpa);
    try p.arc(gpa, .{ .cx = 0, .cy = 0, .r = 3_000, .start = 0, .sweep = 90_000, .layer = 4 });
    const b = [4]i32{ -3_000, -3_000, 3_000, 3_000 };
    const doc = try ex.pdf(gpa, &.{.{ .prims = &p, .bounds = b }}, look(), .{});
    defer gpa.free(doc);
    const content = try streamOf(doc, 4);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, content, " c "));
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, content, " l "));
    const e = try ex.eps(gpa, &p, b, look(), .{});
    defer gpa.free(e);
    try testing.expect(std.mem.indexOf(u8, e, " 0.000 -90.000 arcn ") != null);
}

test "page sizes and media boxes" {
    for (0..ex.PAPER.len) |paper| for ([_]bool{ false, true }) |portrait| {
        const w, const h = (ex.Page{ .paper = @intCast(paper), .portrait = portrait }).points();
        try testing.expectEqual(portrait, w < h);
    };
    var p: CanvasPrims = .{};
    defer p.deinit(gpa);
    try line(&p, 0, 0, 1_000, 0, 1);
    const doc = try pdfOf(&p, .{ 0, 0, 1_000, 1_000 }, .{ .paper = 1, .portrait = true });
    defer gpa.free(doc);
    try testing.expect(std.mem.indexOf(u8, doc, "/MediaBox [0 0 842 1191]") != null);
}

test "bounds cover every primitive" {
    var p: CanvasPrims = .{};
    defer p.deinit(gpa);
    try testing.expectEqual(@as(?[4]i32, null), ex.bounds(&p));
    try line(&p, -5, 2, 7, 3, 1);
    try p.arc(gpa, .{ .cx = 100, .cy = 100, .r = 10, .start = 0, .sweep = 360_000, .layer = 1 });
    try testing.expectEqual(@as(?[4]i32, .{ -5, 2, 110, 110 }), ex.bounds(&p));
    try testing.expectEqual([4]i32{ -2, -2, 3, 3 }, ex.padded(.{ 0, 0, 1, 1 }, 2));
}

test "glyphs follow the UI fallback order" {
    for (0..2) |f| {
        const info = ex.face.info(@intCast(f));
        try testing.expect(info.ascent > 0 and info.descent < 0 and info.bbox[0] < info.bbox[2]);
    }
    var g: std.ArrayList(ex.face.Glyph) = .empty;
    defer g.deinit(gpa);
    try ex.face.glyphs(gpa, "AΩµ→≤漢", &g);
    try testing.expectEqual(@as(usize, 6), g.items.len);
    const faces = [_]u8{ 0, 0, 0, 1, 1, 0 };
    for (g.items, faces) |x, f| try testing.expectEqual(f, x.face);
    for (g.items[0..5]) |x| {
        try testing.expect(x.id > 0 and x.advance > 0);
        try testing.expect(x.id < ex.face.info(x.face).glyphs);
    }
    try testing.expectEqual(@as(u16, 0), g.items[5].id);
}

test "subset keeps the primitives of the kept objects" {
    var p: CanvasPrims = .{};
    defer p.deinit(gpa);
    try line(&p, 0, 0, 1, 1, 1);
    try line(&p, 2, 2, 3, 3, 1);
    try p.rect(gpa, .{ .x0 = 0, .y0 = 0, .x1 = 4, .y1 = 4, .layer = 4 });
    try p.poly(gpa, &.{ .{ 0, 0 }, .{ 1, 1 } }, false, 4, .plain);
    try text(&p, .{ .size = 1_000 }, "keep");
    try text(&p, .{ .size = 1_000 }, "drop");
    const none = [_]u32{};
    const owner = [6][]const u32{ &.{ 0, 1 }, &.{0}, &none, &.{1}, &none, &.{ 0, 1 } };
    var out = try ex.subset(gpa, &p, owner, &.{ true, false });
    defer out.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), out.lines.len);
    try testing.expectEqual(@as(usize, 1), out.rects.len);
    try testing.expectEqual(@as(usize, 0), out.polylines.chains.len);
    try testing.expectEqualStrings("keep", out.texts.text.items);
}
