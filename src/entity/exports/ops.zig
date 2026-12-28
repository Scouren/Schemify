//! The page content PDF and EPS share: the drawing fitted to the page, then every primitive kind as
//! path operators in PDF or PostScript spelling, texts in the embedded faces with the glyphs each
//! used. Output is a byte-exact port: fixed decimals, arc points rounded to milli-units before
//! printing.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const canvas = @import("../canvas/canvas.zig");
const look_mod = @import("look.zig");
const face = @import("face.zig");
const fixed = @import("fixed.zig");
const fx = fixed.fx;
const Look = look_mod.Look;
const LineStyle = canvas.LineStyle;
const CanvasPrims = canvas.CanvasPrims;

/// PostScript names of the embedded faces (Type 42 resources, PDF `BaseFont`s); a PDF page
/// names face `f` `/F<f + 1>`.
pub const FONT_NAMES = [face.COUNT][]const u8{ "SchemifyUI-NotoSans", "SchemifyUI-KaTeXMain" };

/// Which page-description language a page is written in. Same geometry, two spellings.
pub const Lang = enum { pdf, ps };

/// What one glyph of a face prints: its advance and the first character that used it.
const Used1 = struct { advance: u16, ch: u32 };

/// One glyph a face prints: its id, and what it prints.
pub const Row = struct { u16, Used1 };

/// The glyphs the texts of a document print, per face; a face with none is not embedded.
pub const Used = struct {
    maps: [face.COUNT]std.AutoHashMapUnmanaged(u16, Used1) = @splat(.empty),

    /// Frees the tables.
    pub fn deinit(u: *Used, gpa: Allocator) void {
        for (&u.maps) |*m| m.deinit(gpa);
    }

    /// The glyph ids of `f` in ascending order with what they print (caller frees).
    pub fn sorted(u: *const Used, gpa: Allocator, f: usize) Allocator.Error![]Row {
        assert(f < face.COUNT);
        const rows = try gpa.alloc(Row, u.maps[f].count());
        var it = u.maps[f].iterator();
        var i: usize = 0;
        while (it.next()) |e| : (i += 1) rows[i] = .{ e.key_ptr.*, e.value_ptr.* };
        std.mem.sort(Row, rows, {}, struct {
            fn less(_: void, a: Row, b: Row) bool {
                return a[0] < b[0];
            }
        }.less);
        return rows;
    }
};

/// The drawing's page coordinates: `s` points per milli-unit, the x offset and the y of the
/// top edge (PDF and PostScript have y up).
pub const Fit = struct { s: f64, ox: f64, top: f64 };

/// World bounds `b` fitted (aspect kept) into a `page` of points with a `margin`.
pub fn fit(b: [4]i32, page: [2]f64, margin: f64) Fit {
    assert(margin >= 0.0);
    assert(page[0] > 2.0 * margin);
    assert(page[1] > 2.0 * margin);
    const w = @max(@as(f64, @floatFromInt(b[2])) - @as(f64, @floatFromInt(b[0])), 1.0);
    const h = @max(@as(f64, @floatFromInt(b[3])) - @as(f64, @floatFromInt(b[1])), 1.0);
    const s = @min((page[0] - 2.0 * margin) / w, (page[1] - 2.0 * margin) / h);
    const ox = margin + ((page[0] - 2.0 * margin) - w * s) / 2.0;
    const top = page[1] - margin - ((page[1] - 2.0 * margin) - h * s) / 2.0;
    assert(s > 0.0);
    assert(ox >= margin - 1e-9);
    return .{ .s = s, .ox = ox, .top = top };
}

fn toI32(v: f64) i32 {
    return @intFromFloat(std.math.clamp(@round(v), -2147483648.0, 2147483647.0));
}

fn clampI32(v: i64) i32 {
    return @intCast(std.math.clamp(v, std.math.minInt(i32), std.math.maxInt(i32)));
}

/// Cubic Bézier approximation of an arc (milli-units, angles in milli-degrees clockwise on
/// screen): the start point, then three points per segment of at most 90 degrees, each
/// rounded to a milli-unit. Returns the points used of `out` (1 + 3n, n at most 4).
pub fn arcBeziers(out: *[13][2]i32, cx: i32, cy: i32, r: i32, start: i64, sweep_in: i64) [][2]i32 {
    assert(r >= 0);
    const sweep = std.math.clamp(sweep_in, -360_000, 360_000);
    const turns: i64 = @intCast((@abs(sweep) + 89_999) / 90_000);
    const n: i64 = @max(turns, 1);
    assert(n >= 1);
    assert(n <= 4);
    const rf: f64 = @floatFromInt(r);
    const rad = std.math.pi / 180.0;
    const p0 = look_mod.arcPoint(cx, cy, r, start);
    out[0] = .{ clampI32(p0[0]), clampI32(p0[1]) };
    var k: i64 = 0;
    var len: usize = 1;
    while (k < n) : (k += 1) { // bound: at most 4 segments
        const d0 = start + @divTrunc(sweep * k, n);
        const d1 = start + @divTrunc(sweep * (k + 1), n);
        const a0 = (@as(f64, @floatFromInt(d0)) / 1000.0) * rad;
        const a1 = (@as(f64, @floatFromInt(d1)) / 1000.0) * rad;
        // Control points at 4/3 * tan(delta/4) of the radius along the end tangents.
        const kk = 4.0 / 3.0 * @tan((a1 - a0) / 4.0) * rf;
        const c0, const s0, const c1, const s1 = .{ @cos(a0), @sin(a0), @cos(a1), @sin(a1) };
        const ax: f64 = @floatFromInt(cx);
        const ay: f64 = @floatFromInt(cy);
        out[len] = .{ toI32(ax + (rf * c0 - kk * s0)), toI32(ay + (rf * s0 + kk * c0)) };
        out[len + 1] = .{ toI32(ax + (rf * c1 + kk * s1)), toI32(ay + (rf * s1 - kk * c1)) };
        const p = look_mod.arcPoint(cx, cy, r, d1);
        out[len + 2] = .{ clampI32(p[0]), clampI32(p[1]) };
        len += 3;
    }
    assert(len == 1 + 3 * @as(usize, @intCast(n)));
    return out[0..len];
}

/// One page's writer state: the fit, the language and where the glyphs go.
const Ctx = struct {
    gpa: Allocator,
    w: *Writer,
    prims: *const CanvasPrims,
    b: [4]i32,
    look: Look,
    lang: Lang,
    fit: Fit,
    used: *Used,
    /// One buffer for the path, arc and text operators under construction, cleared before each
    /// use: the pieces are built apart from `w`, then written whole.
    scratch: *Writer.Allocating,

    fn px(c: Ctx, x: i32) f64 {
        return c.fit.ox + (@as(f64, @floatFromInt(x)) - @as(f64, @floatFromInt(c.b[0]))) * c.fit.s;
    }

    fn py(c: Ctx, y: i32) f64 {
        return c.fit.top - (@as(f64, @floatFromInt(y)) - @as(f64, @floatFromInt(c.b[1]))) * c.fit.s;
    }

    fn color(c: Ctx, rgb: u32, fill: bool) Writer.Error!void {
        const r = @as(f64, @floatFromInt((rgb >> 16) & 0xff)) / 255.0;
        const g = @as(f64, @floatFromInt((rgb >> 8) & 0xff)) / 255.0;
        const bl = @as(f64, @floatFromInt(rgb & 0xff)) / 255.0;
        const op: []const u8 = switch (c.lang) {
            .pdf => if (fill) "rg" else "RG",
            .ps => "setrgbcolor",
        };
        try c.w.print("{f} {f} {f} {s}\n", .{ fx(r, 3), fx(g, 3), fx(bl, 3), op });
    }

    /// Line width, and for a dashed row its dash (`undash` resets it after the stroke).
    fn width(c: Ctx, l: u8, st: LineStyle) Writer.Error!void {
        const w = @max(@as(f64, c.look.palette.width[l % canvas.LAYERS]), 0.1) * 0.5;
        const lw = w * @as(f64, @floatFromInt(st.weight()));
        const lop: []const u8 = if (c.lang == .pdf) "w" else "setlinewidth";
        try c.w.print("{f} {s}\n", .{ fx(lw, 2), lop });
        if (st.dash() == 0) return;
        const d = 2.0 * @as(f64, @floatFromInt(st.dash())) * w;
        const dop: []const u8 = if (c.lang == .pdf) "d" else "setdash";
        try c.w.print("[{f} {f}] 0 {s}\n", .{ fx(d, 2), fx(d, 2), dop });
    }

    fn undash(c: Ctx, st: LineStyle) Writer.Error!void {
        if (st.dash() == 0) return;
        try c.w.writeAll(if (c.lang == .pdf) "[] 0 d\n" else "[] 0 setdash\n");
    }

    fn strokeOp(c: Ctx) []const u8 {
        return if (c.lang == .pdf) "S" else "stroke";
    }

    /// One stroked (closed on a filled layer: filled) path built by the operators `body`.
    fn finish(
        c: Ctx,
        body: []const u8,
        closed: bool,
        layer: u8,
        st: LineStyle,
        rgb: u32,
    ) Writer.Error!void {
        assert(layer < canvas.LAYERS);
        const fill = closed and (c.look.filled(layer) or st.fills());
        try c.color(rgb, false);
        if (fill) try c.color(rgb, true);
        try c.width(layer, st);
        if (c.lang == .ps) try c.w.writeAll("newpath ");
        try c.w.writeAll(body);
        if (closed) try c.w.writeAll(if (c.lang == .pdf) "h " else "closepath ");
        const end: []const u8 = switch (c.lang) {
            .pdf => if (fill) "B" else "S",
            .ps => if (fill) "gsave fill grestore stroke" else "stroke",
        };
        try c.w.print("{s}\n", .{end});
        try c.undash(st);
    }

    fn path(c: Ctx, pts: []const [2]f64, closed: bool, layer: u8, st: LineStyle, rgb: u32) !void {
        const body = c.scratch;
        body.clearRetainingCapacity();
        const mv: []const u8 = if (c.lang == .pdf) "m" else "moveto";
        const ln: []const u8 = if (c.lang == .pdf) "l" else "lineto";
        for (pts, 0..) |p, k| {
            const op = if (k == 0) mv else ln;
            try body.writer.print("{f} {f} {s} ", .{ fx(p[0], 2), fx(p[1], 2), op });
        }
        try c.finish(body.written(), closed, layer, st, rgb);
    }

    fn clipBox(c: Ctx) Writer.Error!void {
        assert(c.b[0] <= c.b[2]);
        const x0, const y0 = .{ c.px(c.b[0]), c.py(c.b[3]) };
        const x1, const y1 = .{ c.px(c.b[2]), c.py(c.b[1]) };
        const q = .{
            fx(x0, 2), fx(y0, 2), fx(x1, 2), fx(y0, 2),
            fx(x1, 2), fx(y1, 2), fx(x0, 2), fx(y1, 2),
        };
        const re = .{ fx(x0, 2), fx(y0, 2), fx(x1 - x0, 2), fx(y1 - y0, 2) };
        const box = "newpath {f} {f} moveto {f} {f} lineto {f} {f} lineto " ++
            "{f} {f} lineto closepath ";
        if (c.look.color) {
            try c.color(c.look.background(), true);
            switch (c.lang) {
                .pdf => try c.w.print("{f} {f} {f} {f} re f\n", re),
                .ps => try c.w.print(box ++ "fill\n", q),
            }
        }
        switch (c.lang) {
            .pdf => try c.w.print("{f} {f} {f} {f} re W n\n", re),
            .ps => try c.w.print(box ++ "clip newpath\n", q),
        }
    }

    fn lines(c: Ctx) Writer.Error!void {
        const l = c.prims.lines.slice();
        const mv: []const u8 = if (c.lang == .pdf) "m" else "moveto";
        const ln: []const u8 = if (c.lang == .pdf) "l" else "lineto";
        for (0..l.len) |i| {
            const row = l.get(i);
            const rgb = c.look.rgb(row.layer) orelse continue;
            try c.color(rgb, false);
            try c.width(row.layer, row.style);
            try c.w.print("{f} {f} {s} {f} {f} {s} {s}\n", .{
                fx(c.px(row.x0), 2), fx(c.py(row.y0), 2), mv,
                fx(c.px(row.x1), 2), fx(c.py(row.y1), 2), ln,
                c.strokeOp(),
            });
            try c.undash(row.style);
        }
    }

    fn rects(c: Ctx) !void {
        const r = c.prims.rects.slice();
        for (0..r.len) |i| {
            const row = r.get(i);
            const rgb = c.look.rgb(row.layer) orelse continue;
            const pts = [4][2]f64{
                .{ c.px(row.x0), c.py(row.y0) }, .{ c.px(row.x1), c.py(row.y0) },
                .{ c.px(row.x1), c.py(row.y1) }, .{ c.px(row.x0), c.py(row.y1) },
            };
            try c.path(&pts, true, row.layer, row.style, rgb);
        }
    }

    fn arcs(c: Ctx) !void {
        assert(c.prims.arcs.len <= canvas.CanvasPrims.CAPACITY);
        const a = c.prims.arcs.slice();
        for (0..a.len) |i| {
            const row = a.get(i);
            const rgb = c.look.rgb(row.layer) orelse continue;
            const sweep = std.math.clamp(@as(i64, row.sweep), -360_000, 360_000);
            const full = @abs(sweep) >= 360_000;
            const body = c.scratch;
            body.clearRetainingCapacity();
            const bw = &body.writer;
            switch (c.lang) {
                .ps => {
                    // Page y is up: a clockwise screen sweep from `start` is a clockwise page
                    // turn (`arcn`) from the negated angle.
                    const start: i64 = row.start;
                    const d0: f64 = @floatFromInt(-start);
                    const d1: f64 = @floatFromInt(-(start + sweep));
                    const r = @as(f64, @floatFromInt(row.r)) * c.fit.s;
                    try bw.print("{f} {f} {f} {f} {f} {s} ", .{
                        fx(c.px(row.cx), 2), fx(c.py(row.cy), 2), fx(r, 2),
                        fx(d0 / 1000.0, 3),  fx(d1 / 1000.0, 3),  if (sweep >= 0) "arcn" else "arc",
                    });
                },
                .pdf => {
                    var buf: [13][2]i32 = undefined;
                    const pts = arcBeziers(&buf, row.cx, row.cy, row.r, row.start, sweep);
                    try bw.print("{f} {f} m ", .{ fx(c.px(pts[0][0]), 2), fx(c.py(pts[0][1]), 2) });
                    var k: usize = 1;
                    while (k + 2 < pts.len) : (k += 3) { // bound: at most 4 segments
                        try bw.print("{f} {f} {f} {f} {f} {f} c ", .{
                            fx(c.px(pts[k][0]), 2),     fx(c.py(pts[k][1]), 2),
                            fx(c.px(pts[k + 1][0]), 2), fx(c.py(pts[k + 1][1]), 2),
                            fx(c.px(pts[k + 2][0]), 2), fx(c.py(pts[k + 2][1]), 2),
                        });
                    }
                },
            }
            try c.finish(body.written(), full, row.layer, row.style, rgb);
        }
    }

    fn polys(c: Ctx) !void {
        assert(c.prims.polygons.chains.len <= canvas.CanvasPrims.CAPACITY);
        const sets = [_]struct { *const canvas.Polys, bool }{
            .{ &c.prims.polylines, false },
            .{ &c.prims.polygons, true },
        };
        var pts: std.ArrayList([2]f64) = .empty;
        defer pts.deinit(c.gpa);
        for (sets) |set| {
            const polys_ = set[0];
            var start: u32 = 0;
            for (0..polys_.chains.len) |k| {
                const ch = polys_.chains.get(k);
                defer start = ch.end;
                const rgb = c.look.rgb(ch.layer) orelse continue;
                pts.clearRetainingCapacity();
                for (start..ch.end) |j| {
                    const p = polys_.points.get(j);
                    try pts.append(c.gpa, .{ c.px(p.x), c.py(p.y) });
                }
                try c.path(pts.items, set[1], ch.layer, ch.style, rgb);
            }
        }
    }

    fn texts(c: Ctx) !void {
        assert(c.prims.texts.labels.len <= canvas.CanvasPrims.CAPACITY);
        const t = c.prims.texts.labels.slice();
        const faces = face.openAll();
        var gl: std.ArrayList(face.Glyph) = .empty;
        defer gl.deinit(c.gpa);
        var start: u32 = 0;
        for (0..t.len) |i| {
            const lab = t.get(i);
            defer start = lab.end;
            const rgb = c.look.rgb(lab.layer) orelse continue;
            gl.clearRetainingCapacity();
            try face.glyphsWith(&faces, c.gpa, c.prims.texts.text.items[start..lab.end], &gl);
            if (gl.items.len == 0) continue; // an empty text prints nothing and names no font
            for (gl.items) |g| {
                const e = try c.used.maps[g.face].getOrPut(c.gpa, g.id);
                if (!e.found_existing) e.value_ptr.* = .{ .advance = g.advance, .ch = g.ch };
            }
            const size = @max(@as(f64, @floatFromInt(lab.size)) * c.fit.s, 0.5);
            try c.text(rgb, .{ lab.x, lab.y }, lab.rot, gl.items, size);
        }
    }

    fn text(c: Ctx, rgb: u32, at: [2]i32, rot_in: u8, gl: []const face.Glyph, size: f64) !void {
        assert(gl.len > 0);
        assert(size > 0);
        const x, const y = .{ c.px(at[0]), c.py(at[1]) };
        const rot = rot_in % 4;
        const turn = [4][2]i32{ .{ 1, 0 }, .{ 0, -1 }, .{ -1, 0 }, .{ 0, 1 } };
        const cos, const sin = turn[rot];
        const shown = c.scratch;
        shown.clearRetainingCapacity();
        const sw = &shown.writer;
        var cur: u8 = std.math.maxInt(u8);
        for (gl) |g| {
            if (g.face != cur) {
                cur = g.face;
                switch (c.lang) {
                    .pdf => {
                        const lead: []const u8 = if (shown.written().len == 0) "" else "> Tj ";
                        try sw.print("{s}/F{d} {f} Tf <", .{ lead, cur + 1, fx(size, 2) });
                    },
                    .ps => try sw.print("/{s} findfont {f} scalefont setfont ", .{
                        FONT_NAMES[cur], fx(size, 2),
                    }),
                }
            }
            switch (c.lang) {
                .pdf => try sw.print("{X:0>4}", .{g.id}),
                .ps => if (g.id == 0)
                    try sw.writeAll("/.notdef glyphshow ")
                else
                    try sw.print("/g{d} glyphshow ", .{g.id}),
            }
        }
        if (c.lang == .pdf) try sw.writeAll("> Tj ");
        try c.color(rgb, true);
        const base = size * 0.8;
        switch (c.lang) {
            .pdf => try c.w.print("BT {d} {d} {d} {d} {f} {f} Tm 0 {f} Td {s}ET\n", .{
                cos, sin, -sin, cos, fx(x, 2), fx(y, 2), fx(-base, 2), shown.written(),
            }),
            .ps => try c.w.print("gsave {f} {f} translate {d} rotate 0 {f} moveto {s}grestore\n", .{
                fx(x, 2), fx(y, 2), -90 * @as(i32, rot), fx(-base, 2), shown.written(),
            }),
        }
    }
};

/// One page to write: the drawing, its world bounds, the page in points and the language.
pub const Job = struct {
    prims: *const CanvasPrims,
    b: [4]i32,
    look: Look,
    page: [2]f64,
    lang: Lang,
};

/// Writes one page of `job.prims` as content operators into `w`; the glyphs its texts print
/// are added to `used`.
pub fn pageOps(gpa: Allocator, w: *Writer, job: Job, used: *Used) !void {
    assert(job.page[0] > 48.0);
    assert(job.page[1] > 48.0);
    assert(job.b[0] <= job.b[2]);
    assert(job.b[1] <= job.b[3]);
    var scratch: Writer.Allocating = .init(gpa);
    defer scratch.deinit();
    const c: Ctx = .{
        .gpa = gpa,
        .w = w,
        .prims = job.prims,
        .b = job.b,
        .look = job.look,
        .lang = job.lang,
        .fit = fit(job.b, job.page, 24.0),
        .used = used,
        .scratch = &scratch,
    };
    try c.clipBox();
    try c.lines();
    try c.rects();
    try c.arcs();
    try c.polys();
    try c.texts();
}
