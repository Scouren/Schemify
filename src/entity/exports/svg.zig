//! SVG: one element per primitive in canvas draw order, coordinates as exact milli-unit decimals,
//! arcs as `A` commands, texts escaped. Also `counts`, the element census tests read back.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const canvas = @import("../canvas/canvas.zig");
const fmt = @import("../format/format.zig");
const look_mod = @import("look.zig");
const Look = look_mod.Look;
const LineStyle = canvas.LineStyle;
const CanvasPrims = canvas.CanvasPrims;

/// A coordinate as its shortest decimal (clamped to `i32`).
const Units = struct {
    m: i64,

    /// Prints the coordinate (`{f}`).
    pub fn format(un_: Units, w: *Writer) Writer.Error!void {
        var buf: [12]u8 = undefined;
        const clamped = std.math.clamp(un_.m, std.math.minInt(i32), std.math.maxInt(i32));
        try w.writeAll(fmt.formatCoord(@intCast(clamped), &buf));
    }
};

fn un(m: i64) Units {
    return .{ .m = m };
}

/// Stroke attributes in user units: the palette's pixels at one pixel per xschem unit times
/// the row's weight; a styled row also gets round caps and joins, and its dashes.
const Stroke = struct {
    look: Look,
    layer: u8,
    style: LineStyle,

    /// Prints the attributes (`{f}`).
    pub fn format(s: Stroke, w: *Writer) Writer.Error!void {
        const wd = @max(s.look.palette.width[s.layer % canvas.LAYERS], 0.1);
        try w.print("stroke-width=\"{d}\"", .{wd * @as(f32, @floatFromInt(s.style.weight()))});
        if (s.style != LineStyle.plain) {
            try w.writeAll(" stroke-linecap=\"round\" stroke-linejoin=\"round\"");
        }
        if (s.style.dash() > 0) {
            const d = 2.0 * @as(f32, @floatFromInt(s.style.dash())) * wd;
            try w.print(" stroke-dasharray=\"{d} {d}\"", .{ d, d });
        }
    }
};

/// The drawing `prims` inside world bounds `b` as an SVG document in xschem units (one user
/// unit = one xschem unit). One element per primitive, in canvas draw order (lines, rects,
/// arcs, polylines, polygons, texts), hidden layers left out. Caller frees the bytes.
pub fn svg(gpa: Allocator, prims: *const CanvasPrims, b: [4]i32, look: Look) Allocator.Error![]u8 {
    assert(b[0] <= b[2]);
    assert(b[1] <= b[3]);
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    write(&out.writer, prims, b, look) catch return error.OutOfMemory;
    const bytes = try out.toOwnedSlice();
    assert(std.mem.startsWith(u8, bytes, "<svg "));
    return bytes;
}

fn write(w: *Writer, prims: *const CanvasPrims, b: [4]i32, look: Look) Writer.Error!void {
    assert(prims.len() <= 6 * CanvasPrims.CAPACITY);
    const wd = un(@max(@as(i64, b[2]) - b[0], 1));
    const ht = un(@max(@as(i64, b[3]) - b[1], 1));
    try w.print("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"{f} {f} {f} {f}\" " ++
        "width=\"{f}\" height=\"{f}\">\n", .{ un(b[0]), un(b[1]), wd, ht, wd, ht });
    if (!look.transparent) try w.print("<rect id=\"background\" x=\"{f}\" y=\"{f}\" " ++
        "width=\"{f}\" height=\"{f}\" fill=\"#{x:0>6}\"/>\n", .{
        un(b[0]), un(b[1]), wd, ht, look.background(),
    });
    try lines(w, prims, look);
    try rects(w, prims, look);
    try arcs(w, prims, look);
    try polys(w, prims, look);
    try texts(w, prims, look);
    try w.writeAll("</svg>\n");
}

fn lines(w: *Writer, prims: *const CanvasPrims, look: Look) Writer.Error!void {
    const l = prims.lines.slice();
    for (0..l.len) |i| {
        const r = l.get(i);
        const c = look.rgb(r.layer) orelse continue;
        const stroke: Stroke = .{ .look = look, .layer = r.layer, .style = r.style };
        try w.print("<line x1=\"{f}\" y1=\"{f}\" x2=\"{f}\" y2=\"{f}\" " ++
            "stroke=\"#{x:0>6}\" {f}/>\n", .{ un(r.x0), un(r.y0), un(r.x1), un(r.y1), c, stroke });
    }
}

/// The `fill` attribute value: the layer colour when the layer or style fills, else `none`.
const Fill = struct {
    on: bool,
    c: u32,

    /// Prints the value (`{f}`).
    pub fn format(f: Fill, w: *Writer) Writer.Error!void {
        if (f.on) try w.print("#{x:0>6}", .{f.c}) else try w.writeAll("none");
    }
};

fn fillOf(look: Look, layer: u8, style: LineStyle, c: u32) Fill {
    return .{ .on = look.filled(layer) or style.fills(), .c = c };
}

fn rects(w: *Writer, prims: *const CanvasPrims, look: Look) Writer.Error!void {
    const r = prims.rects.slice();
    for (0..r.len) |i| {
        const row = r.get(i);
        const c = look.rgb(row.layer) orelse continue;
        const x0, const x1 = .{ @min(row.x0, row.x1), @max(row.x0, row.x1) };
        const y0, const y1 = .{ @min(row.y0, row.y1), @max(row.y0, row.y1) };
        const fill = fillOf(look, row.layer, row.style, c);
        const stroke: Stroke = .{ .look = look, .layer = row.layer, .style = row.style };
        try w.print("<rect x=\"{f}\" y=\"{f}\" width=\"{f}\" height=\"{f}\" fill=\"{f}\" " ++
            "stroke=\"#{x:0>6}\" {f}/>\n", .{
            un(x0), un(y0), un(@as(i64, x1) - x0), un(@as(i64, y1) - y0), fill, c, stroke,
        });
    }
}

fn arcs(w: *Writer, prims: *const CanvasPrims, look: Look) Writer.Error!void {
    assert(prims.arcs.len <= CanvasPrims.CAPACITY);
    const a = prims.arcs.slice();
    for (0..a.len) |i| {
        const row = a.get(i);
        const c = look.rgb(row.layer) orelse continue;
        const stroke: Stroke = .{ .look = look, .layer = row.layer, .style = row.style };
        const sweep: i64 = row.sweep;
        if (@abs(sweep) >= 360_000) {
            const fill = fillOf(look, row.layer, row.style, c);
            try w.print("<circle cx=\"{f}\" cy=\"{f}\" r=\"{f}\" fill=\"{f}\" " ++
                "stroke=\"#{x:0>6}\" {f}/>\n", .{
                un(row.cx), un(row.cy), un(row.r), fill, c, stroke,
            });
            continue;
        }
        const p0 = look_mod.arcPoint(row.cx, row.cy, row.r, row.start);
        const p1 = look_mod.arcPoint(row.cx, row.cy, row.r, @as(i64, row.start) + sweep);
        const large = @intFromBool(@abs(sweep) > 180_000);
        try w.print("<path d=\"M {f} {f} A {f} {f} 0 {d} {d} {f} {f}\" fill=\"none\" " ++
            "stroke=\"#{x:0>6}\" {f}/>\n", .{
            un(p0[0]),               un(p0[1]), un(row.r), un(row.r), large,
            @intFromBool(sweep > 0), un(p1[0]), un(p1[1]), c,         stroke,
        });
    }
}

fn polys(w: *Writer, prims: *const CanvasPrims, look: Look) Writer.Error!void {
    assert(prims.polylines.chains.len <= CanvasPrims.CAPACITY);
    const sets = [_]struct { *const canvas.Polys, bool }{
        .{ &prims.polylines, false },
        .{ &prims.polygons, true },
    };
    for (sets) |set| {
        const p = set[0];
        var start: u32 = 0;
        for (0..p.chains.len) |k| {
            const ch = p.chains.get(k);
            defer start = ch.end;
            const c = look.rgb(ch.layer) orelse continue;
            const closed = set[1];
            const fill = fillOf(look, ch.layer, if (closed) ch.style else .plain, c);
            const shown: Fill = .{ .on = closed and fill.on, .c = c };
            try w.print("<{s} points=\"", .{if (closed) "polygon" else "polyline"});
            for (start..ch.end) |j| {
                const pt = p.points.get(j);
                try w.print("{f},{f}{s}", .{ un(pt.x), un(pt.y), if (j + 1 < ch.end) " " else "" });
            }
            const stroke: Stroke = .{ .look = look, .layer = ch.layer, .style = ch.style };
            try w.print("\" fill=\"{f}\" stroke=\"#{x:0>6}\" {f}/>\n", .{ shown, c, stroke });
        }
    }
}

fn texts(w: *Writer, prims: *const CanvasPrims, look: Look) Writer.Error!void {
    assert(prims.texts.labels.len <= CanvasPrims.CAPACITY);
    const t = prims.texts.labels.slice();
    var start: u32 = 0;
    for (0..t.len) |i| {
        const lab = t.get(i);
        defer start = lab.end;
        const c = look.rgb(lab.layer) orelse continue;
        try w.print("<text x=\"{f}\" y=\"{f}\" font-size=\"{f}\" font-family=\"sans-serif\" " ++
            "dominant-baseline=\"hanging\" fill=\"#{x:0>6}\"", .{
            un(lab.x), un(lab.y), un(lab.size), c,
        });
        if (lab.rot != 0) try w.print(" transform=\"rotate({d} {f} {f})\"", .{
            @as(u32, lab.rot) * 90, un(lab.x), un(lab.y),
        });
        try w.writeAll(">");
        try escape(w, prims.texts.text.items[start..lab.end]);
        try w.writeAll("</text>\n");
    }
}

/// XML text of `s`: markup characters escaped, control characters a space, a byte that is
/// not UTF-8 U+FFFD.
pub fn escape(w: *Writer, s: []const u8) Writer.Error!void {
    assert(s.len < 1 << 31);
    var i: usize = 0;
    while (i < s.len) { // bound: advances at least one byte per pass
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        const fits = n > 0 and i + n <= s.len;
        const c: ?u21 = if (fits) std.unicode.utf8Decode(s[i..][0..n]) catch null else null;
        i += if (c != null) n else 1;
        switch (c orelse 0xFFFD) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll("&quot;"),
            0...31, 127...159 => try w.writeByte(' '),
            else => |ch| try w.print("{u}", .{ch}),
        }
    }
}

/// Primitive count per SVG element kind written by `svg`: lines, rects, circles + arc paths,
/// polylines + polygons, texts.
pub fn counts(text: []const u8) [5]usize {
    assert(text.len < 1 << 31);
    const tags = [_][]const []const u8{
        &.{"<line "},
        &.{"<rect x="},
        &.{ "<circle ", "<path " },
        &.{ "<polyline ", "<polygon " },
        &.{"<text "},
    };
    var out: [5]usize = undefined;
    for (tags, 0..) |alts, i| {
        out[i] = 0;
        for (alts) |tag| out[i] += std.mem.count(u8, text, tag);
    }
    return out;
}
