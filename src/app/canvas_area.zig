//! The canvas area's presenters: the canvas model from the editor's scene and the gesture in
//! progress, the waves dock and the layout preview at the size their nodes had last frame, where
//! the canvas was laid out, and the window's last frame drawn again for `ui.screenshot`.

const std = @import("std");
const lcgf = @import("lcgf");
const lcgf_app = @import("lcgf_app");
const ui = @import("../entity/ui/ui.zig");
const editor = @import("../interactor/commands/editor.zig");
const wave = @import("../entity/wave/wave.zig");
const presenter_canvas = @import("../presenter/canvas/canvas.zig");
const presenter_editor = @import("../presenter/editor/contribution.zig");
const canvas = @import("../entity/canvas/canvas.zig");
const gui = @import("../view/gui/gui.zig");
const raster = @import("../presenter/raster/raster.zig");
const gesture_preview = @import("../gesture_preview.zig");
const theme_rows = @import("../theme_rows.zig");
const presenter_waves = @import("../presenter/waves/waves.zig");
const Dock = presenter_waves.dock;

const view = struct {
    const ui = gui.ui;
};
const Frame = lcgf.frame.Frame;
const Screen = @import("../app.zig").Screen;

/// `Ports.ui`'s grab: the window's last frame (`ui.screenshot`), drawn again offscreen in
/// software from the list the window showed (a GPU window has no pixels to read).
pub fn grabFrame(ctx: *anyopaque) ?raster.Pixels {
    const s: *Screen = @ptrCast(@alignCast(ctx));
    const list = s.shown orelse return null;
    const w: u32 = @intFromFloat(@round(s.shown_size[0] * s.shown_scale));
    const h: u32 = @intFromFloat(@round(s.shown_size[1] * s.shown_scale));
    if (w == 0 or h == 0) return null;
    const sw = lcgf.render_sw;
    s.shot.resize(s.gpa, sw.Framebuffer.len(w, h)) catch return null;
    var fb: sw.Framebuffer = .init(s.shot.items, w, h, .rgba8);
    const images = s.pictures.images(&s.images, s.icons.image());
    const labels = s.cm.scene.labels;
    raster.paint(s.gpa, &fb, list, images, labels, s.shown_scale, .rgb(0, 0, 0)) catch return null;
    return .{ .data = fb.pixels, .width = w, .height = h, .stride = fb.stride, .bgra = false };
}

/// Tests: the frames that drew the schematic with another camera than the editor had when they
/// ended, so one behind the input.
pub var drawn_late: u32 = 0;

/// How many canvas shape sets `list`, a frame of `s`, draws from. A GPU window holds `SETS_MAX` of
/// them.
pub fn shapeSets(s: *const Screen, list: *const lcgf.draw_list.DrawList) u32 {
    var seen: [16]*const lcgf.canvas.Instances = undefined;
    var n: u32 = 0;
    for (0..list.cmd_len) |i| {
        const k = switch (list.command(@intCast(i))) {
            .canvas => |k| k,
            else => continue,
        };
        const set = list.canvases[k].instances;
        const moved = !std.meta.eql(list.canvases[k].camera, s.cm.camera);
        const whole = list.canvases[k].ranges.ptr == &s.cm.ranges;
        drawn_late += @intFromBool(whole and moved);
        if (std.mem.indexOfScalar(*const lcgf.canvas.Instances, seen[0..n], set) != null) continue;
        std.debug.assert(n < seen.len);
        seen[n] = set;
        n += 1;
    }
    return n;
}

/// The sets a GPU window holds in a frame: LCGF's `canvas_batches`, which `lcgf_app` does not
/// let the app raise. One more draws nothing.
pub const SETS_MAX = 4;

/// Presents the canvas from the editor's scene, and gives it to the nodes frame `f` drew it with:
/// late, after interact, so the frame shows its own input's edits and camera.
pub fn presentCanvas(s: *Screen, f: *Frame, labels: lcgf_app.Labels) !void {
    const sc = &s.ed.scene;
    if (sc.built == null or s.ed.canvas.x1 <= s.ed.canvas.x0) return;
    std.debug.assert(s.ed.canvas.y1 >= s.ed.canvas.y0);
    sc.prims.stamp(&s.epochs);
    s.ed.hl.marks.stamp(&s.epochs); // the highlighted nets' wires (`highlight_cmd.zig`)
    s.ed.visual.tint.stamp(&s.epochs); // the visual diff's tint (`visual_draw.zig`)
    const pal = editor.export_cmd.viewPalette(&s.ed, s.ed.camera().scale);
    try s.sel.refresh(&s.ed, pal.color[canvas.layer.SEL], &s.epochs);
    try presenter_canvas.present(&s.cm, s.gpa, .{
        .prims = &sc.prims,
        .marks = &s.ed.hl.marks,
        .tint = &s.ed.visual.tint,
        .sel = if (s.sel.ready) &s.sel.marks else null,
        .palette = &pal,
        .cam = s.ed.camera(),
        .view = s.ed.canvas,
        .labels = labels,
        .move = switch (s.ed.g.tool) {
            .move => |mv| if (gesture_preview.turned(&s.ed)) null else .{
                @floatFromInt(@as(i64, mv.to[0]) - mv.from[0]),
                @floatFromInt(@as(i64, mv.to[1]) - mv.from[1]),
            },
            else => null,
        },
    });
    try s.cm.overlays.present(s.gpa, try overlayInput(s, &pal, labels));
    if (s.chrome.canvas) |nodes| gui.canvas.redraw(f, nodes, &s.cm);
}

/// The grid, the axes, the crosshair and the gesture in progress, for the canvas overlays.
fn overlayInput(
    s: *Screen,
    pal: *const canvas.Palette,
    labels: lcgf_app.Labels,
) !presenter_canvas.overlay.Input {
    const e = &s.ed;
    std.debug.assert(e.canvas.x1 > e.canvas.x0); // presentCanvas has checked the viewport
    const sel = pal.color[canvas.layer.SEL];
    const made = try gesture_preview.preview(s.arena.allocator(), &s.ed);
    var in: presenter_canvas.overlay.Input = .{
        .cam = e.camera(),
        .view = e.canvas,
        .grid = if (e.opts.show_grid) e.opts.grid else 0,
        // The grid colour faded so the drawing stays in front.
        .grid_color = if (pal.grid & 0xff == 0) 0 else (pal.grid & 0xffffff00) | 0x90,
        .axes = if (e.opts.grid_axes) (pal.color[canvas.layer.TEXT] & 0xffffff00) | 0x60 else 0,
        .aim = try aimAt(s),
        .aim_color = (sel & 0xffffff00) | 0xa0,
        .band_color = sel,
        .path_color = sel,
        .halo = s.ed.hl.wires.items,
        .halo_color = (pal.color[canvas.layer.HILITE] & 0xffffff00) | 0x60,
        .segs = made.segs,
        .seg_color = sel,
        .texts = made.texts,
        .labels = labels,
    };
    switch (e.g.tool) {
        .box => |b| in.band = .{ b.from, b.to },
        .zoom => |z| in.band = .{ z.from, z.to },
        .wire => |w| {
            const pts = try s.arena.allocator().alloc([2]i32, 3);
            const n = editor.finish.manhattanPoints(e, w.from, w.to, pts[0..3]);
            in.path = pts[0..n];
            in.path_color = pal.color[canvas.layer.WIRE];
        },
        .shape => |sh| if (sh.form == .line or sh.form == .poly) {
            const pts = try s.arena.allocator().alloc([2]i32, sh.pts.len + 1);
            @memcpy(pts[0..sh.pts.len], sh.pts);
            pts[sh.pts.len] = sh.to;
            in.path = pts;
        },
        else => {},
    }
    return in;
}

/// The crosshair at the snapped pointer (Options, Crosshair): `crosshair_px` each way, 0 across the
/// canvas; and a diamond on the pin or wire end nearest to it. None while the pointer is elsewhere.
fn aimAt(s: *Screen) ![]const [4]i32 {
    const e = &s.ed;
    const o = &e.opts;
    const x, const y = e.window_at;
    const v = e.canvas;
    const over = x >= v.x0 and x < v.x1 and y >= v.y0 and y < v.y1;
    if (!over or e.dialogs.modal()) return &.{};
    const p = e.pointerWorld();
    const px = 1 / e.camera().scale; // world units
    var out: std.ArrayList([4]i32) = try .initCapacity(s.arena.allocator(), 6);
    if (o.crosshair) {
        const wide = @max(v.width(), v.height());
        const side: f64 = if (o.crosshair_px == 0) wide else @floatFromInt(o.crosshair_px);
        const r = canvas.camera.satI32(side * px);
        out.appendAssumeCapacity(.{ p[0] -| r, p[1], p[0] +| r, p[1] });
        out.appendAssumeCapacity(.{ p[0], p[1] -| r, p[0], p[1] +| r });
    }
    if (o.snap_cursor) if (e.scene.nearestConn(p)) |q| {
        const r = canvas.camera.satI32(DIAMOND_PX * px);
        const at = [4][2]i32{
            .{ q[0] -| r, q[1] }, .{ q[0], q[1] -| r }, .{ q[0] +| r, q[1] }, .{ q[0], q[1] +| r },
        };
        for (at, 0..) |a, k| {
            const b = at[(k + 1) % 4];
            out.appendAssumeCapacity(.{ a[0], a[1], b[0], b[1] });
        }
    };
    return out.items;
}

/// Half a diagonal of the diamond on the nearest pin, px.
const DIAMOND_PX = 8;

/// The waves of the Results pane at the size their node had last frame, as the person looks at
/// them; a frame is owed while the dock lags the pointer or the size.
pub fn presentWaves(s: *Screen, f: *Frame) !void {
    const sim = &s.ed.sim;
    const v = &sim.wv;
    const plot = shownPlot(sim) orelse return s.wd.clear();
    const look = theme_rows.waves(&s.tables, &s.strings);
    if (s.ed.saves.pending.exports.waves) |path| try picture(s, plot, look, path);
    const r = nodeRect(s, f, "results.dock") orelse return s.wd.clear();
    const p = &s.chrome.wave;
    const drag = if (p.from) |from| if (from.middle) null else from.x else null;
    const in: Dock.Input = .{
        .plot = plot,
        .shown = sim.shown.items,
        .size = .{ r.x1 - r.x0, r.y1 - r.y0 },
        .x = v.x,
        .x_log = v.x_log,
        .y_log = v.is.y_log,
        .at = v.at,
        .hover = p.x,
        .band = if (drag) |from| .{ from, p.x orelse from } else null,
    };
    _ = try s.wd.present(s.gpa, sim.epoch, look, &.{in});
    const lags = in.size[0] == 0 or !std.meta.eql(p.x, s.waved);
    s.waved = p.x;
    if (lags) _ = lcgf.scheduler.timer(f, .from("sfy.waves"), 0.01, .once);
}

/// The size of a saved picture of the waves: a lane's height, and its width.
const PICTURE = [2]f32{ 960, 150 };

/// Draws the waves as they are looked at for `waves.save.svg`, for the export queue to write at
/// `path` (which it frees).
fn picture(s: *Screen, plot: *const wave.RawPlot, look: Dock.Look, path: []u8) !void {
    const q = &s.ed.saves.pending.exports;
    const v = &s.ed.sim.wv;
    const shown = s.ed.sim.shown.items;
    var d: Dock.Dock = .{};
    defer d.deinit(s.gpa);
    const lanes: f32 = @floatFromInt(shown.len * @as(usize, if (plot.complex) 2 else 1));
    const size = [2]f32{ PICTURE[0], 40 + PICTURE[1] * @min(lanes, Dock.LANES_MAX) };
    try d.build(s.gpa, .{
        .plot = plot,
        .shown = shown,
        .size = size,
        .x = v.x,
        .x_log = v.x_log,
        .y_log = v.is.y_log,
        .at = v.at,
    });
    q.waves = null;
    errdefer s.gpa.free(path);
    if (!d.ready) { // no number of these signals is finite
        s.gpa.free(path);
        return s.ed.say("nothing to draw in these signals");
    }
    var out: std.Io.Writer.Allocating = .init(s.gpa);
    errdefer out.deinit();
    presenter_waves.svg.write(&out.writer, &d, look, size) catch return error.OutOfMemory;
    try q.files.append(s.gpa, .{ .path = path, .bytes = try out.toOwnedSlice() });
}

/// The graphs of the docs page on screen, at the sizes their nodes had last frame.
pub fn presentGraphs(s: *Screen, f: *Frame) !void {
    const plots = s.ed.plots.plots.items;
    const some = for (plots) |*p| {
        if (p.data) |*data| break data;
    } else return s.gd.clear();
    var in: [gui.waves.DOCKS_MAX]Dock.Input = undefined;
    comptime std.debug.assert(in.len == editor.docs_plots.PLOTS_MAX);
    for (plots, in[0..plots.len]) |*p, *x| x.* = .{
        .plot = if (p.data) |*data| data else some, // no node, so no size: never drawn
        .shown = &.{},
        .size = .{ 0, 0 },
        .runs = p.runs,
    };
    const nodes = &s.tables.nodes;
    var lags = false;
    for (nodes.items(.kind), nodes.prop(.value), 0..) |kind, value, i| {
        if (kind != .graph) continue;
        const k = std.fmt.parseInt(usize, s.strings.get(value), 10) catch continue;
        if (k >= plots.len) continue;
        const r = f.lastRect(view.ui.idOf(&s.tables, @intCast(i)));
        in[k].size = .{ r.x1 - r.x0, r.y1 - r.y0 };
        lags = lags or r.x1 <= r.x0;
    }
    const look = theme_rows.waves(&s.tables, &s.strings);
    const packed_now = try s.gd.present(s.gpa, s.ed.plots.epoch, look, in[0..plots.len]);
    if (lags or packed_now) _ = lcgf.scheduler.timer(f, .from("sfy.graphs"), 0.01, .once);
}

/// The layout's picture as the workspace's camera sees it in the room its node had last frame; a
/// frame is owed while it lags. A comparison lies over the whole layout.
pub fn presentLayout(s: *Screen, f: *Frame) !void {
    const b = &s.ed.layout.b;
    const review = s.ed.layout.review != null;
    const flat = if (s.ed.layout.review) |*x|
        &x.flat
    else if (b.preview.flat) |*x| x else return s.lv.clear();
    const r = nodeRect(s, f, gui.canvas.LAYOUT) orelse return s.lv.clear();
    const under = if (review) if (b.preview.flat) |*x| x else null else null;
    var top = r.y0;
    for ([_][]const u8{ "view.switch", "view.switch.2", "layout.head", "layout.tools" }) |n| {
        const over = nodeRect(s, f, n) orelse continue;
        const inside = over.x0 >= r.x0 and over.x1 <= r.x1 and over.y0 >= r.y0 and over.y1 < r.y1;
        if (inside) top = @max(top, over.y1);
    }
    const y0 = @min(top + 10, r.y1);
    const room: @TypeOf(b.room) = .{ .x0 = r.x0, .y0 = y0, .x1 = r.x1, .y1 = r.y1 };
    if (room.width() < 24 or room.height() < 24) return s.lv.clear();
    const marks = if (review) &.{} else try b.marks(s.arena.allocator());
    const packed_now = try s.lv.present(s.gpa, flat, under, .{
        .net = if (review) "" else b.net.get(),
        .epoch = b.epoch,
        .review = review,
        .marks = marks,
        .under_scale = if (s.ed.layout.review) |*x| if (under) |u| u.dbu / x.dbu else 1 else 1,
    });
    // It was laid out for where the node lay last frame, which may have moved in this one.
    const lags = packed_now or !std.meta.eql(room, b.room);
    if (lags) _ = lcgf.scheduler.timer(f, .from("sfy.layout"), 0.01, .once);
    b.room = room;
    switch (b.follow) {
        .all => b.cam.fit(room, s.lv.bounds),
        .marks => b.cam.fit(room, around(marks, s.lv.bounds)),
        .person => {},
    }
    const m = room.center();
    s.lv.shot = .{
        .center = .{ b.cam.cx, b.cam.cy },
        .at = .{ m[0] - r.x0, m[1] - r.y0 },
        .scale = b.cam.scale,
    };
}

/// The wheel zooms the layout's picture around the pointer, a drag moves it.
pub fn layoutPointer(s: *Screen, p: view.ui.Pointer) void {
    const b = &s.ed.layout.b;
    switch (p) {
        .wheel => |w| b.zoom(w.at, w.dy),
        .down => |d| b.drag = d.at,
        .move => |at| {
            if (std.meta.eql(at, b.drag)) return;
            b.pan(at[0] - b.drag[0], at[1] - b.drag[1]);
            b.drag = at;
        },
        .up => {},
    }
    s.ed.flags.status_stale = true; // the next frame shows it
}

/// The box of `marks` with some of the layout around it, a sixteenth of it on each side at least,
/// so the place of a small one is told, and never more than all of it.
fn around(marks: []const [4]i32, all: [4]i32) [4]i32 {
    if (marks.len == 0) return all;
    var b = marks[0];
    for (marks) |m| b = .{
        @min(b[0], m[0]), @min(b[1], m[1]), @max(b[2], m[2]), @max(b[3], m[3]),
    };
    const wide = @max(b[2] -| b[0], b[3] -| b[1], (all[2] -| all[0]) >> 4, (all[3] -| all[1]) >> 4);
    return .{
        @max(b[0] -| wide, @min(b[0], all[0])), @max(b[1] -| wide, @min(b[1], all[1])),
        @min(b[2] +| wide, @max(b[2], all[2])), @min(b[3] +| wide, @max(b[3], all[3])),
    };
}

/// Where node `name` was laid out last frame; null when the composed tables lack it.
pub fn nodeRect(s: *const Screen, f: *Frame, name: []const u8) ?lcgf.types.Rect {
    const sym = s.strings.find(name) orelse return null;
    const i = s.tables.nodes.find(sym) orelse return null;
    return f.lastRect(view.ui.idOf(&s.tables, i));
}

/// Where the canvas cell was laid out last frame: the camera's view.
pub fn trackCanvas(s: *Screen, f: *Frame) void {
    const r = nodeRect(s, f, "canvas") orelse return;
    editor.canvas_ops.resize(&s.ed, .{ .x0 = r.x0, .y0 = r.y0, .x1 = r.x1, .y1 = r.y1 });
}

/// Where the main area was laid out last frame, the pointer, and the half it was pressed in,
/// which takes the keyboard. The halves' divider starts in the middle when they turn.
pub fn trackWork(s: *Screen, f: *Frame) void {
    const e = &s.ed;
    const in = f.in;
    std.debug.assert(std.math.isFinite(in.pointer[0]));
    std.debug.assert(std.math.isFinite(in.pointer[1]));
    e.window_at = in.pointer;
    const panes = editor.work_cmd.seen(e) orelse return;
    if (nodeRect(s, f, "work")) |r| {
        e.area = .{ .x0 = r.x0, .y0 = r.y0, .x1 = r.x1, .y1 = r.y1 };
        // One more or one less half has room now: the panes are written again.
        const now = editor.work_cmd.seen(e).?;
        if (now.ptr != panes.ptr or now.len != panes.len) e.flags.ui_stale = true;
    }
    const tight = presenter_editor.work.tight(e);
    var least: f64 = std.math.inf(f64);
    for (panes) |p| {
        const r = nodeRect(s, f, presenter_editor.work.nodeOf(p)) orelse continue;
        if (r.x1 > r.x0) least = @min(least, r.x1 - r.x0);
    }
    if (std.math.isFinite(least)) e.narrowest = least;
    if (presenter_editor.work.tight(e) != tight) e.flags.ui_stale = true;
    const tab = e.session.tabs.area().?;
    const ch = &s.chrome;
    if (tab.two and @intFromBool(tab.stacked) != ch.stacked) {
        if (s.strings.find("work")) |id| ch.keep(id, 0);
        ch.resized = true;
        ch.stacked = @intFromBool(tab.stacked);
    }
    if (!ch.ptr.down() or e.dialogs.modal() or ch.menus_was > 0) return;
    for (panes) |p| {
        const r = nodeRect(s, f, presenter_editor.work.nodeOf(p)) orelse continue;
        const x, const y = in.pointer;
        if (x < r.x0 or x >= r.x1 or y < r.y0 or y >= r.y1) continue;
        return editor.work_cmd.press(e, p);
    }
}

/// The plot the Results pane's dock draws: the opened raw file's shown plot, when it read and a
/// signal of it has a trace.
fn shownPlot(sim: *const editor.sim_state.Sim) ?*const wave.RawPlot {
    if (sim.waves_job == null or sim.waves_note.items.len > 0) return null;
    if (sim.plots.items.len == 0 or sim.shown.items.len == 0) return null;
    return &sim.plots.items[@min(sim.plot, sim.plots.items.len - 1)];
}
