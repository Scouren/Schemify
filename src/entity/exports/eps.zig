//! EPS: one drawing, the embedded faces as Type 42 fonts (`sfnts` strings of at most `SFNTS_MAX`
//! bytes).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const canvas = @import("../canvas/canvas.zig");
const look_mod = @import("look.zig");
const face = @import("face.zig");
const fixed = @import("fixed.zig");
const ops = @import("ops.zig");
const Look = look_mod.Look;
const Page = look_mod.Page;
const CanvasPrims = canvas.CanvasPrims;

/// Longest `sfnts` string of a Type 42 font: PostScript strings hold at most 65535 bytes and
/// each must have an even length.
pub const SFNTS_MAX = 65_534;

/// The drawing as Encapsulated PostScript (Level 2), fitted into a `page`-sized bounding box.
/// Texts print in the embedded faces as Type 42 resources (only faces that print). Caller
/// frees the bytes.
pub fn eps(
    gpa: Allocator,
    prims: *const CanvasPrims,
    b: [4]i32,
    look: Look,
    page: Page,
) Allocator.Error![]u8 {
    assert(b[0] <= b[2]);
    assert(b[1] <= b[3]);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const job: ops.Job = .{
        .prims = prims,
        .b = b,
        .look = look,
        .page = page.points(),
        .lang = .ps,
    };
    build(arena.allocator(), &out.writer, job) catch return error.OutOfMemory;
    const bytes = try out.toOwnedSlice();
    assert(std.mem.startsWith(u8, bytes, "%!PS-Adobe-3.0 EPSF-3.0\n"));
    return bytes;
}

fn build(a: Allocator, w: *Writer, job: ops.Job) !void {
    var used: ops.Used = .{};
    var body: Writer.Allocating = .init(a);
    try ops.pageOps(a, &body.writer, job, &used);
    try w.print("%!PS-Adobe-3.0 EPSF-3.0\n%%BoundingBox: 0 0 {d} {d}\n" ++
        "%%Creator: Schemify\n%%LanguageLevel: 2\n%%EndComments\n", .{
        @as(i32, @intFromFloat(job.page[0])),
        @as(i32, @intFromFloat(job.page[1])),
    });
    for (0..face.COUNT) |f| {
        if (used.maps[f].count() != 0) try type42(a, w, @intCast(f), try used.sorted(a, f));
    }
    try w.print("gsave\n{s}grestore\nshowpage\n%%EOF\n", .{body.written()});
}

/// Face `f` as a PostScript Type 42 font resource named `FONT_NAMES[f]`: the TrueType file as
/// `sfnts` hex strings broken at table boundaries, `CharStrings` naming every glyph it prints
/// (`/g<id>`) for `glyphshow`.
fn type42(a: Allocator, w: *Writer, f: u8, rows: []const ops.Row) !void {
    assert(rows.len > 0);
    const name = ops.FONT_NAMES[f];
    const info = face.info(f);
    const u: f64 = @floatFromInt(info.upem);
    const bb = info.bbox;
    const box: [4]fixed.Fx = .{
        fixed.fx(@as(f64, @floatFromInt(bb[0])) / u, 4),
        fixed.fx(@as(f64, @floatFromInt(bb[1])) / u, 4),
        fixed.fx(@as(f64, @floatFromInt(bb[2])) / u, 4),
        fixed.fx(@as(f64, @floatFromInt(bb[3])) / u, 4),
    };
    try w.print("%%BeginResource: font {s}\n11 dict begin\n/FontName /{s} def\n" ++
        "/FontType 42 def\n/FontMatrix [1 0 0 1 0 0] def\n" ++
        "/FontBBox [{f} {f} {f} {f}] def\n/PaintType 0 def\n" ++
        "/Encoding 256 array 0 1 255 {{1 index exch /.notdef put}} for def\n" ++
        "/CharStrings {d} dict dup begin\n/.notdef 0 def\n", .{
        name, name, box[0], box[1], box[2], box[3], rows.len + 1,
    });
    for (rows) |r| if (r[0] != 0) try w.print("/g{d} {d} def\n", .{ r[0], r[0] });
    try w.writeAll("end def\n/sfnts [\n");
    try sfnts(a, w, face.bytes()[f]);
    try w.writeAll("] def\nFontName currentdict end definefont pop\n%%EndResource\n");
}

/// The face file as hex strings of at most `SFNTS_MAX` bytes, cut at table starts.
// ponytail: breaks at table boundaries only; split `glyf` at `loca` glyph boundaries if a UI
// face ever grows a table over 64 KB.
fn sfnts(a: Allocator, w: *Writer, font: []const u8) !void {
    const tables = std.mem.readInt(u16, font[4..6], .big);
    assert(tables > 0);
    assert(12 + 16 * @as(usize, tables) <= font.len);
    var cuts: std.ArrayList(usize) = .empty;
    for (0..tables) |i| {
        try cuts.append(a, std.mem.readInt(u32, font[12 + 16 * i + 8 ..][0..4], .big));
    }
    try cuts.append(a, font.len);
    std.mem.sort(usize, cuts.items, {}, std.sort.asc(usize));
    var uniq: std.ArrayList(usize) = .empty;
    for (cuts.items) |c| {
        if (uniq.items.len == 0 or uniq.items[uniq.items.len - 1] != c) try uniq.append(a, c);
    }
    var from: usize = 0;
    for (uniq.items, 0..) |cut, k| {
        // Extend the current string while the next cut still fits.
        if (k + 1 < uniq.items.len and uniq.items[k + 1] - from <= SFNTS_MAX) continue;
        assert(cut > from);
        assert(cut - from <= SFNTS_MAX);
        try hexString(w, font[from..cut]);
        from = cut;
    }
    assert(from == font.len);
}

fn hexString(w: *Writer, part: []const u8) Writer.Error!void {
    try w.writeByte('<');
    for (part, 0..) |byte, i| {
        if (i > 0 and i % 64 == 0) try w.writeByte('\n');
        try w.print("{X:0>2}", .{byte});
    }
    // An odd-length string ends in a pad byte the interpreter drops (Type 42).
    if (part.len % 2 != 0) try w.writeAll("00");
    try w.writeAll(">\n");
}
