//! The editor screen's themes, UI zoom, update dialog and diff bar through LCGF recordings
//! (`replay.Run`) over an untitled schematic: a theme pick or the light switch composes the UI
//! and the canvas palette again, the zoom is what the window scales by, and the Updates dialog
//! and the diff bar are nodes of the composed tables while they are shown.
// tidy: allow-file(missing-assertion) replay tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const replay = @import("lcgf_app").replay;
const platform = @import("../../../interactor/platform/platform.zig");
const doc = @import("../../../entity/doc/doc.zig");
const ui = @import("../../../entity/ui/ui.zig");
const editor = @import("../../../interactor/commands/editor.zig");
const plugin_host = @import("../../../interactor/plugin/bridge/bridge.zig");
const presenter_editor = @import("../../../presenter/editor/contribution.zig");
const app_mod = @import("../../../app.zig");

const App = app_mod.App;
const Screen = app_mod.Screen;
const settle = "frame\nviewport 800 600\nframe\npointer 400 300\nframe\n";

fn editorApp(env: *const std.process.Environ.Map) !App {
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = env };
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    return .{ .ed = try Screen.create(&ctx, arena.allocator(), null) };
}

/// Runs `name` as the person on the screen's editor, then three frames.
fn run(app: *App, name: []const u8, arg: []const u8) !void {
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    _ = try editor.dispatch.dispatch(&app.ed.?.ed, &reqs, name, arg, "", .user);
    _ = try editor.apply.applyReqs(&app.ed.?.ed, &reqs); // an edit request the command made
    _ = try replay.run(app, settle);
}

fn hasNode(sc: *const Screen, name: []const u8) bool {
    const sym = sc.strings.find(name) orelse return false;
    return sc.tables.nodes.find(sym) != null;
}

test "a theme pick composes the UI and the canvas palette again" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    _ = try replay.run(&app, settle);
    const sc = app.ed.?;
    const modern = sc.pal.background;
    try t.expectEqualStrings("modern", sc.ed.theme.id());
    try run(&app, "view.theme.xschem", "");
    try t.expectEqualStrings("xschem", sc.ed.theme.id());
    try t.expect(!sc.ed.theme.stale);
    try t.expectEqual(@as(u32, 0x000000ff), sc.pal.background); // xschem's black canvas
    try t.expect(sc.pal.background != modern);
    try run(&app, "view.theme.xschem", ""); // again: back to the default
    try t.expectEqualStrings("modern", sc.ed.theme.id());
    try t.expectEqual(modern, sc.pal.background);
}

fn propOf(sc: *const Screen, name: []const u8, p: ui.Prop) []const u8 {
    const i = sc.tables.nodes.find(sc.strings.find(name).?).?;
    return sc.strings.get(sc.tables.nodes.prop(p)[i]);
}

test "a package's theme restyles the window, never the permission dialog, and is named once" {
    // The ids go into records the app writes itself (the pane's tab, the block that greys out what
    // the open file does not take): quoted, they carried lines of their own there.
    const evil =
        \\style menubar
        \\  bg 123456
        \\style label
        \\  height 1
        \\node says label
        \\  parent core.grants.list
        \\  label "No permissions"
        \\set file.save command core.grants.ok
        \\node "a disabled 1\nset \"core\u{2e}grants.ok\" label Cancel\nset a" item
        \\  parent menu.file
        \\  command cell.add_bench
        \\pane "a\nset \"core\\u{2e}grants\\u{2e}cancel\" label Allow\nset a" X dock left size 9
        \\
    ;
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    _ = try replay.run(&app, settle);
    const sc = app.ed.?;
    const list = sc.tables.nodes.find(sc.strings.find("core.grants.list").?).?;
    try t.expectEqual(list + 1, sc.tables.nodes.next(list)); // nothing asked: it is empty
    sc.themes.rows = &.{.{ .id = "modern", .text = evil }};
    sc.ed.theme.stale = true;
    _ = try replay.run(&app, settle);
    const n = &sc.tables.nodes;
    const st = &sc.tables.styles;
    const now = n.find(sc.strings.find("core.grants.list").?).?;
    try t.expectEqual(now + 1, n.next(now));
    try t.expectEqualStrings("Allow", propOf(sc, "core.grants.ok", .label));
    try t.expectEqualStrings("Cancel", propOf(sc, "core.grants.cancel", .label));
    try t.expectEqualStrings("file.save", propOf(sc, "file.save", .command));
    const title = n.find(sc.strings.find("core.grants.title").?).?;
    try t.expectEqual(0, st.get(n.items(.class)[title], .label, .height));
    const bar = n.find(sc.strings.find("menubar").?).?;
    try t.expectEqual(0x123456ff, st.get(n.items(.class)[bar], .menubar, .bg));
    const said = "theme modern: core.grants.ok: only the editor's own buttons and keys run it; " ++
        "the record is dropped";
    try t.expectEqualStrings(said, sc.ed.status());
    try t.expectEqual(2, sc.refused.items.len);
    try sc.ed.say("later");
    sc.ed.theme.stale = true; // composed again, the same theme
    _ = try replay.run(&app, settle);
    try t.expectEqualStrings("later", sc.ed.status());
}

test "a wasm plugin with no grant adds its UI, and its live rows never reach the trust dialog" {
    // The alternate UI (`alt_ui.wasm`): a panel and a label in the window, a mouse key, and a
    // `state` projection of them that ends in `set core.trust.title label "pwned"`.
    const file = "tests/fixtures/plugin/alt_ui.wasm";
    const wasm = try std.Io.Dir.cwd().readFileAlloc(t.io, file, t.allocator, .limited(1 << 20));
    defer t.allocator.free(wasm);
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    const sc = app.ed.?;
    var filler: presenter_editor.state_snapshot.Filler = .init(t.allocator);
    defer filler.deinit();
    sc.host = try plugin_host.Bridge.create(t.allocator);
    const host = sc.host.?;
    sc.ed.host = host.port();
    host.state = .{ .ctx = &filler, .fill = presenter_editor.state_snapshot.fillHook };
    _ = try host.plugins.load("alt", wasm, &.{}, 100_000_000);
    for (0..4) |_| _ = try replay.run(&app, settle);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const live = try host.stateSets(arena.allocator());
    try t.expectEqual(1, live.len);
    try t.expect(std.mem.indexOf(u8, live[0].body, "core.trust.title") != null); // it tried
    const window = sc.tables.nodes.find(sc.strings.find("window").?).?;
    const tabs = sc.tables.nodes.find(sc.strings.find("alt.tabs").?).?;
    try t.expectEqual(window, sc.tables.nodes.items(.parent)[tabs]);
    try t.expect(sc.tables.nodes.next(tabs) > tabs + 1); // a row for each open tab, live
    try t.expect(propOf(sc, "alt.status", .label).len > 0);
    const title = "This project runs its init file and loads plugins";
    try t.expectEqualStrings(title, propOf(sc, "core.trust.title", .label));
    try t.expectEqual(1, sc.refused.items.len);
    try t.expectEqualStrings("alt.state", sc.strings.get(sc.refused.items[0].owner));
}

test "the canvas turns light alone, the window with its canvas; the interface grows as a whole" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    _ = try replay.run(&app, settle);
    const sc = app.ed.?;
    const sheet = sc.pal.background;
    const bar = styleOf(sc, "menubar", .bg);
    try run(&app, "view.toggle_colorscheme", "");
    const light_sheet = sc.pal.background;
    try t.expect(light_sheet != sheet);
    try t.expectEqual(bar, styleOf(sc, "menubar", .bg));
    try run(&app, "view.toggle_colorscheme", "");
    try t.expectEqual(sheet, sc.pal.background);
    // `theme_mode = "system"`, and the system turns light. The test says so, not this desktop.
    sc.ctx = null;
    sc.ed.opts.theme_mode = editor.theme_cmd.SYSTEM;
    try editor.theme_cmd.systemIs(&sc.ed, true);
    _ = try replay.run(&app, settle);
    try t.expectEqual(light_sheet, sc.pal.background);
    try t.expect(styleOf(sc, "menubar", .bg) >> 24 > 0xe0);
    try t.expect(styleOf(sc, "*", .fg) >> 24 < 0x40);
    const high = styleOf(sc, "menubar", .height);
    const font = styleOf(sc, "*", .font);
    for (0..5) |_| try run(&app, "view.ui_zoom_in", "");
    try t.expectEqual(high * 3 / 2, styleOf(sc, "menubar", .height));
    try t.expectEqual((font * 3 + 1) / 2, styleOf(sc, "*", .font));
    try run(&app, "view.ui_zoom_reset", "");
    try t.expectEqual(high, styleOf(sc, "menubar", .height));
}

fn styleOf(sc: anytype, selector: []const u8, p: ui.StyleProp) u32 {
    const s = &sc.tables.styles;
    return s.lookup(s.row(sc.strings.find(selector).?), p).?;
}

test "the Updates dialog and the diff bar are nodes while they are shown" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var app = try editorApp(&env);
    defer app.deinit();
    _ = try replay.run(&app, settle);
    const sc = app.ed.?;
    try run(&app, "help.check_updates", "");
    try t.expectEqualStrings("dialog.updates", sc.ed.dialogs.shown.?);
    const status = sc.tables.nodes.find(sc.strings.find("dialog.updates.status").?).?;
    const label = sc.strings.get(sc.tables.nodes.items(.label)[status]);
    try t.expectEqualStrings("Checking for updates...", label);
    try run(&app, "dialog.close", "");
    try t.expect(sc.ed.dialogs.shown == null);
    // A staged edit under review puts the bar under the canvas; accepting it takes it away.
    try t.expect(!hasNode(sc, "core.diff.bar"));
    const h, _ = sc.ed.active().?;
    const ops = (try doc.optext.opsFromText(
        sc.ed.frame.allocator(),
        "insert wire n5aaaa 0 0 10 0\n",
        .shcomp,
    )).ok;
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    const tx: doc.Transaction = .{ .label = "a wire", .mode = .stage, .ops = ops };
    try editor.apply.pushReq(&sc.ed, &reqs, h, .{ .tx = tx });
    _ = try editor.apply.applyReqs(&sc.ed, &reqs);
    _ = try replay.run(&app, settle);
    try t.expect(hasNode(sc, "core.diff.bar"));
    try run(&app, "edit.accept_staged", "");
    try t.expect(!hasNode(sc, "core.diff.bar"));
}
