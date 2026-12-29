//! Offscreen pictures as PNG bytes, for the agent's image tools (`doc.image`, `waves.image`,
//! `ui.screenshot`). A canvas picture goes through the same path the window draws it by: the
//! primitive table → `presenter_canvas` rows → one LCGF frame → the software renderer into a pixel
//! buffer; the PNG is LCGF's own encoder (`lcgf.png`), no new dependency. A plot is a primitive
//! table too (lines and labels in pixel-sized world units), its traces reduced by the waves
//! presenter's decimation. A frame grab only converts the window's pixels. Memory: every buffer is
//! the caller's `gpa`, freed before returning, the PNG excepted. Failure is `error.OutOfMemory` or
//! `error.FrameDidNotFit`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const lcgf = @import("lcgf");
const canvas = @import("../../entity/canvas/canvas.zig");
const scene = @import("../../entity/scene/scene.zig");
const doc = @import("../../entity/doc/doc.zig");
const lcgf_app = @import("lcgf_app");
const wave = @import("../../entity/wave/wave.zig");
const waves = @import("../waves/waves.zig");
const presenter = @import("../canvas/canvas.zig");

const sw = lcgf.render_sw;

/// The smallest side of a picture, px.
const SIDE_MIN: u32 = 64;
/// The largest side of a picture, px.
const SIDE_MAX: u32 = 2048;
/// Traces of one plot.
pub const SERIES_MAX = 8;

/// LCGF's PNG reader, for tests of the callers (`info`, `decodeForTest`).
pub const reader = lcgf.png;

/// Which side of a cell `cellImage` draws (`scene.View`).
pub const View = scene.View;

/// A window's pixels (`sw.Framebuffer` as the shell holds it).
pub const Pixels = struct {
    data: []const u32,
    width: u32,
    height: u32,
    stride: u32,
    bgra: bool,
};

/// One trace of a plot: equal-length columns, `xs` ascending.
pub const Series = struct { name: []const u8, xs: []const f64, ys: []const f64 };

/// The app the offscreen frame runs: one canvas node filling the frame.
const App = struct {
    m: *const presenter.Model,
    rows: [2 * 64]lcgf.draw_list.CanvasDraw = undefined,

    /// LCGF's app contract: the canvas fills the frame.
    pub fn build(app: *App, f: *lcgf.frame.Frame, _: *const lcgf.shell_iface.Events) void {
        if (f.ctx.canvas_hook == null) f.ctx.enableCanvas(&app.rows);
        const bg: lcgf.types.Color = @bitCast(app.m.background);
        const node: lcgf.types.Style = .{ .size = .{ .fill, .fill }, .fill = bg };
        _ = f.canvas(.from("canvas"), node, &app.m.scene.shapes, .{
            .camera = app.m.camera,
            .palette = &app.m.palette,
            .ranges = &app.m.ranges,
        });
    }
};

/// The offscreen frame's capacities.
const LIMITS: lcgf.context.Limits = .{ .nodes = 1024, .texts = 256 };

/// The frame's storage: one per render, on the heap.
const Buffers = struct {
    const Ctx = [lcgf.context.Context.requiredBytes(LIMITS)]u8;
    ctx: Ctx align(lcgf.mem.column_align) = undefined,
};

/// Draws all of `list` into `fb` in software, whatever back end the window has: `images` as
/// the App gave them (texture k + 1 is image k), the text in the bundled bitmap font, the canvas's
/// in the window's when it was made with `labels`, over `bg`. The window's last frame for
/// `ui.screenshot`, and the offscreen frames.
// tidy: allow(too-many-parameters) a picture's parts, from its two callers
pub fn paint(
    gpa: Allocator,
    fb: *sw.Framebuffer,
    list: *const lcgf.draw_list.DrawList,
    images: []const lcgf_app.Image,
    labels: lcgf_app.Labels,
    scale: f32,
    bg: lcgf.types.Color,
) !void {
    const rows = try gpa.alloc(sw.Image, images.len + 3);
    defer gpa.free(rows);
    rows[0] = .white;
    for (images, rows[1..][0..images.len]) |img, *row| row.* = .{
        .pixels = img.pixels,
        .alpha8 = img.alpha,
        .width = img.size[0],
        .height = img.size[1],
    };
    rows[images.len + 1] = lcgf.render_sw_font.image;
    rows[images.len + 2] = if (labels.labels) |l|
        .{ .alpha8 = l.atlas.pixels, .width = l.atlas.w, .height = l.atlas.h }
    else
        .white;
    const quads = try gpa.alloc(lcgf.draw_list.Quad, @max(list.strings.len, 1));
    defer gpa.free(quads);
    const first = try gpa.alloc(u32, list.run_len + 1);
    defer gpa.free(first);
    const count = try gpa.alloc(u32, list.run_len + 1);
    defer gpa.free(count);
    var g = lcgf.render_sw_font.glyphs(list, quads, first, count);
    g.texture = @fromBackingInt(@as(u16, @intCast(images.len + 1)));
    if (labels.available()) g.canvas = @fromBackingInt(@as(u16, @intCast(images.len + 2)));
    var gfx: sw.Software = .{ .images = rows };
    gfx.prepare({}, list, g, .{ 0, 0 }, scale);
    gfx.frame(.{ .fb = fb, .scissor = fb.all() }, list, bg);
}

/// How a canvas table is drawn into a picture: its world box `extent` grown by `pad` on every
/// side is fitted into `w` x `h` px, coloured by `pal`.
const Fit = struct {
    extent: [4]i32,
    pad: i32,
    pal: *const canvas.Palette,
    w: u32,
    h: u32,
};

/// The PNG of the canvas table `prims` drawn as `fit` says.
fn sceneImage(gpa: Allocator, prims: *canvas.CanvasPrims, fit: Fit) ![]u8 {
    assert(fit.w >= SIDE_MIN);
    assert(fit.h >= SIDE_MIN);
    assert(fit.w <= SIDE_MAX);
    assert(fit.h <= SIDE_MAX);
    const e = fit.extent;
    var cam = canvas.camera.Camera.default;
    const p = fit.pad;
    cam.fit(viewOf(fit.w, fit.h), .{ e[0] -| p, e[1] -| p, e[2] +| p, e[3] +| p });
    return draw(gpa, prims, cam, fit);
}

fn viewOf(w: u32, h: u32) canvas.camera.Rect {
    return .{ .x0 = 0, .y0 = 0, .x1 = @floatFromInt(w), .y1 = @floatFromInt(h) };
}

/// Packs `prims` under `cam` and renders them.
fn draw(gpa: Allocator, prims: *canvas.CanvasPrims, cam: canvas.camera.Camera, fit: Fit) ![]u8 {
    var epochs: u64 = 0;
    prims.stamp(&epochs);
    var m: presenter.Model = .{};
    defer m.deinit(gpa);
    const view = viewOf(fit.w, fit.h);
    const in: presenter.Input = .{ .prims = prims, .palette = fit.pal, .cam = cam, .view = view };
    try presenter.present(&m, gpa, in);
    return render(gpa, &m, fit.w, fit.h);
}

/// One LCGF frame of `m` at `w` x `h`, drawn by the software renderer, as a PNG.
fn render(gpa: Allocator, m: *const presenter.Model, w: u32, h: u32) ![]u8 {
    assert(m.scene.ready);
    assert(w * h > 0);
    const b = try gpa.create(Buffers);
    defer gpa.destroy(b);
    const px = try gpa.alloc(u32, sw.Framebuffer.len(w, h));
    defer gpa.free(px);
    const stride = try renderPixels(gpa, b, m, w, h, px);
    return framePng(gpa, .{ .data = px, .width = w, .height = h, .stride = stride, .bgra = false });
}

/// One LCGF frame of `m` at `w` x `h` into `px` (`sw.Framebuffer.len(w, h)` words, rgba8);
/// returns the row stride in words.
fn renderPixels(gpa: Allocator, b: *Buffers, m: *const presenter.Model, w: u32, h: u32, px: []u32) !u32 {
    assert(m.scene.ready);
    var fb: sw.Framebuffer = .init(px, w, h, .rgba8);
    var ctx = try lcgf.context.Context.init(&b.ctx, LIMITS);
    var ev: lcgf.shell_iface.Events = .{};
    ev.in.viewport = .{ @floatFromInt(w), @floatFromInt(h) };
    var app: App = .{ .m = m };
    var f = ctx.begin(&ev.in);
    app.build(&f, &ev);
    const out = f.end(.{});
    if (!out.status.ok()) return error.FrameDidNotFit;
    try paint(gpa, &fb, out.draw, &.{}, m.scene.labels, 1, .rgb(0, 0, 0));
    return fb.stride;
}

/// The longest side of a `cameraImage`, px.
pub const IMAGE_MAX: u32 = 16_384;

/// A picture of a canvas table through a camera: `cam` (the world point at the centre, device
/// px per milli-unit) shows `w` x `h` px in `pal`, with the grid when `grid` (the pitch in
/// milli-units, doubled until the dots are 10 px apart, xschem's rule) is positive.
pub const Shot = struct {
    cam: canvas.camera.Camera,
    w: u32,
    h: u32,
    pal: *const canvas.Palette,
    grid: i32 = 0,
    /// The window's label maker: the picture's labels are in its fonts.
    labels: lcgf_app.Labels = .{},
};

/// The PNG of `prims` as `shot` says, up to `IMAGE_MAX` px a side: drawn in tiles of at most
/// `SIDE_MAX` px by the same frame path as `sceneImage`, so memory is one tile and the RGBA
/// image (`w * h * 4` bytes) rather than one frame of the whole.
pub fn cameraImage(gpa: Allocator, prims: *canvas.CanvasPrims, shot: Shot) ![]u8 {
    assert(shot.w >= 1);
    assert(shot.w <= IMAGE_MAX);
    assert(shot.h >= 1);
    assert(shot.h <= IMAGE_MAX);
    assert(shot.cam.scale > 0);
    const w: usize = shot.w;
    const row = w * 4 + 1;
    const raw = try gpa.alloc(u8, row * shot.h);
    defer gpa.free(raw);
    var epochs: u64 = 0;
    prims.stamp(&epochs);
    var m: presenter.Model = .{};
    defer m.deinit(gpa);
    const b = try gpa.create(Buffers);
    defer gpa.destroy(b);
    const tile = sw.Framebuffer.len(@min(shot.w, SIDE_MAX), @min(shot.h, SIDE_MAX));
    const px = try gpa.alloc(u32, tile);
    defer gpa.free(px);
    var y0: u32 = 0;
    while (y0 < shot.h) : (y0 += SIDE_MAX) { // bound: IMAGE_MAX / SIDE_MAX rows of tiles
        var x0: u32 = 0;
        while (x0 < shot.w) : (x0 += SIDE_MAX) {
            const tw = @min(SIDE_MAX, shot.w - x0);
            const th = @min(SIDE_MAX, shot.h - y0);
            const dx = (@as(f64, @floatFromInt(x0)) + @as(f64, @floatFromInt(tw)) / 2 -
                @as(f64, @floatFromInt(shot.w)) / 2) / shot.cam.scale;
            const dy = (@as(f64, @floatFromInt(y0)) + @as(f64, @floatFromInt(th)) / 2 -
                @as(f64, @floatFromInt(shot.h)) / 2) / shot.cam.scale;
            const cam: canvas.camera.Camera = .{
                .cx = shot.cam.cx + dx,
                .cy = shot.cam.cy + dy,
                .scale = shot.cam.scale,
            };
            const in: presenter.Input = .{
                .prims = prims,
                .palette = shot.pal,
                .cam = cam,
                .view = viewOf(tw, th),
                .labels = shot.labels,
            };
            try presenter.present(&m, gpa, in);
            const stride = try renderPixels(gpa, b, &m, tw, th, px);
            for (0..th) |y| {
                const out = raw[(y0 + y) * row ..][0..row];
                out[0] = 0; // filter: none
                for (0..tw) |x| {
                    const v = px[y * stride + x];
                    const rgba = [4]u8{ @truncate(v), @truncate(v >> 8), @truncate(v >> 16), 255 };
                    out[1 + (x0 + x) * 4 ..][0..4].* = rgba;
                }
            }
        }
    }
    gridDots(raw, row, shot);
    return lcgf.png.encodeForTest(gpa, shot.w, shot.h, 8, .rgba, false, &.{}, raw);
}

/// Dots at the grid points the image shows, only where the pixel still has the background colour
/// (the grid sits under the drawing). The rule: none past 200 000 dots.
fn gridDots(raw: []u8, row: usize, shot: Shot) void {
    assert(raw.len == row * shot.h);
    if (shot.grid <= 0) return;
    const scale = shot.cam.scale;
    var pitch: f64 = @floatFromInt(shot.grid);
    var doublings: u32 = 0;
    while (pitch * scale < 10.0 and doublings < 40) : (doublings += 1) pitch *= 2;
    const hw = @as(f64, @floatFromInt(shot.w)) / 2;
    const hh = @as(f64, @floatFromInt(shot.h)) / 2;
    const ia: i64 = @intFromFloat(@ceil((shot.cam.cx - hw / scale) / pitch));
    const ib: i64 = @intFromFloat(@floor((shot.cam.cx + hw / scale) / pitch));
    const ja: i64 = @intFromFloat(@ceil((shot.cam.cy - hh / scale) / pitch));
    const jb: i64 = @intFromFloat(@floor((shot.cam.cy + hh / scale) / pitch));
    if (ib < ia or jb < ja or (ib - ia + 1) * (jb - ja + 1) > 200_000) return;
    const bg = rgbOf(shot.pal.background);
    const gc = rgbOf(shot.pal.grid);
    var j = ja;
    while (j <= jb) : (j += 1) {
        const wy = @as(f64, @floatFromInt(j)) * pitch;
        const y = pixelOf(wy, shot.cam.cy, scale, hh, shot.h) orelse continue;
        var i = ia;
        while (i <= ib) : (i += 1) {
            const wx = @as(f64, @floatFromInt(i)) * pitch;
            const x = pixelOf(wx, shot.cam.cx, scale, hw, shot.w) orelse continue;
            const at = raw[y * row + 1 + x * 4 ..][0..4];
            if (std.mem.eql(u8, at[0..3], &bg)) at[0..3].* = gc;
        }
    }
}

fn rgbOf(rgba: u32) [3]u8 {
    return .{ @truncate(rgba >> 24), @truncate(rgba >> 16), @truncate(rgba >> 8) };
}

/// The pixel of world coordinate `w` (centre `c`, `half` the image's half side), if inside.
fn pixelOf(w: f64, c: f64, scale: f64, half: f64, side: u32) ?usize {
    const p: i64 = @intFromFloat(@floor((w - c) * scale + half));
    return if (p < 0 or p >= side) null else @intCast(p);
}

/// The PNG of window pixels `p` (opaque: the alpha byte is dropped).
pub fn framePng(gpa: Allocator, p: Pixels) ![]u8 {
    assert(p.width > 0);
    assert(p.height > 0);
    assert(p.data.len >= @as(usize, p.stride) * p.height);
    const row = @as(usize, p.width) * 4 + 1;
    const raw = try gpa.alloc(u8, row * p.height);
    defer gpa.free(raw);
    for (0..p.height) |y| {
        const out = raw[y * row ..][0..row];
        out[0] = 0; // filter: none
        for (0..p.width) |x| {
            const v = p.data[y * p.stride + x];
            const lo: u8 = @truncate(v);
            const hi: u8 = @truncate(v >> 16);
            out[1 + x * 4 ..][0..4].* = .{
                if (p.bgra) hi else lo, @truncate(v >> 8), if (p.bgra) lo else hi, 255,
            };
        }
    }
    return lcgf.png.encodeForTest(gpa, p.width, p.height, 8, .rgba, false, &.{}, raw);
}

/// The PNG of cell `h` of `project` drawn as `view` (its schematic or its symbol), fitted
/// into `w` x `hpx` px in the xschem dark scheme, as the editor draws it.
pub fn cellImage(
    gpa: Allocator,
    project: *const doc.project.Project,
    h: doc.open.DocHandle,
    view: View,
    w: u32,
    hpx: u32,
) ![]u8 {
    var syms: scene.Symbols = .{};
    defer syms.deinit(gpa);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    try syms.refreshAll(gpa, scratch.allocator(), project, h);
    var sc: scene.Scene = .{};
    defer sc.deinit(gpa);
    try scene.build(&sc, gpa, .{ .project = project, .h = h, .syms = &syms }, view);
    const pal = canvas.Palette.xschemDark();
    return sceneImage(gpa, &sc.prims, .{
        .extent = sc.extent,
        .pad = 20 * scene.UNIT,
        .pal = &pal,
        .w = w,
        .h = hpx,
    });
}

// ---- plots

const GRID: u8 = 2;
const AXIS: u8 = 3;
/// Palette layers of the traces (xschem dark: cyan, green, yellow, ...), cycled.
const TRACE = [SERIES_MAX]u8{ 1, 4, 8, 12, 10, 13, 15, 9 };
const MARGIN = [4]f32{ 84, 14, 18, 34 }; // left, top, right, bottom, px
const TICKS = 5;
const TEXT_PX = 14;

/// The PNG of `series` plotted over their common x range at `w` x `h` px: axes with five ticks
/// each, a legend, every trace reduced to its pixel columns (`waves.decimateStep`). Samples
/// that are not finite are skipped. Asserts 1 to `SERIES_MAX` non-empty series.
pub fn plotImage(gpa: Allocator, series: []const Series, w: u32, h: u32) ![]u8 {
    assert(series.len >= 1);
    assert(series.len <= SERIES_MAX);
    var prims: canvas.CanvasPrims = .{};
    defer prims.deinit(gpa);
    const wf: f32 = @floatFromInt(w);
    const hf: f32 = @floatFromInt(h);
    const box = [4]f32{ MARGIN[0], MARGIN[1], wf - MARGIN[2], hf - MARGIN[3] };
    const xr = rangeOf(series, .x);
    const yr = rangeOf(series, .y);
    const sx = wave.Scale.init(xr[0], xr[1], .linear, box[0], box[2]);
    const sy = wave.Scale.init(yr[0], yr[1], .linear, box[3], box[1]);
    try frame(gpa, &prims, box, xr, yr);
    var verts: std.ArrayList(waves.Vertex) = .empty;
    defer verts.deinit(gpa);
    for (series, 0..) |s, k| {
        verts.clearRetainingCapacity();
        try waves.decimateStep(gpa, s.xs, s.ys, .{ .x = sx, .y = sy }, &verts);
        const layer = TRACE[k];
        const v = verts.items;
        if (v.len > 1) for (v[0 .. v.len - 1], v[1..]) |p, q| {
            if (finite(p) and finite(q)) try line(gpa, &prims, p, q, layer);
        };
        const ly = MARGIN[1] + 4 + @as(f32, @floatFromInt(k)) * (TEXT_PX + 3);
        try label(gpa, &prims, .{ box[0] + 8, ly }, s.name, layer);
    }
    const pal = canvas.Palette.xschemDark();
    // The camera at 1 px per 1000 world units, centred on the frame: no fit, no margin.
    const cam: canvas.camera.Camera = .{ .cx = wf * 500, .cy = hf * 500, .scale = 0.001 };
    return draw(gpa, &prims, cam, .{ .extent = undefined, .pad = 0, .pal = &pal, .w = w, .h = h });
}

/// A closed outline in world units (y up) and the palette layer it is drawn in.
pub const Outline = struct { points: []const [2]i32, layer: u8 };

/// The PNG of `outlines` fitted into `w` x `h` px, their aspect kept: a layout. Asserts there is
/// a point to draw.
pub fn outlinesImage(gpa: Allocator, outlines: []const Outline, w: u32, h: u32) ![]u8 {
    var lo: [2]i32 = @splat(std.math.maxInt(i32));
    var hi: [2]i32 = @splat(std.math.minInt(i32));
    for (outlines) |o| for (o.points) |p| {
        for (0..2) |k| {
            lo[k] = @min(lo[k], p[k]);
            hi[k] = @max(hi[k], p[k]);
        }
    };
    assert(lo[0] <= hi[0]);
    const wide: f64 = @floatFromInt(@as(i64, hi[0]) - lo[0]);
    const tall: f64 = @floatFromInt(@as(i64, hi[1]) - lo[1]);
    const fit: f64 = 1 - 2 * OUTLINE_MARGIN;
    const wf: f64 = @floatFromInt(w);
    const hf: f64 = @floatFromInt(h);
    const scale = @min(wf * fit / @max(wide, 1), hf * fit / @max(tall, 1));
    const left = (wf - wide * scale) / 2;
    const low = (hf + tall * scale) / 2;
    var prims: canvas.CanvasPrims = .{};
    defer prims.deinit(gpa);
    for (outlines) |o| for (o.points, 0..) |p, i| {
        const q = o.points[(i + 1) % o.points.len];
        var v: [2]waves.Vertex = undefined;
        for ([_][2]i32{ p, q }, &v) |at, *to| to.* = .{
            @floatCast(left + @as(f64, @floatFromInt(@as(i64, at[0]) - lo[0])) * scale),
            @floatCast(low - @as(f64, @floatFromInt(@as(i64, at[1]) - lo[1])) * scale),
        };
        try line(gpa, &prims, v[0], v[1], o.layer);
    };
    const pal = canvas.Palette.xschemDark();
    const cam: canvas.camera.Camera = .{ .cx = wf * 500, .cy = hf * 500, .scale = 0.001 };
    return draw(gpa, &prims, cam, .{ .extent = undefined, .pad = 0, .pal = &pal, .w = w, .h = h });
}

/// The part of a layout picture left free on each side.
const OUTLINE_MARGIN = 0.04;

fn finite(v: waves.Vertex) bool {
    return std.math.isFinite(v[0]) and std.math.isFinite(v[1]);
}

/// A segment between pixel points.
fn line(
    gpa: Allocator,
    prims: *canvas.CanvasPrims,
    p: waves.Vertex,
    q: waves.Vertex,
    layer: u8,
) !void {
    try prims.line(gpa, .{
        .x0 = milli(p[0]),
        .y0 = milli(p[1]),
        .x1 = milli(q[0]),
        .y1 = milli(q[1]),
        .layer = layer,
    });
}

fn milli(px: f32) i32 {
    return canvas.camera.satI32(@as(f64, px) * 1000);
}

fn label(
    gpa: Allocator,
    prims: *canvas.CanvasPrims,
    at: [2]f32,
    s: []const u8,
    layer: u8,
) !void {
    const t: canvas.Text = .{
        .x = milli(at[0]),
        .y = milli(at[1]),
        .size = TEXT_PX * 1000,
        .layer = layer,
    };
    try prims.text(gpa, t, s);
}

/// The grid, the frame and the tick labels of the plot box.
fn frame(gpa: Allocator, prims: *canvas.CanvasPrims, box: [4]f32, xr: [2]f64, yr: [2]f64) !void {
    var buf: [32]u8 = undefined;
    for (0..TICKS) |i| {
        const t: f32 = @as(f32, @floatFromInt(i)) / (TICKS - 1);
        const x = box[0] + (box[2] - box[0]) * t;
        const y = box[3] - (box[3] - box[1]) * t;
        const layer: u8 = if (i == 0 or i == TICKS - 1) AXIS else GRID;
        try line(gpa, prims, .{ x, box[1] }, .{ x, box[3] }, layer);
        try line(gpa, prims, .{ box[0], y }, .{ box[2], y }, layer);
        const tx = tick(&buf, xr[0] + (xr[1] - xr[0]) * t);
        const half = @as(f32, @floatFromInt(tx.len)) * TEXT_PX * 0.3;
        const lx = std.math.clamp(x - half, 2, box[2] + MARGIN[2] - 2 * half - 2);
        try label(gpa, prims, .{ lx, box[3] + 6 }, tx, AXIS);
        const ty = tick(&buf, yr[0] + (yr[1] - yr[0]) * t);
        try label(gpa, prims, .{ 4, y - TEXT_PX / 2 }, ty, AXIS);
    }
}

/// `v` as a short axis label: plain when near one, else scientific.
fn tick(buf: *[32]u8, v: f64) []const u8 {
    const m = @abs(v);
    const text = if (m == 0)
        std.fmt.bufPrint(buf, "0", .{})
    else if (m >= 1e-3 and m < 1e5)
        std.fmt.bufPrint(buf, "{d:.4}", .{v})
    else
        std.fmt.bufPrint(buf, "{e:.3}", .{v});
    return text catch "?";
}

/// The finite min and max of every series' x or y column, widened when they coincide.
fn rangeOf(series: []const Series, axis: enum { x, y }) [2]f64 {
    var lo: f64 = std.math.inf(f64);
    var hi: f64 = -std.math.inf(f64);
    for (series) |s| for (if (axis == .x) s.xs else s.ys) |v| {
        if (!std.math.isFinite(v)) continue;
        lo = @min(lo, v);
        hi = @max(hi, v);
    };
    if (lo > hi) return .{ 0, 1 }; // nothing finite
    if (hi > lo) return .{ lo, hi };
    return .{ lo - 0.5, lo + 0.5 }; // flat: one unit tall
}

const testing = std.testing;

fn pixel(png: []const u8, a: Allocator, x: u32, y: u32) ![4]u8 {
    const info = try lcgf.png.info(png);
    const px = try lcgf.png.decodeForTest(a, png);
    return px[(y * info.w + x) * 4 ..][0..4].*;
}

test "a canvas table comes out as a PNG of the asked size with its line in it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prims: canvas.CanvasPrims = .{};
    try prims.line(a, .{ .x0 = 0, .y0 = 5000, .x1 = 100_000, .y1 = 5000, .layer = 4 });
    const pal = canvas.Palette.xschemDark();
    const png = try sceneImage(a, &prims, .{
        .extent = .{ 0, 0, 100_000, 10_000 },
        .pad = 0,
        .pal = &pal,
        .w = 128,
        .h = 96,
    });
    const info = try lcgf.png.info(png);
    try testing.expectEqual(@as(u32, 128), info.w);
    try testing.expectEqual(@as(u32, 96), info.h);
    const px = try lcgf.png.decodeForTest(a, png);
    var lit: usize = 0;
    for (0..128 * 96) |i| lit += @intFromBool(px[i * 4] | px[i * 4 + 1] | px[i * 4 + 2] != 0);
    try testing.expect(lit >= 100 and lit < 128 * 96 / 4);
    try testing.expectEqual([4]u8{ 0, 0, 0, 255 }, try pixel(png, a, 0, 0));
}

test "a plot draws its traces in their colours and its frame" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = 200;
    const xs = try a.alloc(f64, n);
    const ys = try a.alloc(f64, n);
    for (xs, ys, 0..) |*x, *y, i| {
        x.* = @as(f64, @floatFromInt(i)) * 1e-6;
        y.* = @sin(@as(f64, @floatFromInt(i)) * 0.1);
    }
    const png = try plotImage(a, &.{.{ .name = "v(out)", .xs = xs, .ys = ys }}, 400, 240);
    const info = try lcgf.png.info(png);
    try testing.expectEqual([2]u32{ 400, 240 }, .{ info.w, info.h });
    const px = try lcgf.png.decodeForTest(a, png);
    var cyan: usize = 0;
    var grey: usize = 0;
    for (0..400 * 240) |i| {
        const c = px[i * 4 ..][0..3];
        cyan += @intFromBool(c[0] < 40 and c[1] > 150 and c[2] > 200);
        grey += @intFromBool(c[0] > 150 and c[0] == c[1] and c[1] == c[2]);
    }
    try testing.expect(cyan > 150); // the trace crosses the box (about 300 px wide)
    try testing.expect(grey > 300); // the axes
}

test "a window's pixels convert from bgra" {
    const a = testing.allocator;
    const data = [_]u32{ 0xff10_2030, 0xff40_5060 }; // b=30,g=20,r=10 ... as bgra8 in memory
    const shot: Pixels = .{ .data = &data, .width = 2, .height = 1, .stride = 2, .bgra = true };
    const png = try framePng(a, shot);
    defer a.free(png);
    const px = try lcgf.png.decodeForTest(a, png);
    defer a.free(px);
    try testing.expectEqualSlices(u8, &.{ 0x10, 0x20, 0x30, 255, 0x40, 0x50, 0x60, 255 }, px);
}

test "a cell of the mix fixture draws its schematic" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const fx = &scene.fixture.FIXTURES[4];
    try testing.expectEqualStrings("mix", fx.name);
    var l = try scene.fixture.load(gpa, fx);
    defer l.deinit(gpa);
    const h = try l.open(gpa, fx, "", "top.shcomp");
    const png = try cellImage(a, &l.p, h, .schematic, 800, 600);
    const info = try lcgf.png.info(png);
    try testing.expectEqual([2]u32{ 800, 600 }, .{ info.w, info.h });
    const px = try lcgf.png.decodeForTest(a, png);
    var lit: usize = 0;
    for (0..800 * 600) |i| lit += @intFromBool(px[i * 4] | px[i * 4 + 1] | px[i * 4 + 2] != 0);
    try testing.expect(lit > 2000);
}

test "refreshAll caches the cells the per-cell refresh does, and ensure fills a cell once" {
    const gpa = testing.allocator;
    const fx = &scene.fixture.FIXTURES[4];
    var l = try scene.fixture.load(gpa, fx);
    defer l.deinit(gpa);
    const h = try l.open(gpa, fx, "", "top.shcomp");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var all: scene.Symbols = .{};
    defer all.deinit(gpa);
    try all.refreshAll(gpa, arena.allocator(), &l.p, h);
    var oracle: scene.Symbols = .{};
    defer oracle.deinit(gpa);
    try scene.fixture.refreshSymbols(gpa, &l.p, h, &oracle);
    try testing.expectEqual(oracle.epoch, all.epoch);
    try testing.expectEqual(oracle.rows.items.len, all.rows.items.len);
    for (0..oracle.rows.items.len) |row| {
        const x = oracle.get(@intCast(row));
        const y = all.get(@intCast(row));
        try testing.expectEqual(x == null, y == null);
        if (x) |p| {
            const Line = std.meta.Elem(@TypeOf(p.lines.items));
            try testing.expectEqualSlices(Line, p.lines.items, y.?.lines.items);
        }
    }
    for (0..l.p.cells.rows.len) |row| {
        const ix: u32 = @intCast(row);
        try all.ensure(gpa, &l.p, ix);
        try testing.expectEqual(l.p.interface(ix) != null, all.get(ix) != null);
    }
    const filled = all.epoch;
    for (0..l.p.cells.rows.len) |row| try all.ensure(gpa, &l.p, @intCast(row));
    try testing.expectEqual(filled, all.epoch);
}

test "a camera picture is tiled past the frame limit and draws the grid under the drawing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prims: canvas.CanvasPrims = .{};
    // One px per 100 milli-units over 2100 x 40 px: a line across the tile seam at x = 2048.
    try prims.line(a, .{ .x0 = -100_000, .y0 = 0, .x1 = 100_000, .y1 = 0, .layer = 4 });
    const pal = canvas.Palette.xschemDark();
    const png = try cameraImage(a, &prims, .{
        .cam = .{ .cx = 0, .cy = 0, .scale = 0.01 },
        .w = 2100,
        .h = 40,
        .pal = &pal,
        .grid = 2_000,
    });
    const info = try lcgf.png.info(png);
    try testing.expectEqual(@as(u32, 2100), info.w);
    try testing.expectEqual(@as(u32, 40), info.h);
    const px = try lcgf.png.decodeForTest(a, png);
    const at = struct {
        fn f(p: []const u8, x: usize, y: usize) [3]u8 {
            return p[(y * 2100 + x) * 4 ..][0..3].*;
        }
    }.f;
    for ([_]usize{ 100, 2047, 2048, 2049, 2000 }) |x| {
        var lit = false;
        for (18..23) |y| lit = lit or !std.mem.eql(u8, &at(px, x, y), &.{ 0, 0, 0 });
        try testing.expect(lit);
    }
    // Grid: 2000 milli-units at 0.01 px each is 20 px; the dots are the grid colour.
    const gc = rgbOf(pal.grid);
    var dots: usize = 0;
    for (0..40) |y| for (0..2100) |x| {
        dots += @intFromBool(std.mem.eql(u8, &at(px, x, y), &gc));
    };
    try testing.expect(dots > 100);
    // A picture smaller than a tile and than SIDE_MIN draws at its own size.
    const cam: canvas.camera.Camera = .{ .cx = 0, .cy = 0, .scale = 0.01 };
    const small = try cameraImage(a, &prims, .{ .cam = cam, .w = 30, .h = 20, .pal = &pal });
    const si = try lcgf.png.info(small);
    try testing.expectEqual(@as(u32, 30), si.w);
    try testing.expectEqual(@as(u32, 20), si.h);
}
