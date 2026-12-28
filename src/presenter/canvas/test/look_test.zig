//! The canvas look, pinned: the editor states drawn
//! through the presenter and LCGF's `sw` back end into tests/fixtures/canvas_sw/*.png: the inverter
//! buffer in xschem dark and in the Modern theme's dark and light canvas with its first instance
//! selected (the selection colour over the scene), a primitive's symbol, and the core symbol sheet.
//! Palettes are the Modern theme's canvas tokens
//! (`builtin/default-ui/themes/modern/modern.records`). Pixels differ from the lavapipe goldens by
//! decision (LCGF's canvas shader). A missing golden is written (blessed) and the test is skipped;
//! delete it to re-bless, then look at it.
// tidy: allow-file(missing-assertion) golden comparison: expect* are the checks

const std = @import("std");
const testing = std.testing;
const lcgf = @import("lcgf");
const canvas = @import("../../../entity/canvas/canvas.zig");
const scene = @import("../../../entity/scene/scene.zig");
const replay = @import("lcgf_app").replay;
const presenter = @import("../canvas.zig");

const gpa = testing.allocator;
const W = replay.width;
const H = replay.height;
const DIR = "tests/fixtures/canvas_sw/";

/// The app the smoke host runs: one canvas node filling the window.
const App = struct {
    m: *const presenter.Model,
    rows: [2 * 64]lcgf.draw_list.CanvasDraw = undefined,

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

/// The Modern theme's canvas colours (`canvas.dark.*` / `canvas.light.*`): background, wire,
/// text, symbol, pin, grid, selection.
fn modern(light: bool) canvas.Palette {
    var st: canvas.Styles = .{};
    const sel: u32 = if (light) 0x000000ff else 0xffffffff;
    const c = if (light)
        [6]u32{ 0xf4f1eaff, 0x1f5fa8ff, 0x1e2126ff, 0x2e7d32ff, 0xc62828ff, 0xd6d2c8ff }
    else
        [6]u32{ 0x16181cff, 0x4f8fc9ff, 0xd0d3d8ff, 0x8fb84aff, 0xe5534bff, 0x2e3138ff };
    for ([_]usize{ 0, 1, 3, 4, 5 }, c[0..5]) |l, v| st.layer[l] = v;
    st.grid = c[5];
    st.sel = sel;
    return canvas.Palette.themed(&st).palette;
}

const Spec = struct {
    name: []const u8,
    fixture: usize,
    lib: []const u8 = "",
    file: []const u8,
    view: scene.View = .schematic,
    pal: canvas.Palette,
    /// Select the first instance (its primitives take the palette's selection colour).
    select: bool = false,
};

/// Renders `sp`: RGBA bytes (W x H), the camera fitted as the editor fits.
fn render(a: std.mem.Allocator, sp: Spec) ![]u8 {
    const fx = &scene.fixture.FIXTURES[sp.fixture];
    var l = try scene.fixture.load(gpa, fx);
    defer l.deinit(gpa);
    const h = try l.open(gpa, fx, sp.lib, sp.file);
    var syms: scene.Symbols = .{};
    defer syms.deinit(gpa);
    try scene.fixture.refreshSymbols(gpa, &l.p, h, &syms);
    var sc: scene.Scene = .{};
    defer sc.deinit(gpa);
    try scene.build(&sc, gpa, .{ .project = &l.p, .h = h, .syms = &syms }, sp.view);
    var epochs: u64 = 0;
    sc.prims.stamp(&epochs);
    const view: canvas.camera.Rect = .{ .x0 = 0, .y0 = 0, .x1 = W, .y1 = H };
    var cam = canvas.camera.Camera.default;
    const pad = 20 * scene.UNIT;
    const e = sc.extent;
    cam.fit(view, .{ e[0] - pad, e[1] - pad, e[2] + pad, e[3] + pad });
    var marks: canvas.Marks = .{};
    defer marks.deinit(gpa);
    if (sp.select) try selectFirstInstance(&sc, &marks, sp.pal.color[canvas.layer.SEL], &epochs);
    var m: presenter.Model = .{};
    defer m.deinit(gpa);
    try presenter.present(&m, gpa, .{
        .prims = &sc.prims,
        .sel = if (sp.select) &marks else null,
        .palette = &sp.pal,
        .cam = cam,
        .view = view,
    });
    var app: App = .{ .m = &m };
    const s = try replay.run(&app, "frame\nviewport 800 600\n");
    const out = try a.alloc(u8, W * H * 4);
    for (0..H) |y| for (0..W) |x| {
        const c: [4]u8 = @bitCast(s.at(@intCast(x), @intCast(y)));
        out[(y * W + x) * 4 ..][0..4].* = c;
    };
    return out;
}

/// What the app's `sel_marks.zig` builds for a selection of the scene's first instance.
fn selectFirstInstance(sc: *scene.Scene, out: *canvas.Marks, color: u32, epochs: *u64) !void {
    var sel: scene.Selected = .{};
    defer sel.deinit(gpa);
    const keys = sc.objs.keys();
    var first: ?u32 = null;
    for (keys, 0..) |k, i| {
        if (k.table() == .instances) {
            first = @intCast(i);
            break;
        }
    }
    try testing.expect(first != null);
    try sel.set(gpa, sc.objs.len(), &.{first.?});
    var rows: std.ArrayList(scene.select.PrimRow) = .empty;
    defer rows.deinit(gpa);
    try scene.selectedPrims(sc, gpa, &sel, &rows);
    try testing.expect(rows.items.len > 0);
    try scene.marks(gpa, rows.items, color, out);
    out.stamp(epochs);
}

fn check(sp: Spec) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try render(a, sp);
    const path = try std.fmt.allocPrint(a, DIR ++ "{s}.png", .{sp.name});
    const dir = std.Io.Dir.cwd();
    const file = dir.readFileAlloc(testing.io, path, a, .limited(16 << 20)) catch |e| switch (e) {
        error.FileNotFound => {
            try bless(a, path, got);
            return error.SkipZigTest;
        },
        else => return e,
    };
    const want = try lcgf.png.decodeForTest(a, file);
    try testing.expectEqual(want.len, got.len);
    var off: usize = 0;
    for (0..W * H) |i| {
        for (want[i * 4 ..][0..4], got[i * 4 ..][0..4]) |p, q| {
            off += @intFromBool(@max(p, q) - @min(p, q) > 2);
        }
    }
    try testing.expectEqual(@as(usize, 0), off);
}

fn bless(a: std.mem.Allocator, path: []const u8, rgba: []const u8) !void {
    var raw: std.ArrayList(u8) = .empty;
    for (0..H) |y| {
        try raw.append(a, 0);
        try raw.appendSlice(a, rgba[y * W * 4 ..][0 .. W * 4]);
    }
    const file = try lcgf.png.encodeForTest(a, W, H, 8, .rgba, false, &.{}, raw.items);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = file });
}

test "inverter buffer, xschem dark, x1 selected (editor_dark, selection)" {
    try check(.{
        .name = "inv_top_xschem_dark_sel",
        .fixture = 0,
        .file = "top.shcomp",
        .pal = canvas.Palette.themed(&.{}).palette,
        .select = true,
    });
}

test "inverter buffer, Modern dark (editor_modern_dark)" {
    try check(.{
        .name = "inv_top_modern_dark",
        .fixture = 0,
        .file = "top.shcomp",
        .pal = modern(false),
    });
}

test "inverter buffer, Modern light, x1 selected (editor_modern_light_selection)" {
    try check(.{
        .name = "inv_top_modern_light_sel",
        .fixture = 0,
        .file = "top.shcomp",
        .pal = modern(true),
        .select = true,
    });
}

test "resistor primitive symbol, Modern dark (primitive_modern)" {
    try check(.{
        .name = "rc_res_symbol_modern",
        .fixture = 2,
        .file = "res.shprim",
        .view = .symbol,
        .pal = modern(false),
    });
}

test "core symbol sheet, Modern dark (core_symbols_dark)" {
    try check(.{
        .name = "symbols_sheet_modern",
        .fixture = 3,
        .file = "sheet.shcomp",
        .pal = modern(false),
    });
}
