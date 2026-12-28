//! The LCGF `sw` render of a fixture schematic (tests/fixtures/canvas_sw, PROVENANCE): the scene of
//! `mix/top.shcomp` packed by the presenter, drawn by `Frame.canvas` through the example host at
//! 800 x 600, fitted as the editor fits, in xschem dark. Pixels differ from the lavapipe goldens by
//! decision (LCGF's canvas shader), so this golden is LCGF's. A missing golden is written (blessed)
//! and the test is skipped; delete it to re-bless.
// tidy: allow-file(missing-assertion) golden comparison: expect* are the checks

const std = @import("std");
const testing = std.testing;
const lcgf = @import("lcgf");
const canvas = @import("../../../entity/canvas/canvas.zig");
const scene = @import("../../../entity/scene/scene.zig");
const replay = @import("lcgf_app").replay;
const presenter = @import("../canvas.zig");

const gpa = testing.allocator;
const GOLDEN = "tests/fixtures/canvas_sw/mix_top.png";
const W = replay.width;
const H = replay.height;

/// The app the smoke host runs: one canvas node filling the window.
const App = struct {
    m: *const presenter.Model,
    rows: [2 * 64]lcgf.draw_list.CanvasDraw = undefined,

    pub fn build(app: *App, f: *lcgf.frame.Frame, _: *const lcgf.shell_iface.Events) void {
        if (f.ctx.canvas_hook == null) f.ctx.enableCanvas(&app.rows);
        const bg: lcgf.types.Color = @bitCast(app.m.background);
        _ = f.canvas(.from("canvas"), .{
            .size = .{ .fill, .fill },
            .fill = bg,
        }, &app.m.scene.shapes, .{
            .camera = app.m.camera,
            .palette = &app.m.palette,
            .ranges = &app.m.ranges,
        });
    }
};

/// Renders the scene of fixture `mix`'s top schematic; returns RGBA bytes (W x H).
pub fn render(a: std.mem.Allocator) ![]u8 {
    const fx = &scene.fixture.FIXTURES[4];
    try testing.expectEqualStrings("mix", fx.name);
    var l = try scene.fixture.load(gpa, fx);
    defer l.deinit(gpa);
    const h = try l.open(gpa, fx, "", "top.shcomp");
    var syms: scene.Symbols = .{};
    defer syms.deinit(gpa);
    try scene.fixture.refreshSymbols(gpa, &l.p, h, &syms);
    var sc: scene.Scene = .{};
    defer sc.deinit(gpa);
    try scene.build(&sc, gpa, .{ .project = &l.p, .h = h, .syms = &syms }, .schematic);
    var epochs: u64 = 0;
    sc.prims.stamp(&epochs);
    const view: canvas.camera.Rect = .{ .x0 = 0, .y0 = 0, .x1 = W, .y1 = H };
    var cam = canvas.camera.Camera.default;
    const pad = 20 * scene.UNIT;
    const e = sc.extent;
    cam.fit(view, .{ e[0] - pad, e[1] - pad, e[2] + pad, e[3] + pad });
    const pal = canvas.Palette.xschemDark();
    var m: presenter.Model = .{};
    defer m.deinit(gpa);
    try presenter.present(&m, gpa, .{
        .prims = &sc.prims,
        .palette = &pal,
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

test "the sw render of the mix schematic equals its golden" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try render(a);
    const io = testing.io;
    const dir = std.Io.Dir.cwd();
    const file = dir.readFileAlloc(io, GOLDEN, a, .limited(16 << 20)) catch |e| switch (e) {
        error.FileNotFound => {
            try bless(a, got);
            return error.SkipZigTest;
        },
        else => return e,
    };
    const want = try lcgf.png.decodeForTest(a, file);
    try testing.expectEqual(want.len, got.len);
    var off: usize = 0;
    for (0..W * H) |i| {
        const x = want[i * 4 ..][0..4];
        const y = got[i * 4 ..][0..4];
        for (x, y) |p, q| off += @intFromBool(@max(p, q) - @min(p, q) > 2);
    }
    try testing.expectEqual(@as(usize, 0), off);
}

fn bless(a: std.mem.Allocator, rgba: []const u8) !void {
    var raw: std.ArrayList(u8) = .empty;
    for (0..H) |y| {
        try raw.append(a, 0);
        try raw.appendSlice(a, rgba[y * W * 4 ..][0 .. W * 4]);
    }
    const file = try lcgf.png.encodeForTest(a, W, H, 8, .rgba, false, &.{}, raw.items);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = GOLDEN, .data = file });
}
