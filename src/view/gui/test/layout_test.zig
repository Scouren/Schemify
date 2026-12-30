//! Replay tests of the Layout view in the whole editor window: what it draws and where, and what
//! its controls do.
// tidy: allow-file(missing-assertion) replay tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const replay = @import("lcgf_app").replay;
const platform = @import("../../../interactor/platform/platform.zig");
const wave = @import("../../../entity/wave/wave.zig");
const editor = @import("../../../interactor/commands/editor.zig");
const app_mod = @import("../../../app.zig");
const canvas_area = @import("../../../app/canvas_area.zig");
const Window = @import("halves_test.zig").Window;

const App = app_mod.App;
const Screen = app_mod.Screen;

/// An app on the editor route over an untitled schematic.
fn editorApp(env: *const std.process.Environ.Map) !App {
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = env };
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    return .{ .ed = try Screen.create(&ctx, arena.allocator(), null) };
}

/// One metal box as the layout's picture.
fn givePicture(sc: *Screen) !void {
    const b = &sc.ed.layout.b;
    var arena = b.arena.promote(t.allocator);
    defer b.arena = arena.state;
    const a = arena.allocator();
    b.preview = .{ .flat = .{} };
    const f = &b.preview.flat.?;
    try f.points.appendSlice(a, &.{ .{ 0, 0 }, .{ 100, 0 }, .{ 100, 50 }, .{ 0, 50 } });
    const met1: @FieldType(@TypeOf(f.shapes.items[0]), "layer") = .{ .l = 68, .d = 20 };
    try f.shapes.append(a, .{ .layer = met1, .role = .metal1, .start = 0, .len = 4 });
}

/// A two-point plot in the Results pane.
fn giveWaves(sc: *Screen) !void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var d: wave.Diag = .init(arena.allocator());
    const time: wave.Variable = .{ .name = "time", .kind = .time };
    const vars = [2]wave.Variable{ time, .{ .name = "v", .kind = .voltage } };
    const re = try t.allocator.dupe(f64, &.{ 0, 1, 2, 3 });
    const plot: wave.RawPlot = try .fromColumns(t.allocator, "tran", &vars, re, &.{}, &d);
    try sc.ed.sim.plots.append(t.allocator, plot);
    sc.ed.sim.waves_job = 0;
    try sc.ed.sim.shown.append(t.allocator, 1);
    sc.ed.sim.rv.tab = .waves;
}

test "schematic, gesture, layout and waves in one frame are no more shape sets than a GPU holds" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const sc = app.ed.?;
    const e = &sc.ed;
    defer { // the sim's owner has no I/O lent here
        wave.freePlots(t.allocator, &e.sim.plots);
        e.sim.shown.deinit(t.allocator);
    }
    _ = try e.docks.open(e.gpa, e.panes, "results");
    editor.work_cmd.show(e, .layout);
    try givePicture(sc);
    try giveWaves(sc);
    e.flags.ui_stale = true;
    e.g.tool = .{ .box = .{ .from = .{ 0, 0 }, .to = .{ 500, 500 }, .flags = .{} } };
    // Wide and high enough that every one of them is on screen.
    const rest = "frame\nframe\npointer 300 200\nframe\npointer 301 200\nframe\n";
    _ = try replay.runWith(&app, rest, .{ .size = .{ 1600, 1000 } });
    try t.expect(sc.wd.ready(0) and sc.lv.ready() and sc.cm.overlays.ready);
    try t.expectEqual(@as(u32, canvas_area.SETS_MAX), app_mod.drawn_sets);
}

test "schematic, layout and chat are on screen at once, each with its room" {
    var w: Window = undefined;
    try w.init();
    defer w.deinit();
    const e = &w.app.ed.?.ed;
    try w.press("activity.agent", "left");
    try w.choose("switch.layout", "Open to the right");
    const cv, const pic, const chat = .{
        try w.at("canvas"), try w.at("layout.canvas"), try w.at("dock.right"),
    };
    try t.expect(cv.x1 < pic.x0 and pic.x1 < chat.x0);
    try t.expect(pic.x1 - pic.x0 > 350 and cv.x1 - cv.x0 > 350);
    try t.expect(!e.docks.isOpen("klayout") and e.docks.isOpen("agent"));
    _ = try w.at("layout.none"); // an untitled cell has none, and its strip is there all the same
    const strip, const hint = .{ try w.at("view.switch.2"), try w.at("layout.none") };
    try t.expect(strip.x0 >= pic.x0 and strip.x1 <= pic.x1 and hint.y0 > strip.y1);
    try t.expectError(error.NoSuchNode, w.at("activity.layout"));
}

test "the checks are one line under the picture, and a click opens a list the divider sizes" {
    var w: Window = undefined;
    try w.init();
    defer w.deinit();
    try w.press("switch.layout", "left");
    try givePicture(w.app.ed.?);
    w.app.ed.?.ed.flags.ui_stale = true;
    try w.play("");
    const whole = try w.at("layout.canvas");
    const line = try w.at("layout.line");
    try t.expect(line.y0 >= whole.y1 and line.y1 - line.y0 < 32);
    try w.press("layout.tab.lvs", "left");
    const pic, const box = .{ try w.at("layout.canvas"), try w.at("layout.box") };
    try t.expectApproxEqAbs(@as(f32, 200), box.y1 - box.y0, 1);
    try t.expect(pic.y1 < box.y0 and box.y1 <= line.y1 + 1);
    _ = try w.at("layout.run");
    var buf: [256]u8 = undefined;
    const x, const y = .{ (pic.x0 + pic.x1) / 2, pic.y1 + 2 };
    try w.play(try std.fmt.bufPrint(&buf, "pointer {d} {d}\nframe\nbuttons left\nframe\n" ++
        "pointer {d} {d}\nframe\nbuttons\nframe\n", .{ x, y, x, y - 80 }));
    const taller = try w.at("layout.box");
    try t.expectApproxEqAbs(@as(f32, 280), taller.y1 - taller.y0, 3);
    try w.press("layout.fold", "left");
    try t.expectEqual(whole, try w.at("layout.canvas"));
    try t.expect(w.app.ed.?.lv.ready());
}

/// Whether two rects share a pixel.
fn meet(a: anytype, b: @TypeOf(a)) bool {
    return a.x0 < b.x1 and b.x0 < a.x1 and a.y0 < b.y1 and b.y0 < a.y1;
}

test "the head stands on the strip's line where it fits, under it where not, and never over it" {
    var w: Window = undefined;
    try w.init();
    defer w.deinit();
    try w.press("switch.layout", "left");
    const e = &w.app.ed.?.ed;
    const rail: u32 = @intFromFloat((try w.at("layout.canvas")).x0);
    const s = &e.layout.b.shown;
    s.block = "bandgap_reference_top";
    s.gds = ".schemify/tools/layout/bandgap_reference_top/bandgap_reference_top.gds";
    e.layout.b.net.set("vref_out");
    e.flags.ui_stale = true;
    for ([_][2]u32{ .{ 1280, 1 }, .{ 800, 0 }, .{ rail + 320, 0 } }) |x| {
        w.size = .{ x[0], 500 };
        try w.play("");
        const pane = try w.at("layout.canvas");
        const strip = try w.at("view.switch");
        const head, const tools = .{ try w.at("layout.head"), try w.at("layout.tools") };
        try t.expect(!meet(head, strip) and !meet(tools, strip) and !meet(head, tools));
        try t.expect(head.x0 >= pane.x0 and tools.x1 <= pane.x1);
        const line = head.y0 < strip.y1 and tools.y0 < strip.y1;
        try t.expectEqual(x[1] == 1, line);
        const said = try w.at(if (pane.x1 - pane.x0 < 350) "layout.net" else "layout.file");
        try t.expect((try w.at("layout.more")).x1 <= tools.x1 and said.x1 - said.x0 > 60);
    }
}

test "the layout's head does not push its half wider" {
    var w: Window = undefined;
    try w.init();
    defer w.deinit();
    try w.choose("switch.layout", "Open to the right");
    const e = &w.app.ed.?.ed;
    const rail: u32 = @intFromFloat((try w.at("canvas")).x0);
    e.layout.b.shown.block = "bandgap_reference_top";
    e.layout.b.shown.gds = "x/bandgap_reference_top_with_a_long_name.gds";
    e.flags.ui_stale = true;
    w.size = .{ rail + 2 * 320 + 8, 500 };
    try w.play("");
    const left, const right = .{ try w.at("canvas"), try w.at("layout.view") };
    try t.expectApproxEqAbs(left.x1 - left.x0, right.x1 - right.x0, 1);
    try t.expectEqual(@as(f32, @floatFromInt(w.size[0])), right.x1);
}
