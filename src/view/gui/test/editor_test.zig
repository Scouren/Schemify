//! Replay tests of the editor screen: LCGF recordings (`replay.Run`, the sw renderer at
//! 800 × 600) driving the app over the composed default UI and an untitled schematic. Each
//! checks what the person sees (laid-out nodes) and what the click did to the editor.
// tidy: allow-file(missing-assertion) replay tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const lcgf = @import("lcgf");
const replay = @import("lcgf_app").replay;
const gui = @import("../gui.zig");
const platform = @import("../../../interactor/platform/platform.zig");
const config = @import("../../../entity/config/config.zig");
const editor = @import("../../../interactor/commands/editor.zig");
const app_mod = @import("../../../app.zig");
const canvas_area = @import("../../../app/canvas_area.zig");

const App = app_mod.App;
const Screen = app_mod.Screen;

/// An app on the editor route over an untitled schematic.
fn editorApp(env: *const std.process.Environ.Map) !App {
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = env };
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    return .{ .ed = try Screen.create(&ctx, arena.allocator(), null) };
}

/// The layout rect of UI node `name` in the smoke run's last frame.
fn rectOf(s: *const replay.Run, sc: *const Screen, name: []const u8) !lcgf.types.Rect {
    const sym = sc.strings.find(name) orelse return error.NoSuchNode;
    const i = sc.tables.nodes.find(sym) orelse return error.NoSuchNode;
    const id = gui.ui.idOf(&sc.tables, i);
    if (app_mod.laidRect(s, id)) |r| return r;
    return error.NotLaidOut;
}

test "the default session shows the open cell's tab and the canvas" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const s = try replay.run(&app, "frame\nviewport 800 600\nframe\npointer 400 300\nframe\n");
    const sc = app.ed.?;
    // The tab shows the open cell, from the state contribution's values.
    const tab = sc.tables.nodes.find(sc.strings.find("tab.0").?).?;
    try t.expectEqualStrings("untitled.shcomp", sc.strings.get(sc.tables.nodes.items(.label)[tab]));
    // The canvas's rect is the camera's view.
    const cv = try rectOf(&s, sc, "canvas");
    try t.expect(cv.x1 - cv.x0 > 400);
    try t.expectEqual(@as(f64, cv.x0), sc.ed.canvas.x0);
}

test "the editor's first frame lays out the menubar, toolbar, canvas and status bar" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const s = try replay.run(&app, "frame\nviewport 800 600\nframe\n");
    const sc = app.ed.?;
    const file = try rectOf(&s, sc, "menu.file");
    try t.expect(file.x1 > file.x0 and file.y0 < 8);
    const help = try rectOf(&s, sc, "menu.help");
    try t.expect(help.x0 > file.x1 and help.y0 == file.y0);
    const cv = try rectOf(&s, sc, "canvas");
    try t.expect(cv.x1 - cv.x0 > 400 and cv.y1 - cv.y0 > 300 and cv.y0 > file.y1);
    const st = try rectOf(&s, sc, "status");
    try t.expect(st.y0 >= cv.y1 and st.y1 <= 600);
    // The canvas cell is the editor's camera view.
    try t.expectEqual(@as(f64, cv.x0), sc.ed.canvas.x0);
}

test "clicking a menubar title opens its popup; clicking outside closes it" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const first = try replay.run(&app, "frame\nviewport 800 600\nframe\n");
    const file = replay.center(try rectOf(&first, app.ed.?, "menu.file"));
    var rec: [512]u8 = undefined;
    var s = try replay.run(&app, try replay.clicks(&rec, &.{file}));
    try t.expectEqual(@as(u8, 1), app.ed.?.chrome.menus_len);
    const item = try rectOf(&s, app.ed.?, "file.save");
    try t.expect(item.y0 >= (try rectOf(&s, app.ed.?, "menu.file")).y1);
    s = try replay.run(&app, try replay.clicks(&rec, &.{.{ 700, 500 }}));
    try t.expectEqual(@as(u8, 0), app.ed.?.chrome.menus_len);
}

test "clicking an item with rows below it closes the menu (the rest of the popup is not drawn)" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const first = try replay.run(&app, "frame\nviewport 800 600\nframe\n");
    const file = replay.center(try rectOf(&first, app.ed.?, "menu.file"));
    var rec: [512]u8 = undefined;
    const s = try replay.run(&app, try replay.clicks(&rec, &.{file}));
    const item = replay.center(try rectOf(&s, app.ed.?, "file.open"));
    _ = try replay.run(&app, try replay.clicks(&rec, &.{item}));
    try t.expectEqual(@as(u8, 0), app.ed.?.chrome.menus_len);
}

test "an activity-bar click runs its command through the editor (the Explorer opens)" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const first = try replay.run(&app, "frame\nviewport 800 600\nframe\n");
    try t.expect(!app.ed.?.ed.docks.isOpen("explorer"));
    const at = replay.center(try rectOf(&first, app.ed.?, "activity.explorer"));
    var rec: [512]u8 = undefined;
    _ = try replay.run(&app, try replay.clicks(&rec, &.{at}));
    try t.expect(app.ed.?.ed.docks.isOpen("explorer"));
}

test "the keyboard walks an open menu: Down highlights, Escape closes" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const first = try replay.run(&app, "frame\nviewport 800 600\nframe\n");
    const sc = app.ed.?;
    const file = replay.center(try rectOf(&first, sc, "menu.file"));
    var rec: [512]u8 = undefined;
    _ = try replay.run(&app, try replay.clicks(&rec, &.{file}));
    try t.expectEqual(@as(u8, 1), sc.chrome.menus_len);
    // 0x51: Down, 0x29: Escape (HID).
    _ = try replay.run(&app, "frame\nviewport 800 600\npress 81\nframe\n");
    const hl = sc.chrome.hl;
    try t.expect(hl != @import("../../../entity/ui/ui.zig").NO_NODE);
    try t.expectEqual(sc.chrome.menus[0], sc.tables.nodes.items(.parent)[hl]);
    _ = try replay.run(&app, "frame\nviewport 800 600\npress 81\nframe\n");
    try t.expect(sc.chrome.hl != hl);
    _ = try replay.run(&app, "frame\nviewport 800 600\npress 41\nframe\n");
    try t.expectEqual(@as(u8, 0), sc.chrome.menus_len);
}

test "resting on an activity button shows its tooltip after half a second" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const first = try replay.run(&app, "frame\nviewport 800 600\nframe\n");
    const sc = app.ed.?;
    const at = replay.center(try rectOf(&first, sc, "activity.explorer"));
    var rec: [256]u8 = undefined;
    // Small moves keep the frames coming; each frame is 0.3 s.
    const rest = try std.fmt.bufPrint(&rec, "frame\nviewport 800 600\ndt 0.3\npointer {d} {d}\n" ++
        "frame\npointer {d} {d}\nframe\npointer {d} {d}\nframe\n", .{
        at[0], at[1], at[0] + 1, at[1], at[0], at[1] + 1,
    });
    _ = try replay.run(&app, rest);
    try t.expect(sc.chrome.tip.shown);
    const node = sc.tables.nodes.find(sc.strings.find("activity.explorer").?).?;
    try t.expectEqual(node, sc.chrome.tip_node);
}

/// Rests the pointer on `name` until its tooltip shows and is placed, then returns the bubble's
/// rect in the last frame.
fn restedTip(app: *App, name: []const u8) !lcgf.types.Rect {
    const sc = app.ed.?;
    const first = try replay.run(app, "frame\nviewport 800 600\nframe\n");
    const at = replay.center(try rectOf(&first, sc, name));
    var rec: [512]u8 = undefined;
    // Small moves keep the frames coming; each frame is 0.3 s. The tooltip shows after 0.5 s
    // and is placed the frame after its first.
    const rest = try std.fmt.bufPrint(&rec, "frame\nviewport 800 600\ndt 0.3\npointer {d} {d}\n" ++
        "frame\npointer {d} {d}\nframe\npointer {d} {d}\nframe\npointer {d} {d}\nframe\n" ++
        "pointer {d} {d}\nframe\n", .{
        at[0], at[1], at[0] + 1, at[1], at[0], at[1] + 1, at[0] + 1, at[1] + 1, at[0], at[1],
    });
    const s = try replay.run(app, rest);
    try t.expect(sc.chrome.tip.shown);
    const node = sc.tables.nodes.find(sc.strings.find(name).?).?;
    try t.expectEqual(node, sc.chrome.tip_node);
    return s.rect(gui.overlay.tipId(&sc.tables, node));
}

test "a tooltip at the window's right or bottom edge flips and stays inside the window" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    // The long tooltip of the rightmost view tab would run past the right edge below it.
    const right = try restedTip(&app, "switch.cell");
    try t.expect(right.x1 - right.x0 > 100);
    try t.expect(right.x0 >= 0 and right.x1 <= 800);
    try t.expect(right.y0 >= 0 and right.y1 <= 600);
    // The settings button sits at the bottom of the activity bar: its tooltip goes above it.
    const bottom = try restedTip(&app, "activity.settings");
    try t.expect(bottom.y1 - bottom.y0 > 0);
    try t.expect(bottom.x0 >= 0 and bottom.x1 <= 800);
    try t.expect(bottom.y0 >= 0 and bottom.y1 <= 600);
}

test "a press that arrives with the move onto a control lands" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const settle = "frame\nviewport 800 600\nframe\npointer 400 300\nframe\n";
    const first = try replay.run(&app, settle);
    const sc = app.ed.?;
    const file = replay.center(try rectOf(&first, sc, "menu.file"));
    var rec: [256]u8 = undefined;
    // A frame, then the move and the press in one frame.
    const fast = try std.fmt.bufPrint(&rec, "frame\nviewport 800 600\npointer 400 300\n" ++
        "frame\npointer {d} {d}\nbuttons left\nframe\nbuttons\nframe\n", .{ file[0], file[1] });
    _ = try replay.run(&app, fast);
    try t.expectEqual(@as(u8, 1), sc.chrome.menus_len);
}

test "a pointer move shows its coordinates without presenting the UI; a held one goes idle" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const rec = "frame\nviewport 800 600\nframe\npointer 400 300\nframe\nframe\nframe\n";
    const s = try replay.run(&app, rec);
    const sc = app.ed.?;
    const before = sc.presented;
    const msg = sc.tables.nodes.find(sc.strings.find("status.msg").?).?;
    var was: [128]u8 = undefined;
    const label = sc.strings.get(sc.tables.nodes.items(.label)[msg]);
    const old = try std.fmt.bufPrint(&was, "{s}", .{label});
    const cv = replay.center(try rectOf(&s, sc, "canvas"));
    var buf: [256]u8 = undefined;
    const drag = try std.fmt.bufPrint(&buf, "frame\nviewport 800 600\npointer {d} {d}\nframe\n" ++
        "pointer {d} {d}\nframe\nframe\n", .{ cv[0], cv[1], cv[0] + 90, cv[1] + 60 });
    _ = try replay.run(&app, drag);
    const now = sc.strings.get(sc.tables.nodes.items(.label)[msg]);
    try t.expect(!std.mem.eql(u8, old, now));
    try t.expectEqual(before, sc.presented);
    // A selection box held still: no frame is owed, so the window sleeps.
    const held = try std.fmt.bufPrint(&buf, "frame\nviewport 800 600\npointer {d} {d}\nframe\n" ++
        "buttons left\nframe\npointer {d} {d}\nframe\nframe\nframe\nframe\n", .{
        cv[0], cv[1], cv[0] + 90, cv[1] + 60,
    });
    _ = try replay.run(&app, held);
    try t.expect(sc.ed.g.tool == .box);
    try t.expect(!sc.ed.flags.ui_stale);
    try t.expect(!sc.ed.flags.status_stale);
}

test "a pan and a zoom are drawn in the frame of their input" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const e = &app.ed.?.ed;
    const at_rest = "frame\nviewport 800 600\nframe\npointer 120 500\nframe\n";
    _ = try replay.run(&app, at_rest);
    e.setCamera(.{ .cx = 0, .cy = 0, .scale = 1 }); // an empty drawing is fitted at the least scale
    const pan = at_rest ++ "buttons middle\nframe\npointer 180 530\nframe\n";
    for ([_][]const u8{ pan, at_rest ++ "wheel 0 1\nframe\n" }) |rec| {
        const before = .{ e.camera(), canvas_area.drawn_late };
        _ = try replay.run(&app, rec);
        try t.expect(!std.meta.eql(before[0], e.camera()));
        try t.expectEqual(before[1], canvas_area.drawn_late);
    }
}

test "opening and closing the bottom dock gives the canvas its room back" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const settle = "frame\nviewport 800 600\nframe\npointer 400 300\nframe\n";
    const before = try rectOf(&(try replay.run(&app, settle)), app.ed.?, "canvas");
    const sc = app.ed.?;
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    _ = try editor.dispatch.dispatch(&sc.ed, &reqs, "view.pane.checks", "", "", .user);
    var s = try replay.run(&app, settle);
    try t.expect(sc.ed.docks.isOpen("checks"));
    const open = try rectOf(&s, sc, "canvas");
    try t.expect(open.y1 - open.y0 < before.y1 - before.y0);
    _ = try editor.dispatch.dispatch(&sc.ed, &reqs, "view.pane.checks", "", "", .user);
    s = try replay.run(&app, settle ++ "frame\npointer 401 300\nframe\n");
    try t.expectEqual(before, try rectOf(&s, sc, "canvas"));
}

/// Opens what `button` (an activity or view-switch node) opens, settled, and returns the
/// last smoke run.
fn openBy(app: *App, button: []const u8) !replay.Run {
    const settle = "frame\nviewport 800 600\nframe\npointer 400 300\nframe\n";
    const at = replay.center(try rectOf(&(try replay.run(app, settle)), app.ed.?, button));
    var rec: [512]u8 = undefined;
    _ = try replay.run(app, try replay.clicks(&rec, &.{at}));
    return replay.run(app, settle ++ "frame\npointer 401 300\nframe\n");
}

/// The laid-out height of node `name`; 0 when it is not drawn.
fn shown(s: *const replay.Run, sc: *const Screen, name: []const u8) f32 {
    const r = rectOf(s, sc, name) catch return 0;
    return r.y1 - r.y0;
}

/// The label of node `name` in the composed tables.
fn labelOf(sc: *const Screen, name: []const u8) []const u8 {
    const i = sc.tables.nodes.find(sc.strings.find(name).?).?;
    return sc.strings.get(sc.tables.nodes.items(.label)[i]);
}

test "the Explorer and Search docks draw their presenters' rows" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    var s = try openBy(&app, "activity.explorer");
    try t.expect(shown(&s, app.ed.?, "explorer.pane") > 100);
    try t.expect(shown(&s, app.ed.?, "dock.left.title") > 0);
    s = try openBy(&app, "activity.search");
    try t.expect(app.ed.?.ed.docks.isOpen("search"));
    try t.expect(shown(&s, app.ed.?, "search.pane") > 0);
}

test "the wheel over a list's clickable rows scrolls the list, and only that one" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const sc = app.ed.?;
    _ = try openBy(&app, "activity.explorer");
    // A window so short that the tree does not fit above the outline.
    const settle = "frame\nviewport 800 226\nframe\npointer 400 200\nframe\n";
    const s = try replay.run(&app, settle);
    const row = replay.center(try rectOf(&s, sc, "explorer.section.project"));
    var rec: [256]u8 = undefined;
    const records = "frame\nviewport 800 226\nframe\nframe\npointer {d} {d}\nframe\n" ++
        "pointer {d} {d}\nwheel 0 -1\nframe\nwheel 0 0\nframe\n";
    const wheel = try std.fmt.bufPrint(&rec, records, .{ row[0], row[1], row[0] + 1, row[1] });
    _ = try replay.run(&app, wheel);
    try t.expect(sc.chrome.kept(sc.strings.find("explorer.list").?, 0) > 0);
    try t.expectEqual(@as(f32, 0), sc.chrome.kept(sc.strings.find("explorer.cell").?, 0));
}

/// A window's divider dragged from one point to another: the second frame of the size lays a split
/// out by its share of that size.
const DRAG = "frame\nviewport 800 600\nframe\nframe\npointer {d} {d}\nframe\nbuttons left\nframe\n";

test "dragging the line under the Explorer's tree resizes the outline, within the dock" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const sc = app.ed.?;
    var s = try openBy(&app, "activity.explorer");
    const box = "explorer.cell.box";
    try t.expectEqual(@as(f32, 250), shown(&s, sc, box));
    var rec: [512]u8 = undefined;
    // Up 30 px: the outline takes them. Far past the top: the tree keeps its least height.
    for ([_]f32{ 30, 2000 }) |up| {
        const r = try rectOf(&s, sc, box);
        const at = [2]f32{ (r.x0 + r.x1) / 2, r.y0 - 2 };
        const records = DRAG ++
            "pointer {d} {d}\nframe\nbuttons\nframe\npointer 500 300\nframe\n";
        const drag = try std.fmt.bufPrint(&rec, records, .{ at[0], at[1], at[0], at[1] - up });
        s = try replay.run(&app, drag);
        s = try replay.run(&app, "frame\nviewport 800 600\nframe\nframe\npointer 500 301\nframe\n");
        if (up == 60) try t.expectApproxEqAbs(@as(f32, 310), shown(&s, sc, box), 1);
    }
    try t.expectApproxEqAbs(@as(f32, 200), shown(&s, sc, "explorer.list"), 1);
    // A shorter window: both give way, and the tree keeps its least height.
    const short = "frame\nviewport 800 400\nframe\nframe\npointer 500 200\nframe\n" ++
        "pointer 500 201\nframe\n";
    s = try replay.run(&app, short);
    try t.expectApproxEqAbs(@as(f32, 200), shown(&s, sc, "explorer.list"), 1);
}

test "a divider let go in the frame of its last step is where the pointer is" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const sc = app.ed.?;
    var s = try openBy(&app, "activity.explorer");
    const box = "explorer.cell.box";
    const high = shown(&s, sc, box);
    const r = try rectOf(&s, sc, box);
    const at = [2]f32{ (r.x0 + r.x1) / 2, r.y0 - 2 };
    var rec: [512]u8 = undefined;
    const drag = DRAG ++ "pointer {d} {d}\nbuttons\nframe\npointer 500 300\nframe\nframe\n";
    const up = .{ at[0], at[1], at[0], at[1] - 30 };
    s = try replay.run(&app, try std.fmt.bufPrint(&rec, drag, up));
    try t.expectApproxEqAbs(high + 30, shown(&s, sc, box), 1);
}

test "a divider under the hand builds the rows in sight, and every row once it is let go" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const sc = app.ed.?;
    const s = try openBy(&app, "activity.explorer");
    const r = try rectOf(&s, sc, "explorer.cell.box");
    const at = [2]f32{ (r.x0 + r.x1) / 2, r.y0 - 2 };
    var rec: [512]u8 = undefined;
    const held = DRAG ++ "pointer {d} {d}\nframe\npointer {d} {d}\nframe\n";
    const up = [_]f32{ at[1] - 20, at[1] - 30 };
    const drag = try std.fmt.bufPrint(&rec, held, .{ at[0], at[1], at[0], up[0], at[0], up[1] });
    _ = try replay.run(&app, drag);
    try t.expect(sc.chrome.resized);
    try t.expect(!sc.chrome.fresh);
    var buf: [128]u8 = undefined;
    const pointer = "frame\nviewport 800 600\npointer {d} {d}\nframe\n";
    _ = try replay.run(&app, try std.fmt.bufPrint(&buf, pointer, .{ at[0], up[1] }));
    try t.expect(!sc.chrome.resized);
}

test "a dragged divider is where it was left after a restart, and only that one is saved" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", state);
    const file = "schemify/layout.records";
    const old = "schemify 1 config\n\nset dock.left.size 380\nset pane.packages right\n";
    try tmp.dir.createDirPath(t.io, "schemify");
    try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = old });
    const box = "explorer.cell.box";
    {
        var app = try editorApp(&env);
        defer app.deinit();
        const s = try openBy(&app, "activity.explorer");
        const r = try rectOf(&s, app.ed.?, box);
        const at = [2]f32{ (r.x0 + r.x1) / 2, r.y0 - 2 };
        var rec: [512]u8 = undefined;
        const records = DRAG ++
            "pointer {d} {d}\nframe\nbuttons\nframe\npointer 500 300\nframe\n";
        const drag = try std.fmt.bufPrint(&rec, records, .{ at[0], at[1], at[0], at[1] - 30 });
        _ = try replay.run(&app, drag);
    } // the app's end waits for its writes
    const saved = try tmp.dir.readFileAlloc(t.io, file, a, .limited(1 << 16));
    try t.expectEqual(1, std.mem.count(u8, saved, "set split."));
    try t.expect(std.mem.indexOf(u8, saved, "\nset split.explorer.split 0.") != null); // a share
    var app = try editorApp(&env);
    defer app.deinit();
    const s = try replay.run(&app, "frame\nviewport 800 600\nframe\n"); // the pane is open again
    try t.expectApproxEqAbs(@as(f32, 280), shown(&s, app.ed.?, box), 1);
}

test "the docs page and the cell panel are drawn" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const sc = app.ed.?;
    var s = try openBy(&app, "switch.docs");
    try t.expect(shown(&s, sc, "docs.empty") > 0); // an untitled cell has no blocks yet
    // The open docs page covers the view switch: hide it with its own close button.
    _ = try openBy(&app, "docs.close");
    s = try openBy(&app, "switch.cell");
    try t.expect(shown(&s, sc, "cell.s.hdr") > 0);
}

test "the Settings overlay draws a section's rows and Cancel closes it" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const sc = app.ed.?;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var reqs: std.ArrayList(config.Request) = .empty;
    var cfg = try config.Config.fromSource(t.allocator, "", null, &.{}, arena.allocator(), &reqs);
    defer cfg.deinit();
    editor.settings_cmd.attach(&sc.ed, &cfg);
    // The smoke host's frame limits (256 texts) hold one section, not all of them.
    var reqs2: editor.apply.Reqs = .empty;
    defer reqs2.deinit(t.allocator);
    _ = try editor.dispatch.dispatch(&sc.ed, &reqs2, "view.settings.Canvas", "", "", .user);
    const s = try replay.run(&app, "frame\nviewport 800 600\nframe\npointer 400 300\nframe\n");
    try t.expect(sc.ed.dialogs.open == .settings);
    try t.expect(shown(&s, sc, "dialog.settings.row.0") > 0);
    try t.expect(std.mem.indexOf(u8, labelOf(sc, "status.msg"), "x ") != null);
    try t.expectEqualStrings("10", sc.strings.get(valueOf(sc, "status.snap")));
    // The dialog is wider than the smoke host's 800 px: Cancel runs as the button's command.
    _ = try editor.dispatch.dispatch(&sc.ed, &reqs2, "settings.cancel", "", "", .user);
    try t.expect(sc.ed.dialogs.open == .none);
}

fn valueOf(sc: *const Screen, name: []const u8) @import("../../../entity/ui/ui.zig").Sym {
    const i = sc.tables.nodes.find(sc.strings.find(name).?).?;
    return sc.tables.nodes.items(.value)[i];
}

test "the chooser's list stays inside its box above Cancel however many rows it has" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const sc = app.ed.?;
    sc.ed.showDialog(.{ .choose = .{ .purpose = .open } }, "dialog.choose");
    const c = &sc.ed.dialogs.open.choose;
    const a = sc.ed.dialogs.strings();
    c.labels = try a.alloc([]const u8, 120);
    c.abouts = try a.alloc([]const u8, 120);
    @memset(c.abouts, "");
    c.picks = try a.alloc(@TypeOf(c.picks[0]), 120);
    for (c.labels, c.picks, 0..) |*l, *p, i| {
        l.* = try std.fmt.allocPrint(a, "cell_{d}", .{i});
        p.* = .{ .cell = @intCast(i) };
    }
    sc.ed.flags.ui_stale = true;
    const s = try replay.run(&app, "frame\nviewport 1280 800\nframe\npointer 400 300\nframe\n");
    try t.expect(sc.ed.dialogs.open == .choose);
    const list = try rectOf(&s, sc, "dialog.choose.list");
    const cancel = try rectOf(&s, sc, "dialog.choose.cancel");
    try t.expect(list.y1 - list.y0 > 100); // the rows have room
    try t.expect(list.y1 - list.y0 < 520); // the box's height, not the rows' (120 x 22 px)
    try t.expect(list.y1 <= cancel.y0); // Cancel is under the list, not behind it
    // Up from the first row is the last one, in sight; Down again the first.
    const up = "frame\nviewport 700 420\nframe\npress 82\nframe\nframe\n";
    const small = try replay.run(&app, up);
    try t.expectEqualStrings("dialog.choose.row.119", hot(sc));
    const last = try rectOf(&small, sc, "dialog.choose.row.119");
    const box = try rectOf(&small, sc, "dialog.choose.list");
    try t.expect(last.y0 >= box.y0 and last.y1 <= box.y1 + 1);
    try t.expect((try rectOf(&small, sc, "dialog.choose.cancel")).y1 <= 420); // in the window
    _ = try replay.run(&app, "frame\nviewport 700 420\nframe\npress 81\nframe\nframe\n");
    try t.expectEqualStrings("dialog.choose.row.0", hot(sc));
}

/// The row of the open list the keyboard marks.
fn hot(sc: *const Screen) []const u8 {
    return sc.strings.get(sc.tables.nodes.items(.id)[sc.chrome.hl]);
}
