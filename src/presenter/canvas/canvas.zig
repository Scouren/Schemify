//! The canvas presenter: the scene's primitive table and selection marks → LCGF instance rows
//! (`pack.zig`), the drawn palette and the pens the rows use → LCGF's palette rows, the camera →
//! LCGF's camera. Pure: reads `*const` entity tables and writes only its `Model`; an unchanged
//! table, palette and camera do no work (idle frames pack nothing). The view draws the model with
//! `Frame.canvas`; the host uploads the dirty instance ranges, and `present` takes the previous
//! frame's dirty marks off first (LCGF's `clearDirty` contract: once per frame, after every
//! renderer drew).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const lcgf = @import("lcgf");
const canvas = @import("../../entity/canvas/canvas.zig");

/// Canvas table → LCGF instance rows.
pub const pack = @import("pack.zig");
/// The grid under the scene and the gesture previews over it.
pub const overlay = @import("overlay.zig");

const camera = canvas.camera;
const LAYERS = canvas.LAYERS;
const Pen = pack.Pen;

/// What the view draws: the instance rows, the palette rows, the camera and the ranges.
pub const Model = struct {
    scene: pack.Pack = .{},
    layers: [pack.PENS]lcgf.canvas.Layer = @splat(.of(.{ .visible = false })),
    palette: lcgf.canvas.Palette = .{ .layers = &.{} },
    camera: lcgf.canvas.Camera = .{},
    ranges: [1]lcgf.canvas.Range = .{.{ .first = 0, .count = 0 }},
    /// Canvas background, rgba8 as LCGF's `Color` bits.
    background: u32 = 0,
    /// Where the marks tables (`Input.marks`, `Input.sel`) stood at the last `mark`.
    marks_cursors: [3]canvas.Cursor = @splat(.{}),
    /// Drawn with `camera` and `overlay.PENS`: `under` before the scene, `over` after.
    overlays: overlay.Overlays = .{},
    /// A move in progress (`Input.move`): the selection's rows of `scene`, drawn again with
    /// `ghost_camera` (the camera shifted by the move), so the objects follow the pointer.
    ghost: std.ArrayList(lcgf.canvas.Range) = .empty,
    ghost_camera: lcgf.canvas.Camera = .{},

    /// Frees the instance rows.
    pub fn deinit(m: *Model, gpa: Allocator) void {
        m.ghost.deinit(gpa);
        m.overlays.deinit(gpa);
        m.scene.deinit(gpa);
        m.* = undefined;
    }
};

/// The tables a frame of the canvas is presented from.
pub const Input = struct {
    prims: *const canvas.CanvasPrims,
    marks: ?*const canvas.Marks = null,
    /// The visual diff's tint on the objects it changed, painted over `marks`.
    tint: ?*const canvas.Marks = null,
    /// The selection's marks, painted over `marks`.
    sel: ?*const canvas.Marks = null,
    palette: *const canvas.Palette,
    cam: camera.Camera,
    /// The canvas rect, logical px (the camera's view).
    view: camera.Rect,
    /// The window's label maker: labels in its fonts when it has them, else bundled-font
    /// glyphs (the default, and every headless run).
    labels: @import("lcgf_app").Labels = .{},
    /// A move in progress: its offset in world units; `sel`'s rows are drawn there too.
    move: ?[2]f64 = null,
};

/// Brings `m` up to date with `in`. Cost O(changed rows) after the first frame; O(1) when
/// nothing changed.
pub fn present(m: *Model, gpa: Allocator, in: Input) !void {
    if (m.scene.ready) m.scene.shapes.clearDirty();
    m.scene.labels = in.labels;
    const repacked = !m.scene.ready or !in.prims.changesSince(&m.scene.cursor).isEmpty();
    try m.scene.pack(gpa, in.prims, in.palette.fill);
    const tables = [3]?*const canvas.Marks{ in.marks, in.tint, in.sel };
    var moved = false;
    var live: [3]*const canvas.Marks = undefined;
    var n: usize = 0;
    for (tables, 0..) |maybe, k| if (maybe) |t| {
        moved = moved or !t.changesSince(&m.marks_cursors[k]).isEmpty();
        live[n] = t;
        n += 1;
    };
    if (moved or repacked) {
        try m.scene.mark(gpa, live[0..n]);
        for (tables, 0..) |maybe, k| if (maybe) |t| {
            m.marks_cursors[k] = t.cursor();
        };
    }
    const pens = m.scene.pensInUse();
    paletteRows(m.layers[0..pens.len], in.palette, pens);
    m.palette = .{ .layers = m.layers[0..pens.len] };
    m.background = @byteSwap(in.palette.background);
    m.camera = cameraOf(in.cam, in.view);
    m.ranges = .{.{ .first = 0, .count = m.scene.shapes.len }};
    // The runs hold while a move goes on: only its offset changes.
    if (in.move == null or in.sel == null or moved or repacked) m.ghost.clearRetainingCapacity();
    if (in.move) |d| if (in.sel) |sel| {
        if (m.ghost.items.len == 0) try m.scene.runsOf(gpa, sel, &m.ghost);
        var c = in.cam;
        c.cx -= d[0];
        c.cy -= d[1];
        m.ghost_camera = cameraOf(c, in.view);
    };
    assert(m.palette.layers.len >= LAYERS);
    assert(m.scene.ready);
}

/// LCGF palette rows, one per pen: its layer's colour byte-swapped to rgba8 in memory order (the
/// fill colour the stroke's, fills on: the rows bake which shapes fill, alpha 0 hidden), the
/// layer's width `weight` times (logical px, a hairline at any zoom), dashes `2 * dash` px on and
/// off.
pub fn paletteRows(out: []lcgf.canvas.Layer, p: *const canvas.Palette, pens: []const Pen) void {
    assert(p.fill >> LAYERS == 0);
    assert(out.len == pens.len);
    for (out, pens) |*l, pen| {
        const c = p.color[pen.layer];
        const rgba: lcgf.types.Color = @bitCast(@byteSwap(c));
        const dash: f32 = @floatFromInt(2 * @as(u32, pen.dash));
        l.* = .of(.{
            .stroke = rgba,
            .fill = rgba,
            .width = p.width[pen.layer] * @as(f32, @floatFromInt(pen.weight)),
            .dash = .{ dash, dash },
            .fill_on = true,
            .visible = c & 0xff != 0,
        });
    }
}

/// LCGF's camera for a canvas rect `view` showing world point `(cx, cy)` at its centre: the integer
/// part of the centre is the origin, its fraction is in the offset, so f32 only holds distances
/// from the origin.
pub fn cameraOf(c: camera.Camera, view: camera.Rect) lcgf.canvas.Camera {
    assert(c.scale > 0);
    const fx = @floor(c.cx);
    const fy = @floor(c.cy);
    const out: lcgf.canvas.Camera = .{
        .origin = .{ camera.satI64(fx), camera.satI64(fy) },
        .scale = @floatCast(c.scale),
        .offset = .{
            @floatCast(view.width() / 2 - (c.cx - fx) * c.scale),
            @floatCast(view.height() / 2 - (c.cy - fy) * c.scale),
        },
    };
    assert(std.math.isFinite(out.scale));
    return out;
}
