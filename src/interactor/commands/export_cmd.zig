//! File → Image export, Export project and Import project. The writers are `exports` (SVG, EPS, PDF
//! over the scene's canvas tables); this file picks the drawing (whole, selection, visible area),
//! the look (`opts` and the view palette), the file name, and queues the bytes. The editor does no
//! I/O: files wait in `Queue` for the pump (`answer`, with `io`), which writes them and says
//! `exported <path>`; PNGs wait for the window app's raster (`src/export_png.zig`); the
//! hierarchical PDF opens the cells below the active one in the pump. A refusal is the status line;
//! allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const canvas = @import("../../entity/canvas/canvas.zig");
const commands = @import("../../entity/commands/cmd.zig");
const doc = @import("../../entity/doc/doc.zig");
const exports = @import("../../entity/exports/exports.zig");
const platform = @import("../platform/platform.zig");
const scene = @import("../../entity/scene/scene.zig");
const ed = @import("editor.zig");
const hier = @import("export_hier.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;
const DocHandle = doc.open.DocHandle;

/// Margin of a whole-drawing export, milli-units (10 units).
const PAD = 10 * scene.UNIT;
/// Longest side of a PNG, px (`raster.IMAGE_MAX`).
pub const PNG_MAX_PX = 16_384;
/// A file for the pump to write (`gpa`-owned).
pub const File = struct { path: []u8, bytes: []u8 };

/// A PNG for the window app to draw (`gpa`-owned `path`): `w` x `h` px through `cam` (the
/// world point at the centre, device px per milli-unit) in `pal`, with the grid of pitch
/// `grid` milli-units when positive.
const Png = struct {
    path: []u8,
    cam: canvas.camera.Camera,
    w: u32,
    h: u32,
    pal: canvas.Palette,
    grid: i32,
};

/// A hierarchical PDF for the pump to build: the cells below `top` need reading first.
const Hier = struct { path: []u8, top: DocHandle };

/// What the pump is asked to write.
pub const Queue = struct {
    files: std.ArrayList(File) = .empty,
    pngs: std.ArrayList(Png) = .empty,
    hier: std.ArrayList(Hier) = .empty,
    /// The picture of the waves shown, for the window app to draw (`app/canvas_area.zig`): where
    /// it goes.
    waves: ?[]u8 = null,
    /// Export project: pack the project into `.schemify/export/<name>.zip`.
    project: bool = false,

    /// Frees every row.
    pub fn deinit(q: *Queue, gpa: Allocator) void {
        for (q.files.items) |f| {
            gpa.free(f.path);
            gpa.free(f.bytes);
        }
        for (q.pngs.items) |p| gpa.free(p.path);
        for (q.hier.items) |h| gpa.free(h.path);
        if (q.waves) |x| gpa.free(x);
        q.files.deinit(gpa);
        q.pngs.deinit(gpa);
        q.hier.deinit(gpa);
        q.* = undefined;
    }

    /// Whether the pump has something to do.
    pub fn busy(q: *const Queue) bool {
        return q.files.items.len > 0 or q.pngs.items.len > 0 or q.hier.items.len > 0 or q.project;
    }
};

/// Whether `cmd` is an export or the project import.
pub fn owns(cmd: Cmd) bool {
    return switch (cmd) {
        .export_png,
        .export_png_full,
        .export_svg,
        .export_pdf,
        .export_pdf_full,
        .export_pdf_hier,
        .export_eps,
        .export_project,
        => true,
        else => false,
    };
}

/// Runs export `cmd` on the shown document `h` with `arg` (the file, else
/// `.schemify/export/<cell>.<ext>`). Returns whether anything visible changed.
pub fn run(e: *Editor, h: DocHandle, cmd: Cmd, arg: []const u8) Allocator.Error!bool {
    assert(owns(cmd));
    assert(e.opts.png_scale > 0);
    switch (cmd) {
        .export_project => e.saves.pending.exports.project = true,
        .export_png, .export_png_full => try png(e, h, cmd, arg),
        .export_pdf_hier => try queueHier(e, h, arg),
        else => try vector(e, h, cmd, arg),
    }
    return true;
}

/// What the canvas and the exports draw with under a camera of `scale`: the theme's palette
/// (`Editor.canvas_palette`, set by the app) with the user's layer colours, hidden layers, dimming,
/// the fill switch and the line width, which with `variable_width` is a unit's at that zoom, from
/// half to four times its own.
pub fn viewPalette(e: *const Editor, scale: f64) canvas.Palette {
    assert(e.opts.width_tenths >= 1);
    var p = e.canvas_palette;
    for (e.layer_colors.items) |lc| {
        if (lc[0] < canvas.LAYERS) p.color[lc[0]] = (lc[1] << 8) | 0xff;
        if (lc[0] == canvas.layer.GRID) p.grid = p.color[lc[0]];
        if (lc[0] == canvas.layer.BG) p.background = p.color[lc[0]];
    }
    const probing = e.opts.only_probes and e.hl.keys.items.len > 0;
    const dim: u32 = if (probing) 70 else e.opts.dim;
    if (dim > 0) dimToward(&p, dim);
    var l: u5 = 0;
    while (l < 22) : (l += 1) { // USER_LAYERS
        if (e.opts.hidden & (@as(u22, 1) << l) == 0) continue;
        p.color[l] &= ~@as(u32, 0xff);
        if (l == canvas.layer.GRID) p.grid &= ~@as(u32, 0xff);
    }
    // A junction and a bus are wires.
    p.color[canvas.layer.JUNCTION] = p.color[canvas.layer.WIRE];
    p.color[canvas.layer.BUS] = p.color[canvas.layer.WIRE];
    if (!e.opts.fill) p.fill = 0;
    var w = @as(f32, @floatFromInt(e.opts.width_tenths)) / 10.0;
    if (e.opts.variable_width) w *= @floatCast(std.math.clamp(scale * scene.UNIT, 0.5, 4.0));
    for (&p.width) |*x| x.* *= w;
    return p;
}

/// Mixes every layer colour `dim` percent toward the background (the highlight layer and
/// the background layer stay bright).
fn dimToward(p: *canvas.Palette, dim: u32) void {
    const bg = p.background;
    for (&p.color, 0..) |*c, l| {
        if (l == canvas.layer.HILITE or l == 0) continue;
        var out: u32 = c.* & 0xff;
        inline for ([_]u5{ 24, 16, 8 }) |shift| {
            const a: f64 = @floatFromInt((c.* >> shift) & 0xff);
            const b: f64 = @floatFromInt((bg >> shift) & 0xff);
            const mix = a + (b - a) * @as(f64, @floatFromInt(dim)) / 100.0;
            const m: u32 = @intFromFloat(@round(mix));
            out |= m << shift;
        }
        c.* = out;
    }
}

fn look(e: *const Editor) exports.Look {
    return .{
        .palette = viewPalette(e, e.camera().scale),
        .color = e.opts.export_color,
        .transparent = e.opts.export_transparent,
    };
}

fn page(e: *const Editor) exports.Page {
    return .{ .paper = e.opts.export_page.paper, .portrait = e.opts.export_page.portrait };
}

/// Where an export goes: `arg` (absolute, or under the project root), else
/// `<root>/.schemify/export/<cell>.<ext>`. `a`-owned.
fn exportPath(
    e: *const Editor,
    a: Allocator,
    h: DocHandle,
    arg: []const u8,
    ext: []const u8,
) ![]u8 {
    assert(ext.len > 0);
    assert(std.mem.indexOfScalar(u8, ext, '.') == null);
    const given = std.mem.trim(u8, arg, " \t\r\n");
    if (given.len > 0) return std.fs.path.resolve(a, &.{ e.session.root, given });
    const file = std.fs.path.basename(e.session.docs.pathOf(h) orelse "untitled");
    const dot = std.mem.lastIndexOfScalar(u8, file, '.') orelse file.len;
    const stem = if (dot == 0) file else file[0..dot];
    const name = try std.fmt.allocPrint(a, "{s}.{s}", .{ stem, ext });
    return std.fs.path.join(a, &.{ e.session.root, ".schemify", "export", name });
}

/// The visible canvas area in world milli-units.
fn viewWorldRect(e: *const Editor) [4]i32 {
    const cam = e.camera();
    const a = cam.toWorld(e.canvas, e.canvas.x0, e.canvas.y0);
    const b = cam.toWorld(e.canvas, e.canvas.x1, e.canvas.y1);
    return .{
        i32Of(@min(a[0], b[0])),
        i32Of(@min(a[1], b[1])),
        i32Of(@max(a[0], b[0])),
        i32Of(@max(a[1], b[1])),
    };
}

fn i32Of(v: f64) i32 {
    if (std.math.isNan(v)) return 0;
    return @intFromFloat(std.math.clamp(@round(v), -2147483648.0, 2147483647.0));
}

/// The world box of `prims` padded for export, null when nothing is drawn.
fn boxOf(prims: *const canvas.CanvasPrims) ?[4]i32 {
    const b = exports.bounds(prims) orelse return null;
    return exports.padded(b, PAD);
}

/// The scene's primitives of the selected objects, or null with nothing selected.
fn selection(e: *Editor) Allocator.Error!?canvas.CanvasPrims {
    if (e.selected().len == 0) return null;
    const keep = try e.gpa.alloc(bool, e.scene.objs.len());
    defer e.gpa.free(keep);
    @memset(keep, false);
    for (e.selected()) |k| if (e.scene.find(k)) |o| {
        keep[o] = true;
    };
    var owner: [6][]const u32 = undefined;
    for (&owner, e.scene.owner) |*o, col| o.* = col.items;
    return try exports.subset(e.gpa, &e.scene.prims, owner, keep);
}

/// A drawing to write: the table and the world box it is fitted to (null: nothing drawn).
const Pick = struct { prims: *const canvas.CanvasPrims, box: ?[4]i32 };

/// What `cmd` draws: the whole scene padded, the selection when there is one (EPS, PDF), or the
/// visible area (PDF of no selection).
fn pick(e: *const Editor, cmd: Cmd, chosen: ?*const canvas.CanvasPrims) Pick {
    const whole = boxOf(&e.scene.prims);
    const sel = if (chosen) |c| boxOf(c) else null;
    return switch (cmd) {
        .export_svg, .export_pdf_full => .{ .prims = &e.scene.prims, .box = whole },
        .export_eps => if (chosen) |c|
            .{ .prims = c, .box = sel }
        else
            .{ .prims = &e.scene.prims, .box = whole },
        .export_pdf => if (chosen) |c|
            .{ .prims = c, .box = sel }
        else
            .{ .prims = &e.scene.prims, .box = viewWorldRect(e) },
        else => unreachable,
    };
}

fn vector(e: *Editor, h: DocHandle, cmd: Cmd, arg: []const u8) Allocator.Error!void {
    var chosen = try selection(e);
    defer if (chosen) |*c| c.deinit(e.gpa);
    const p = pick(e, cmd, if (chosen) |*c| c else null);
    const box = p.box orelse return e.say("export: nothing to export");
    assert(box[0] <= box[2]);
    assert(box[1] <= box[3]);
    const lk = look(e);
    const ext = if (cmd == .export_svg) "svg" else if (cmd == .export_eps) "eps" else "pdf";
    const out = switch (cmd) {
        .export_svg => try exports.svg(e.gpa, p.prims, box, lk),
        .export_eps => try exports.eps(e.gpa, p.prims, box, lk, page(e)),
        else => try exports.pdf(e.gpa, &.{.{ .prims = p.prims, .bounds = box }}, lk, page(e)),
    };
    errdefer e.gpa.free(out);
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const path = try e.gpa.dupe(u8, try exportPath(e, arena.allocator(), h, arg, ext));
    errdefer e.gpa.free(path);
    try e.saves.pending.exports.files.append(e.gpa, .{ .path = path, .bytes = out });
}

fn queueHier(e: *Editor, h: DocHandle, arg: []const u8) Allocator.Error!void {
    assert(e.saves.pending.exports.hier.items.len < 1 << 16);
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const path = try e.gpa.dupe(u8, try exportPath(e, arena.allocator(), h, arg, "pdf"));
    errdefer e.gpa.free(path);
    try e.saves.pending.exports.hier.append(e.gpa, .{ .path = path, .top = h });
}

/// The pixel size and world box of a PNG: the visible canvas, or the whole drawing at one
/// pixel per schematic unit; both times the PNG scale. Null (said) when there is none.
const PngSize = struct { cam: canvas.camera.Camera, w: u32, h: u32 };

/// The camera and pixel size of a PNG: the visible canvas, or the whole drawing at one pixel
/// per schematic unit; both times the PNG scale. Null (said) when there is none.
fn pngSize(e: *Editor, full: bool) Allocator.Error!?PngSize {
    const k = @as(f64, @floatFromInt(e.opts.png_scale)) / 100.0;
    assert(k > 0);
    var cam = e.camera();
    var own = [2]f64{ @round(e.canvas.x1 - e.canvas.x0), @round(e.canvas.y1 - e.canvas.y0) };
    if (full) {
        const b = exports.bounds(&e.scene.prims) orelse {
            try e.say("export: nothing to export");
            return null;
        };
        const box = exports.padded(b, PAD);
        const u: f64 = scene.UNIT;
        own = .{
            @ceil(@as(f64, @floatFromInt(@as(i64, box[2]) - box[0])) / u),
            @ceil(@as(f64, @floatFromInt(@as(i64, box[3]) - box[1])) / u),
        };
        cam = .{
            .cx = (@as(f64, @floatFromInt(box[0])) + @as(f64, @floatFromInt(box[2]))) / 2,
            .cy = (@as(f64, @floatFromInt(box[1])) + @as(f64, @floatFromInt(box[3]))) / 2,
            .scale = 1.0 / u,
        };
    }
    const px = [2]f64{ @round(own[0] * k), @round(own[1] * k) };
    if (own[0] < 1 or own[1] < 1 or px[0] < 1 or px[1] < 1) {
        try e.say("export: the canvas has no drawable area");
        return null;
    }
    if (px[0] > PNG_MAX_PX or px[1] > PNG_MAX_PX) {
        try e.sayf(
            "export: a {d} × {d} px image is over {d} px a side: " ++
                "lower the PNG scale (options.png_export_scale)",
            .{ px[0], px[1], PNG_MAX_PX },
        );
        return null;
    }
    cam.scale *= k;
    return .{ .cam = cam, .w = @intFromFloat(px[0]), .h = @intFromFloat(px[1]) };
}

fn png(e: *Editor, h: DocHandle, cmd: Cmd, arg: []const u8) Allocator.Error!void {
    const size = try pngSize(e, cmd == .export_png_full) orelse return;
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const path = try e.gpa.dupe(u8, try exportPath(e, arena.allocator(), h, arg, "png"));
    errdefer e.gpa.free(path);
    const k = @as(f64, @floatFromInt(e.opts.png_scale)) / 100.0;
    var pal = viewPalette(e, size.cam.scale / k);
    for (&pal.width) |*x| x.* *= @floatCast(k); // at twice the pixels a line is as thick
    try e.saves.pending.exports.pngs.append(e.gpa, .{
        .path = path,
        .cam = size.cam,
        .w = size.w,
        .h = size.h,
        .pal = pal,
        .grid = if (e.opts.show_grid) e.opts.grid else 0,
    });
}

/// The pump's part (`chores.answer`, with `io`): writes the queued files, builds the
/// hierarchical PDFs, packs the project; each says `exported <path>` or `export: <why>`.
pub fn answer(e: *Editor, io: std.Io) Allocator.Error!void {
    const q = &e.saves.pending.exports;
    assert(q.files.items.len <= 1 << 16);
    while (q.files.pop()) |f| {
        defer e.gpa.free(f.path);
        defer e.gpa.free(f.bytes);
        try written(e, io, f.path, f.bytes);
    }
    while (q.hier.pop()) |j| {
        defer e.gpa.free(j.path);
        var arena: std.heap.ArenaAllocator = .init(e.gpa);
        defer arena.deinit();
        const bytes = try hier.pdf(e, io, arena.allocator(), j.top, look(e), page(e));
        try written(e, io, j.path, bytes orelse continue);
    }
    if (q.project) {
        q.project = false;
        var arena: std.heap.ArenaAllocator = .init(e.gpa);
        defer arena.deinit();
        switch (try platform.project.exportProject(io, arena.allocator(), e.session.root)) {
            .ok => |p| try e.sayf("exported project {s}", .{p}),
            .err => |m| try e.sayf("export project: {s}", .{m}),
        }
    }
}

/// Writes `bytes` at `path` and says so.
pub fn written(e: *Editor, io: std.Io, path: []const u8, bytes: []const u8) Allocator.Error!void {
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    if (try platform.project.exportBytes(io, arena.allocator(), path, bytes)) |m| {
        return e.sayf("export: {s}", .{m});
    }
    try e.sayf("exported {s}", .{path});
}
