//! PDF: one page per drawing, the embedded faces as CID fonts with their `ToUnicode` maps, streams
//! ASCII85-encoded so the file is 7-bit text.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const canvas = @import("../canvas/canvas.zig");
const look_mod = @import("look.zig");
const face = @import("face.zig");
const ops = @import("ops.zig");
const Look = look_mod.Look;
const Page = look_mod.Page;
const CanvasPrims = canvas.CanvasPrims;

/// One drawing to put on a page: its primitives and their world bounds.
pub const Drawing = struct { prims: *const CanvasPrims, bounds: [4]i32 };

/// ASCII85 (PDF `/ASCII85Decode`) of `bytes` with its `~>` end marker and a line break every
/// 80 characters.
pub fn ascii85(w: *Writer, bytes: []const u8) Writer.Error!void {
    assert(bytes.len < 1 << 31);
    var col: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) : (i += 4) { // bound: one word per pass
        const chunk = bytes[i..@min(i + 4, bytes.len)];
        var word = [4]u8{ 0, 0, 0, 0 };
        @memcpy(word[0..chunk.len], chunk);
        var v = std.mem.readInt(u32, &word, .big);
        if (chunk.len == 4 and v == 0) {
            try put(w, 'z', &col);
            continue;
        }
        var digits: [5]u8 = undefined;
        var k: usize = 5;
        while (k > 0) { // bound: five digits
            k -= 1;
            digits[k] = @intCast(v % 85 + '!');
            v /= 85;
        }
        for (digits[0 .. chunk.len + 1]) |d| try put(w, d, &col);
    }
    try w.writeAll("~>");
}

fn put(w: *Writer, c: u8, col: *usize) Writer.Error!void {
    try w.writeByte(c);
    col.* += 1;
    if (col.* == 80) {
        try w.writeByte('\n');
        col.* = 0;
    }
}

/// One PDF page per drawing, each fitted to `page`. Texts print in the embedded faces (each
/// a `Type0`/`CIDFontType2` font carrying the whole face as `FontFile2`, glyph ids as 2-byte
/// codes, a `ToUnicode` map); a character neither face has prints `.notdef`. Only faces that
/// print are embedded. Caller frees the bytes.
pub fn pdf(gpa: Allocator, pages: []const Drawing, look: Look, page: Page) Allocator.Error![]u8 {
    assert(pages.len > 0);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    build(arena.allocator(), &out.writer, pages, look, page) catch return error.OutOfMemory;
    const bytes = try out.toOwnedSlice();
    assert(std.mem.startsWith(u8, bytes, "%PDF-1.4\n"));
    assert(std.mem.endsWith(u8, bytes, "%%EOF\n"));
    return bytes;
}

/// The content stream of each page; the glyphs they print go to `used`.
fn contents(
    a: Allocator,
    pages: []const Drawing,
    look: Look,
    page: Page,
    used: *ops.Used,
) ![][]const u8 {
    const out = try a.alloc([]const u8, pages.len);
    for (pages, out) |d, *c| {
        assert(d.bounds[0] <= d.bounds[2]);
        assert(d.bounds[1] <= d.bounds[3]);
        var cw: Writer.Allocating = .init(a);
        const job: ops.Job = .{
            .prims = d.prims,
            .b = d.bounds,
            .look = look,
            .page = page.points(),
            .lang = .pdf,
        };
        try ops.pageOps(a, &cw.writer, job, used);
        c.* = cw.written();
    }
    return out;
}

fn build(a: Allocator, w: *Writer, pages: []const Drawing, look: Look, page: Page) !void {
    const size = page.points();
    var used: ops.Used = .{};
    const streams = try contents(a, pages, look, page, &used);
    // 1 catalog, 2 pages; (page, content) pairs from 3, then five objects per printing face.
    var next: usize = 3 + 2 * pages.len;
    var fonts: [face.COUNT]?usize = @splat(null);
    var res: Writer.Allocating = .init(a);
    for (&fonts, 0..) |*f, i| {
        if (used.maps[i].count() == 0) continue;
        f.* = next;
        try res.writer.print("/F{d} {d} 0 R ", .{ i + 1, next });
        next += 5;
    }
    const resources = if (res.written().len == 0)
        "<< >>"
    else
        try std.fmt.allocPrint(a, "<< /Font << {s}>> >>", .{res.written()});
    var objs: std.ArrayList([]const u8) = .empty;
    try objs.append(a, "<< /Type /Catalog /Pages 2 0 R >>");
    var kids: Writer.Allocating = .init(a);
    for (0..pages.len) |k| {
        try kids.writer.print("{s}{d} 0 R", .{ if (k == 0) "" else " ", 3 + 2 * k });
    }
    try objs.append(a, try std.fmt.allocPrint(
        a,
        "<< /Type /Pages /Kids [{s}] /Count {d} >>",
        .{ kids.written(), pages.len },
    ));
    for (streams, 0..) |content, k| {
        try objs.append(a, try std.fmt.allocPrint(
            a,
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {d} {d}] /Resources {s} " ++
                "/Contents {d} 0 R >>",
            .{ size[0], size[1], resources, 4 + 2 * k },
        ));
        try objs.append(a, try std.fmt.allocPrint(
            a,
            "<< /Length {d} >>\nstream\n{s}endstream",
            .{ content.len, content },
        ));
    }
    for (fonts, 0..) |first, f| {
        const at = first orelse continue;
        assert(objs.items.len + 1 == at);
        for (try fontObjects(a, at, @intCast(f), &used)) |o| try objs.append(a, o);
    }
    try finish(a, w, objs.items);
}

fn finish(a: Allocator, w: *Writer, objs: []const []const u8) !void {
    const offsets = try a.alloc(usize, objs.len);
    try w.writeAll("%PDF-1.4\n");
    for (objs, offsets, 1..) |body, *off, n| {
        off.* = w.buffered().len;
        try w.print("{d} 0 obj\n{s}\nendobj\n", .{ n, body });
    }
    const xref = w.buffered().len;
    try w.print("xref\n0 {d}\n0000000000 65535 f \n", .{objs.len + 1});
    for (offsets) |off| try w.print("{d:0>10} 00000 n \n", .{off});
    try w.print(
        "trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n",
        .{ objs.len + 1, xref },
    );
}

/// The `ToUnicode` CMap of the glyphs one face prints, so viewers extract and search text.
fn toUnicode(a: Allocator, all: []const ops.Row) ![]const u8 {
    assert(all.len > 0);
    var kept: std.ArrayList(ops.Row) = .empty;
    for (all) |r| if (r[0] != 0) try kept.append(a, r); // .notdef maps to nothing
    const rows = kept.items;
    var s: Writer.Allocating = .init(a);
    const w = &s.writer;
    try w.writeAll("/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n" ++
        "/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def\n" ++
        "/CMapName /Adobe-Identity-UCS def\n/CMapType 2 def\n" ++
        "1 begincodespacerange\n<0000> <FFFF>\nendcodespacerange\n");
    var shown: usize = 0;
    var from: usize = 0;
    while (from < rows.len) : (from += 100) { // bound: 100 entries per block (PDF 32000-1 9.10.3)
        const block = rows[from..@min(from + 100, rows.len)];
        try w.print("{d} beginbfchar\n", .{block.len});
        for (block) |r| {
            try w.print("<{X:0>4}> <", .{r[0]});
            const ch: u21 = @intCast(r[1].ch);
            if (ch >= 0x10000) { // a surrogate pair
                const hi: u16 = 0xD800 + @as(u16, @intCast((ch - 0x10000) >> 10));
                const lo: u16 = 0xDC00 + @as(u16, @intCast((ch - 0x10000) & 0x3FF));
                try w.print("{X:0>4}{X:0>4}", .{ hi, lo });
            } else try w.print("{X:0>4}", .{ch});
            try w.writeAll(">\n");
        }
        try w.writeAll("endbfchar\n");
        shown += block.len;
    }
    assert(shown == rows.len);
    try w.writeAll("endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n");
    return s.written();
}

/// The PDF objects of face `f` numbered from `first`: the `Type0` font (a page names it
/// `/F<f + 1>`), its `CIDFontType2` (the widths `W` of the glyphs it prints), the font
/// descriptor, the `FontFile2` stream (the whole face, ASCII85) and the `ToUnicode` CMap.
fn fontObjects(a: Allocator, first: usize, f: u8, used: *const ops.Used) ![5][]const u8 {
    const name = ops.FONT_NAMES[f];
    const info = face.info(f);
    const upem: u32 = info.upem;
    const em = struct {
        fn at(v: i16, up: u32) i64 {
            return @divTrunc(@as(i64, v) * 1000, up);
        }
    }.at;
    const rows = try used.sorted(a, f);
    assert(rows.len > 0);
    var w: Writer.Allocating = .init(a);
    for (rows, 0..) |r, i| {
        const width = (@as(u32, r[1].advance) * 1000 + upem / 2) / upem;
        try w.writer.print("{s}{d} [{d}]", .{ if (i == 0) "" else " ", r[0], width });
    }
    const font = face.bytes()[f];
    var data: Writer.Allocating = .init(a);
    try ascii85(&data.writer, font);
    const cmap = try toUnicode(a, rows);
    const b = info.bbox;
    const type0 = "<< /Type /Font /Subtype /Type0 /BaseFont /{s} /Encoding /Identity-H " ++
        "/DescendantFonts [{d} 0 R] /ToUnicode {d} 0 R >>";
    const cid = "<< /Type /Font /Subtype /CIDFontType2 /BaseFont /{s} " ++
        "/CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> " ++
        "/FontDescriptor {d} 0 R /CIDToGIDMap /Identity /W [{s}] >>";
    const descriptor = "<< /Type /FontDescriptor /FontName /{s} /Flags 32 " ++
        "/FontBBox [{d} {d} {d} {d}] /ItalicAngle 0 /Ascent {d} /Descent {d} /CapHeight {d} " ++
        "/StemV 80 /FontFile2 {d} 0 R >>";
    const file = "<< /Length {d} /Length1 {d} /Filter /ASCII85Decode >>\nstream\n{s}\nendstream";
    return .{
        try std.fmt.allocPrint(a, type0, .{ name, first + 1, first + 4 }),
        try std.fmt.allocPrint(a, cid, .{ name, first + 2, w.written() }),
        try std.fmt.allocPrint(a, descriptor, .{
            name,                   em(b[0], upem),            em(b[1], upem),
            em(b[2], upem),         em(b[3], upem),            em(info.ascent, upem),
            em(info.descent, upem), em(info.cap_height, upem), first + 3,
        }),
        try std.fmt.allocPrint(a, file, .{ data.written().len + 1, font.len, data.written() }),
        try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}endstream", .{ cmap.len, cmap }),
    };
}
