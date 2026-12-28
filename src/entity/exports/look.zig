//! What every vector export shares: how a drawing is coloured (`Look`), the paper sizes (`Page`),
//! the world bounds of a primitive table and the selection's subset of it. Pure functions over the
//! canvas tables; no I/O, no hidden state.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const canvas = @import("../canvas/canvas.zig");
const CanvasPrims = canvas.CanvasPrims;

/// The layers whose colours a `Look` indexes.
const LAYERS = canvas.LAYERS;

/// How a drawing is coloured: the canvas palette (layer colours, widths, fills), or black on
/// white; SVG may leave its background rectangle out.
pub const Look = struct {
    /// Layer colours, widths, fills and the background.
    palette: canvas.Palette,
    /// Layer colours (xschem "Color Postscript/SVG"); false draws black on white.
    color: bool = true,
    /// No background rectangle (SVG only, xschem "Transparent SVG background").
    transparent: bool = false,

    /// `0xRRGGBB` of layer `l` as exported, or null when the layer is hidden (alpha 0) or the
    /// row dead.
    pub fn rgb(k: Look, l: u8) ?u32 {
        if (l == canvas.LAYER_DEAD) return null;
        const c = k.palette.color[l % LAYERS];
        if (c & 0xff == 0) return null;
        return if (k.color) c >> 8 else 0;
    }

    /// The page colour behind the drawing.
    pub fn background(k: Look) u32 {
        return if (k.color) k.palette.background >> 8 else 0x00ff_ffff;
    }

    /// Whether closed shapes of layer `l` fill.
    pub fn filled(k: Look, l: u8) bool {
        return k.palette.fill & (@as(u64, 1) << @intCast(l % 32)) != 0;
    }
};

/// Paper sizes a vector export fits its drawing to, `(width, height)` in points (1/72 in),
/// portrait, in `config.options.PAPERS` order: a4 a3 a5 letter legal tabloid.
pub const PAPER = [6][2]f64{
    .{ 595, 842 },
    .{ 842, 1191 },
    .{ 420, 595 },
    .{ 612, 792 },
    .{ 612, 1008 },
    .{ 792, 1224 },
};

/// The page a PDF or EPS export is fitted to: a `PAPER` row and its orientation.
pub const Page = struct {
    /// Row of `PAPER`.
    paper: u8 = 0,
    /// Portrait (else landscape).
    portrait: bool = false,

    /// Width and height in points.
    pub fn points(p: Page) [2]f64 {
        assert(p.paper < PAPER.len);
        const w, const h = PAPER[p.paper];
        return if (p.portrait) .{ w, h } else .{ h, w };
    }
};

/// Arc end point at `deg_milli` (clockwise on screen, y down), rounded to milli-units.
pub fn arcPoint(cx: i32, cy: i32, r: i32, deg_milli: i64) [2]i64 {
    assert(r >= 0);
    const t = (@as(f64, @floatFromInt(deg_milli)) / 1000.0) * (std.math.pi / 180.0);
    const rf: f64 = @floatFromInt(r);
    return .{
        @as(i64, cx) + @as(i64, @intFromFloat(@round(rf * @cos(t)))),
        @as(i64, cy) + @as(i64, @intFromFloat(@round(rf * @sin(t)))),
    };
}

/// World bounds `[x0, y0, x1, y1]` of every live row of `prims`, null when there is none.
pub fn bounds(prims: *const CanvasPrims) ?[4]i32 {
    const hi = std.math.maxInt(i32);
    const lo = std.math.minInt(i32);
    var b = [4]i32{ hi, hi, lo, lo };
    const dead = canvas.LAYER_DEAD;
    const l = prims.lines.slice();
    for (0..l.len) |i| {
        if (l.items(.layer)[i] == dead) continue;
        grow(&b, l.items(.x0)[i], l.items(.y0)[i]);
        grow(&b, l.items(.x1)[i], l.items(.y1)[i]);
    }
    const r = prims.rects.slice();
    for (0..r.len) |i| {
        if (r.items(.layer)[i] == dead) continue;
        grow(&b, r.items(.x0)[i], r.items(.y0)[i]);
        grow(&b, r.items(.x1)[i], r.items(.y1)[i]);
    }
    const a = prims.arcs.slice();
    for (0..a.len) |i| {
        if (a.items(.layer)[i] == dead) continue;
        const cx, const cy, const rad = .{ a.items(.cx)[i], a.items(.cy)[i], a.items(.r)[i] };
        grow(&b, cx -| rad, cy -| rad);
        grow(&b, cx +| rad, cy +| rad);
    }
    for ([_]*const canvas.Polys{ &prims.polylines, &prims.polygons }) |polys| {
        const ends = polys.chains.items(.end);
        const layers = polys.chains.items(.layer);
        var start: u32 = 0;
        for (ends, layers) |end, layer| {
            defer start = end;
            if (layer == dead) continue;
            for (start..end) |j| grow(&b, polys.points.items(.x)[j], polys.points.items(.y)[j]);
        }
    }
    growTexts(&b, prims);
    assert((b[0] <= b[2]) == (b[1] <= b[3]));
    return if (b[0] <= b[2]) b else null;
}

fn grow(b: *[4]i32, x: i32, y: i32) void {
    b.* = .{ @min(b[0], x), @min(b[1], y), @max(b[2], x), @max(b[3], y) };
}

fn growTexts(b: *[4]i32, prims: *const CanvasPrims) void {
    assert(prims.texts.labels.len == prims.texts.labels.slice().len);
    const t = prims.texts.labels.slice();
    const bytes = prims.texts.text.items;
    var start: u32 = 0;
    for (0..t.len) |i| {
        const end = t.items(.end)[i];
        defer start = end;
        if (t.items(.layer)[i] == canvas.LAYER_DEAD) continue;
        // Characters, not bytes (a UTF-8 lead or ASCII byte starts one).
        var n: i64 = 0;
        for (bytes[start..end]) |c| n += @intFromBool(c & 0xC0 != 0x80);
        const size = t.items(.size)[i];
        const wide = @divTrunc(@as(i64, size) * 6 * @max(n, 1), 10);
        const w: i32 = @intCast(@min(wide, std.math.maxInt(i32) / 4));
        const x, const y = .{ t.items(.x)[i], t.items(.y)[i] };
        grow(b, x, y);
        grow(b, x +| w, y +| size);
    }
}

/// Grows `b` by `pad` milli-units on every side (saturating).
pub fn padded(b: [4]i32, pad: i32) [4]i32 {
    assert(pad >= 0);
    assert(b[0] <= b[2]);
    assert(b[1] <= b[3]);
    return .{ b[0] -| pad, b[1] -| pad, b[2] +| pad, b[3] +| pad };
}

/// The primitives of a scene owned by objects with `keep[object]` set (the selection export).
/// `owner` is the scene's owner column per table in `canvas.Table` order (lines, rects, arcs,
/// polylines, polygons, texts); a row whose owner is outside `keep` (a dead row) is left out.
pub fn subset(
    gpa: Allocator,
    prims: *const CanvasPrims,
    owner: [6][]const u32,
    keep: []const bool,
) Allocator.Error!CanvasPrims {
    var out: CanvasPrims = .{};
    errdefer out.deinit(gpa);
    const dead = canvas.LAYER_DEAD;
    const l = prims.lines.slice();
    assert(owner[0].len == l.len);
    for (0..l.len) |i| {
        if (kept(keep, owner[0][i]) and l.items(.layer)[i] != dead) try out.line(gpa, l.get(i));
    }
    const r = prims.rects.slice();
    assert(owner[1].len == r.len);
    for (0..r.len) |i| {
        if (kept(keep, owner[1][i]) and r.items(.layer)[i] != dead) try out.rect(gpa, r.get(i));
    }
    assert(owner[2].len == prims.arcs.len);
    const arcs = prims.arcs.slice();
    for (0..arcs.len) |i| {
        if (!kept(keep, owner[2][i]) or arcs.items(.layer)[i] == dead) continue;
        try out.arc(gpa, arcs.get(i));
    }
    const sets = [_]struct { *const canvas.Polys, []const u32, bool }{
        .{ &prims.polylines, owner[3], false },
        .{ &prims.polygons, owner[4], true },
    };
    for (sets) |s| try subsetPolys(gpa, &out, s[0], s[1], keep, s[2]);
    try subsetTexts(gpa, &out, prims, owner[5], keep);
    assert(out.len() <= prims.len());
    return out;
}

/// Whether object `o` is in the selection `keep` (an owner past it, a dead row, is not).
fn kept(keep: []const bool, o: u32) bool {
    return o < keep.len and keep[o];
}

fn subsetPolys(
    gpa: Allocator,
    out: *CanvasPrims,
    polys: *const canvas.Polys,
    owner: []const u32,
    keep: []const bool,
    closed: bool,
) Allocator.Error!void {
    assert(owner.len == polys.chains.len);
    var pts: std.ArrayList([2]i32) = .empty;
    defer pts.deinit(gpa);
    var start: u32 = 0;
    for (0..polys.chains.len) |k| {
        const c = polys.chains.get(k);
        defer start = c.end;
        if (!kept(keep, owner[k]) or c.end - start < 2) continue;
        if (c.layer == canvas.LAYER_DEAD) continue;
        pts.clearRetainingCapacity();
        for (start..c.end) |j| {
            const p = polys.points.get(j);
            try pts.append(gpa, .{ p.x, p.y });
        }
        try out.poly(gpa, pts.items, closed, c.layer, c.style);
    }
}

fn subsetTexts(
    gpa: Allocator,
    out: *CanvasPrims,
    prims: *const CanvasPrims,
    owner: []const u32,
    keep: []const bool,
) Allocator.Error!void {
    const t = prims.texts.labels.slice();
    assert(owner.len == t.len);
    var start: u32 = 0;
    for (0..t.len) |i| {
        const lab = t.get(i);
        defer start = lab.end;
        if (!kept(keep, owner[i]) or lab.layer == canvas.LAYER_DEAD) continue;
        const text: canvas.Text = .{
            .x = lab.x,
            .y = lab.y,
            .size = lab.size,
            .layer = lab.layer,
            .rot = lab.rot,
        };
        try out.text(gpa, text, prims.texts.text.items[start..lab.end]);
    }
}
