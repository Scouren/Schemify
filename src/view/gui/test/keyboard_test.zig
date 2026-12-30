//! Replay tests of what the GUI fuzzing of 2026-11-30 broke: who holds the keyboard, popups over a
//! recompose, tools started from the toolbar, and records a placement carries.
// tidy: allow-file(missing-assertion) replay tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const replay = @import("lcgf_app").replay;
const gui = @import("../gui.zig");
const platform = @import("../../../interactor/platform/platform.zig");
const doc = @import("../../../entity/doc/doc.zig");
const editor = @import("../../../interactor/commands/editor.zig");
const app_mod = @import("../../../app.zig");

const App = app_mod.App;
const Screen = app_mod.Screen;
const ESCAPE = 41;
const START = "frame\nviewport 800 600\nframe\n";

fn editorApp(env: *const std.process.Environ.Map) !App {
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = env };
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    return .{ .ed = try Screen.create(&ctx, arena.allocator(), null) };
}

/// The middle of node `name`, where `app`'s frame laid it out with nothing pressed.
fn middle(app: *App, name: []const u8) ![2]f32 {
    const s = try replay.run(app, START ++ "pointer 400 300\nframe\n");
    const sc = app.ed.?;
    const i = sc.tables.nodes.find(sc.strings.find(name).?).?;
    const id = gui.ui.idOf(&sc.tables, i);
    return replay.center(app_mod.laidRect(&s, id) orelse return error.NotLaidOut);
}

fn run(e: *editor.Editor, name: []const u8, node: []const u8) !void {
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    _ = try editor.dispatch.dispatch(e, &reqs, name, "", node, .user);
    e.flags.ui_stale = true; // as the frame that runs a command does
}

test "a press on the canvas or Escape takes the keyboard from a page field" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const sc = app.ed.?;
    const at = try middle(&app, "status.snap");
    var rec: [512]u8 = undefined;
    _ = try replay.run(&app, try replay.clicks(&rec, &.{at}));
    try t.expectEqualStrings("status.snap", sc.strings.get(sc.chrome.focus));
    _ = try replay.run(&app, try replay.clicks(&rec, &.{ at, .{ 400, 300 } }));
    try t.expect(sc.chrome.focus == .none);
    var esc: [512]u8 = undefined;
    const head = try replay.clicks(&rec, &.{at});
    const fmt = "{s}press {d}\nframe\nframe\n";
    _ = try replay.run(&app, try std.fmt.bufPrint(&esc, fmt, .{ head, ESCAPE }));
    try t.expect(sc.chrome.focus == .none);
}

test "a closed dialog's field gives the keyboard back" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const sc = app.ed.?;
    try run(&sc.ed, "file.open", "");
    _ = try replay.run(&app, START ++ "pointer 400 300\nframe\n");
    try t.expect(sc.ed.dialogs.open == .choose);
    try t.expectEqualStrings("dialog.choose.filter", sc.strings.get(sc.chrome.focus));
    _ = try replay.run(&app, START ++ std.fmt.comptimePrint("press {d}\nframe\nframe\n", .{ESCAPE}));
    try t.expect(sc.ed.dialogs.open == .none);
    try t.expect(sc.chrome.focus == .none);
}

test "Up, Down and Enter are an open menu's, not the canvas's" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const sc = app.ed.?;
    _ = try replay.run(&app, START);
    try run(&sc.ed, "explorer.menu", "explorer.section.project");
    try t.expect(sc.ed.dialogs.open == .row_menu);
    const cam = sc.ed.camera();
    _ = try replay.run(&app, START ++ "press 81\nframe\npress 81\nframe\nframe\n");
    try t.expect(sc.ed.dialogs.open == .row_menu); // Down pans, on the canvas
    try t.expectEqual(cam, sc.ed.camera());
    const marked = sc.tables.nodes.items(.id)[sc.chrome.hl];
    try t.expectEqualStrings("dialog.ctx.row.1", sc.strings.get(marked));
    const tabs = sc.ed.session.tabs.tabs.items.len;
    _ = try replay.run(&app, START ++ "press 40\nframe\nframe\n");
    try t.expect(sc.ed.dialogs.open == .none);
    try t.expectEqual(tabs + 1, sc.ed.session.tabs.tabs.items.len); // New symbol
}

test "the Search pane opens with the keyboard in its field, and finds as one types" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const sc = app.ed.?;
    try run(&sc.ed, "view.pane.search", "");
    _ = try replay.run(&app, START ++ "text zz\nframe\nframe\n");
    try t.expectEqualStrings("zz", sc.ed.find.query); // with no Enter
    try t.expectEqualStrings("search.query", sc.strings.get(sc.chrome.focus));
}

test "the properties form opens with its field's text selected; Escape in it closes the form" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const sc = app.ed.?;
    const e = &sc.ed;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var rec = doc.RecordBuf.init(.label);
    for ([_][]const u8{ "b00001", "0", "0", "R0", "out" }) |f| {
        rec = try rec.field(arena.allocator(), f);
    }
    var ops = [_]doc.Op{.{ .insert = .{ .rec = rec } }};
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    const h, _ = e.active().?;
    try editor.apply.commit(e, &reqs, h, "label", &ops);
    _ = try editor.apply.applyReqs(e, &reqs);
    const id = e.project.doc(h).?.labels.items(.id)[0];
    try e.setSelection(&.{.init(.labels, @backingInt(id))});
    try run(e, "properties.edit", "");
    _ = try replay.run(&app, START ++ "frame\n");
    try t.expectEqualStrings("props.form.val.0", sc.strings.get(sc.chrome.focus));
    const ed = sc.chrome.edit.editor();
    try t.expectEqualStrings("out", ed.text());
    try t.expectEqual([2]u32{ 0, 3 }, ed.selection()); // typing replaces it
    const esc = std.fmt.comptimePrint("press {d}\nframe\nframe\n", .{ESCAPE});
    try run(e, "properties.edit", ""); // a run has a toolkit of its own: the keyboard again
    _ = try replay.run(&app, START ++ "frame\n" ++ esc);
    try t.expectEqual(.closed, e.form.state);
    try t.expect(sc.chrome.focus == .none);
    try t.expectEqual(@as(usize, 1), e.selected().len); // the canvas got no Escape
    const body = sc.strings.find("props.form.body").?;
    sc.chrome.keep(body, 40); // what the last object's rows were scrolled to
    try run(e, "properties.edit", "");
    _ = try replay.run(&app, START);
    try t.expectEqual(@as(f32, 0), sc.chrome.kept(body, 0));
}

test "another section of Settings and another cell's page start at their top" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const sc = app.ed.?;
    try run(&sc.ed, "view.settings", "");
    _ = try replay.run(&app, START);
    const list = sc.strings.find("dialog.settings.list").?;
    const page = sc.strings.find("cell.page").?;
    for ([_][]const u8{ "settings.group.1", "settings.group.all" }) |x| {
        sc.chrome.keep(list, 40);
        _ = try replay.run(&app, "frame\n");
        try t.expect(sc.chrome.kept(list, 0) > 0); // nothing else is shown: it stays
        try run(&sc.ed, x, "");
        _ = try replay.run(&app, "frame\n");
        try t.expectEqual(0, sc.chrome.kept(list, 0));
    }
    try run(&sc.ed, "settings.cancel", "");
    sc.chrome.keep(page, 40);
    try run(&sc.ed, "tab.new", "");
    _ = try replay.run(&app, START);
    try t.expectEqual(0, sc.chrome.kept(page, 0));
}

test "an open menu stays on its title when the tables are composed again" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const sc = app.ed.?;
    const at = try middle(&app, "menu.help");
    var rec: [512]u8 = undefined;
    _ = try replay.run(&app, try replay.clicks(&rec, &.{at}));
    try t.expectEqual(@as(u8, 1), sc.chrome.menus_len);
    sc.ed.theme.stale = true; // composes
    _ = try replay.run(&app, START);
    try t.expectEqual(@as(u8, 1), sc.chrome.menus_len);
    const id = sc.tables.nodes.items(.id)[sc.chrome.menus[0]];
    try t.expectEqualStrings("menu.help", sc.strings.get(id));
    // A dropdown whose node goes away with its pane (the last node) closes with it.
    try run(&sc.ed, "view.pane.explorer", "");
    _ = try replay.run(&app, START);
    sc.chrome.menus[0] = @intCast(sc.tables.nodes.len() - 1);
    sc.chrome.menus_len = 1;
    try run(&sc.ed, "view.pane.explorer", "");
    _ = try replay.run(&app, START);
    for (sc.chrome.menus[0..sc.chrome.menus_len]) |m| try t.expect(m < sc.tables.nodes.len());
    const old = sc.tables;
    var none: @import("../../../entity/ui/ui.zig").UiTables = .{};
    sc.chrome.moveTo(&old, &none);
    try t.expectEqual(@as(u8, 0), sc.chrome.menus_len);
}

test "a shape started from the toolbar begins at the first press on the canvas" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const sc = app.ed.?;
    _ = try replay.run(&app, START ++ "pointer 400 300\nframe\n");
    try run(&sc.ed, "tools.insert_rect", "tb.rect");
    _ = try replay.run(&app, "frame\n"); // the empty sheet's first steps make way
    var rec: [512]u8 = undefined;
    _ = try replay.run(&app, try replay.clicks(&rec, &.{.{ 300, 400 }}));
    try t.expect(sc.ed.g.tool == .shape); // the press began it, it did not end it
    const start = sc.ed.g.tool.shape.pts[0];
    const w = sc.ed.camera().toWorld(sc.ed.canvas, 300, 400);
    const snap: f64 = @floatFromInt(sc.ed.opts.snap);
    for (start, w) |p, q| try t.expect(@abs(@as(f64, @floatFromInt(p)) - q) <= snap);
    // From a key it begins at the pointer, as before: the first press ends it.
    try run(&sc.ed, "tools.insert_rect", "");
    _ = try replay.run(&app, try replay.clicks(&rec, &.{.{ 350, 450 }}));
    try t.expect(sc.ed.g.tool != .shape);
}

test "a copy during a paste leaves the records being placed alone" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const sc = app.ed.?;
    const e = &sc.ed;
    _ = try replay.run(&app, START ++ "pointer 300 300\nframe\n");
    var rec: [512]u8 = undefined;
    try run(e, "tools.insert_rect", "");
    _ = try replay.run(&app, "frame\n");
    _ = try replay.run(&app, try replay.clicks(&rec, &.{.{ 400, 400 }}));
    try t.expectEqual(@as(usize, 1), e.selected().len);
    try run(e, "edit.copy", "");
    try run(e, "edit.paste", "");
    try t.expect(e.g.tool == .place);
    const held = e.g.tool.place.what.paste;
    try run(e, "edit.copy", ""); // frees the clipboard the paste was made from
    try t.expect(held.ptr != e.clipboard.ptr);
    try t.expect(held[0].fields[1].ptr != e.clipboard[0].fields[1].ptr);
    _ = try replay.run(&app, try replay.clicks(&rec, &.{.{ 500, 300 }}));
    try t.expectEqual(@as(u32, 2), e.scene.objs.len());
}

test "a command's argument that is not UTF-8 is refused, not formatted" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const e = &app.ed.?.ed;
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    _ = try editor.dispatch.dispatch(e, &reqs, "view.pane", "\xc3\xa9\xff", "", .stream);
    try t.expectEqualStrings("view.pane: the argument is not UTF-8 text", e.status());
}

test "a cell of the library still draws as itself after the library is indexed again" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const sym = "schemify 1 shprim\n  prefix R\n\npin p inout 0 0\n\n" ++
        "impl spice spice\n  format spice \"{{name}} {{p}} 0\"\n\nline 0 0 {s} 0\n";
    const top = "schemify 1 shcomp\n\nimpl sch schematic\n\ninst a00001 ./m\n  at 0 0 R0\n  name X1\n" ++
        "inst a00002 ./n\n  at 0 500 R0\n  name X2\n" ++
        "inst a00003 core:ammeter\n  at 0 900 R0\n  name V1\n" ++
        "inst a00004 core:bsource\n  at 0 1300 R0\n  name B1\n" ++
        "inst a00005 core:cap\n  at 0 1700 R0\n  name C1\n";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "schemify.project", .data = "schemify 1 project\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "top.shcomp", .data = top });
    inline for (.{ .{ "m", "100" }, .{ "n", "900" } }) |c| {
        const text = std.fmt.comptimePrint(sym, .{c[1]});
        try tmp.dir.writeFile(t.io, .{ .sub_path = c[0] ++ ".shprim", .data = text });
    }
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &env };
    const file = try std.fs.path.join(a, &.{ root, "top.shcomp" });
    var app: App = .{ .ed = try Screen.create(&ctx, a, file) };
    defer app.deinit();
    const e = &app.ed.?.ed;
    _ = try replay.run(&app, START ++ "pointer 400 300\nframe\n");
    try t.expectEqual(@as(u32, 5), e.scene.objs.len());
    var before: [5][4]i32 = undefined;
    for (&before, 0..) |*b, k| b.* = e.scene.objs.bbox(k);
    // A new cell lands: the project's rows go behind `core`'s, `ammeter` to the row `m` had.
    const a_text = std.fmt.comptimePrint(sym, .{"500"});
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.shprim", .data = a_text });
    try e.saves.reindex.append(e.gpa, 0);
    _ = try replay.run(&app, START ++ "pointer 401 300\nframe\nframe\npointer 402 300\nframe\n");
    try t.expectEqual(@as(usize, 0), e.saves.reindex.items.len);
    try run(e, "view.symbol", ""); // and back: the scene is built from the cache again
    _ = try replay.run(&app, START ++ "pointer 400 301\nframe\n");
    try run(e, "view.schematic", "");
    _ = try replay.run(&app, START ++ "pointer 400 302\nframe\n");
    for (before, 0..) |b, k| try t.expectEqual(b, e.scene.objs.bbox(k));
    // A cell that goes away leaves fewer rows than the cache once held.
    try tmp.dir.deleteFile(t.io, "a.shprim");
    try editor.queue.command(e, "project.reload", "");
    _ = try replay.run(&app, START ++ "pointer 403 300\nframe\nframe\n");
    try t.expect(std.mem.startsWith(u8, e.status(), "project reloaded"));
    for (before, 0..) |b, k| try t.expectEqual(b, e.scene.objs.bbox(k));
}

/// The node with the keyboard after `keys` (USB HID codes) in a run of their own; "": none.
fn keyedBy(app: *App, keys: []const u8) ![]const u8 {
    var rec: std.ArrayList(u8) = .empty;
    defer rec.deinit(t.allocator);
    try rec.appendSlice(t.allocator, START);
    for (keys) |k| try rec.print(t.allocator, "press {d}\nframe\nframe\n", .{k});
    _ = try replay.run(app, rec.items);
    const sc = app.ed.?;
    if (sc.chrome.keyed == @import("../../../entity/ui/ui.zig").NO_NODE) return "";
    return sc.strings.get(sc.tables.nodes.items(.id)[sc.chrome.keyed]);
}

/// Gives node `name` the toolkit's keyboard in the next run.
fn focused(sc: *Screen, name: []const u8) void {
    const i = sc.tables.nodes.find(sc.strings.find(name).?).?;
    sc.toolkit_focus = gui.ui.idOf(&sc.tables, i);
}

const TAB = 43;
const ENTER = 40;
const DOWN = 81;

test "Tab walks a dialog's rows and the Explorer's list, whose arrows walk it; Enter presses" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const sc = app.ed.?;
    try run(&sc.ed, "view.settings", "");
    const tabs: [16]u8 = @splat(TAB);
    const n = for (1..12) |n| {
        if (std.mem.eql(u8, try keyedBy(&app, tabs[0..n]), "dialog.settings.nav.0")) break n;
    } else return error.NotReached;
    try t.expect(sc.ed.settings.group == null);
    var keys = tabs;
    keys[n] = ENTER;
    _ = try keyedBy(&app, keys[0 .. n + 1]);
    try t.expectEqualStrings("Canvas", sc.ed.settings.group.?);
    try run(&sc.ed, "settings.cancel", "");
    // The canvas has the keyboard until Tab: Enter there presses no row.
    try run(&sc.ed, "view.pane.explorer", "");
    try t.expectEqualStrings("", try keyedBy(&app, &.{ENTER}));
    const m = for (1..8) |m| { // from the last button of the icon bar
        focused(sc, "activity.settings");
        if (std.mem.startsWith(u8, try keyedBy(&app, tabs[0..m]), "explorer.")) break m;
    } else return error.NotReached;
    focused(sc, "activity.settings");
    var first: [64]u8 = undefined;
    const from = try std.fmt.bufPrint(&first, "{s}", .{try keyedBy(&app, tabs[0..m])});
    const cam = sc.ed.camera();
    keys = tabs;
    keys[m] = DOWN;
    focused(sc, "activity.settings");
    const to = try keyedBy(&app, keys[0 .. m + 1]);
    try t.expect(std.mem.startsWith(u8, to, "explorer."));
    try t.expect(!std.mem.eql(u8, from, to));
    try t.expectEqual(cam, sc.ed.camera()); // the canvas got no Down
}
