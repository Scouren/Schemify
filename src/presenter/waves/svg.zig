//! A waves dock as an SVG picture: the same lines, curves and labels the window draws, in the same
//! colours, for a report. Pure: a built dock in, text out; the only error is the writer's.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const dock = @import("dock.zig");

/// Writes built dock `d` of `size` px in the colours of `look`.
pub fn write(w: *Writer, d: *const dock.Dock, look: dock.Look, size: [2]f32) Writer.Error!void {
    assert(d.ready);
    const x, const y = size;
    try w.print("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 {d} {d}\" " ++
        "width=\"{d}\" height=\"{d}\" font-family=\"sans-serif\" font-size=\"{d}\">\n" ++
        "<rect width=\"100%\" height=\"100%\" {f}/>\n", .{
        x, y, x, y, dock.TEXT_PX, paint("fill", look.background),
    });
    for (d.segs.items) |s| {
        const c = switch (s.kind) {
            .grid => look.grid,
            .frame => look.frame,
            .cursor => look.cursor,
        };
        try w.print("<path d=\"M{d:.1} {d:.1}L{d:.1} {d:.1}\" {f}/>\n", .{
            s.a[0], s.a[1], s.b[0], s.b[1], paint("stroke", c),
        });
    }
    for (d.lines.items) |l| {
        try w.writeAll("<path d=\"");
        var move = true;
        for (d.verts.items[l.first..][0..l.n]) |v| {
            const gap = !std.math.isFinite(v[0]) or !std.math.isFinite(v[1]);
            if (!gap) try w.print("{s}{d:.1} {d:.1}", .{ if (move) "M" else "L", v[0], v[1] });
            move = gap;
        }
        try w.print("\" fill=\"none\" stroke-width=\"1.5\" {f}/>\n", .{
            paint("stroke", look.trace[l.lane]),
        });
    }
    for (d.labels.items) |l| {
        const c = switch (l.role) {
            .tick, .axis => look.text,
            .cursor => look.cursor,
            .name, .readout => look.trace[l.lane],
        };
        try w.print("<text x=\"{d:.1}\" y=\"{d:.1}\" xml:space=\"preserve\" {f}>", .{
            l.at[0], l.at[1] + dock.TEXT_PX * 0.8, paint("fill", c),
        });
        for (d.str(l)) |c1| switch (c1) {
            '<' => try w.writeAll("&lt;"),
            '&' => try w.writeAll("&amp;"),
            0...0x1f => {},
            else => try w.writeByte(c1),
        };
        try w.writeAll("</text>\n");
    }
    try w.writeAll("</svg>\n");
}

/// Attribute `what` with colour `rgba` (rgba8).
fn paint(what: []const u8, rgba: u32) Paint {
    return .{ .what = what, .rgba = rgba };
}

const Paint = struct {
    what: []const u8,
    rgba: u32,

    pub fn format(p: Paint, w: *Writer) Writer.Error!void {
        try w.print("{s}=\"#{x:0>6}\"", .{ p.what, p.rgba >> 8 });
        const a: f32 = @floatFromInt(p.rgba & 0xff);
        if (a < 255) try w.print(" {s}-opacity=\"{d:.2}\"", .{ p.what, a / 255 });
    }
};

test "a picture has a curve per lane and its names, markup escaped" {
    const t = std.testing;
    const wave = @import("../../entity/wave/wave.zig");
    const raw = "Title: t\nDate: d\nPlotname: Transient Analysis\nFlags: real\n" ++
        "No. Variables: 2\nNo. Points: 2\nVariables:\n\t0\ttime\ttime\n" ++
        "\t1\tv(a<b)\tvoltage\nValues:\n 0\t0.0\n\t0.0\n 1\t1.0\n\t1.0\n";
    var diag: wave.Diag = .init(t.allocator);
    var plots = try wave.parseRaw(t.allocator, raw, &diag);
    defer wave.freePlots(t.allocator, &plots);
    var d: dock.Dock = .{};
    defer d.deinit(t.allocator);
    const size = [2]f32{ 600, 200 };
    try d.build(t.allocator, .{ .plot = &plots.items[0], .shown = &.{}, .size = size });
    var out: Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try write(&out.writer, &d, .{}, size);
    const s = out.written();
    try t.expect(std.mem.indexOf(u8, s, ">v(a&lt;b)</text>") != null);
    try t.expectEqual(1, std.mem.count(u8, s, "fill=\"none\""));
    try t.expect(std.mem.indexOf(u8, s, "nan") == null);
    try t.expect(std.mem.endsWith(u8, s, "</svg>\n"));
}
