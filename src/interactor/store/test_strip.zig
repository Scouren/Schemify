//! The marketplace's strip of tabs at the narrowest window, with eight installed ones of long
//! titles: one line, scrolled by the wheel and by its arrows and not with the list under it, the
//! open tab always in view. And the themes, which are no tab of it: both ways to their list, and
//! back.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks

const std = @import("std");
const t = std.testing;
const store = @import("../../entity/store/store.zig");
const config = @import("../../entity/config/config.zig");
const editor = @import("../commands/editor.zig");
const lcgf = @import("lcgf");
const replay = @import("lcgf_app").replay;
const overlay_test = @import("test_overlay.zig");

const World = overlay_test.World;
const Rect = lcgf.types.Rect;
const STRIP = "core.store.tabs";

const PACKS = blk: {
    var out: [8]store.view.PackTab = undefined;
    for (&out, 0..) |*x, i| x.* = .{
        .package = "p",
        .key = std.fmt.comptimePrint("p{d}", .{i}),
        .title = std.fmt.comptimePrint("Measurements of group {d}", .{i}),
        .shipped = false,
        .item = "p",
    };
    break :blk out;
};

fn rect(w: *World, s: *const replay.Run, name: []const u8) !Rect {
    return overlay_test.rectOf(s, w.sc(), name);
}

/// Frames in a window `wide` px wide after `what`.
fn play(w: *World, wide: u32, what: []const u8) !replay.Run {
    var rec: [256]u8 = undefined;
    const f = "frame\nviewport {d} 500\nframe\n{s}frame\nframe\nframe\n";
    return replay.run(&w.app, try std.fmt.bufPrint(&rec, f, .{ wide, what }));
}

/// Tab `name` is whole inside the strip, clear of its arrows.
fn inView(w: *World, s: *const replay.Run, name: []const u8) !bool {
    const in = try rect(w, s, STRIP);
    const r = try rect(w, s, name);
    return r.x0 >= in.x0 - 0.5 and r.x1 <= in.x1 + 0.5;
}

fn offset(w: *World, name: []const u8) f32 {
    const sc = w.sc();
    return sc.chrome.kept(sc.strings.find(name).?, 0);
}

test "eight long tabs: one line that scrolls sideways, the open one in view" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    w.sc().ed.store.tabs = &PACKS;
    defer w.sc().ed.store.tabs = &.{};
    var s = try w.frame();
    s = try w.click(&s, "activity.packages");
    s = try play(&w, 640, "");
    const first = try rect(&w, &s, "core.store.tab.plugin");
    const last = try rect(&w, &s, "core.store.tab.pack-p7");
    const in = try rect(&w, &s, STRIP);
    try t.expectEqual(first.y0, last.y0); // one line, the tabs at their full width
    try t.expect(last.x1 - last.x0 > 130 and last.x0 > in.x1);
    try t.expect(try inView(&w, &s, "core.store.tab.plugin"));
    // The plain wheel and the sideways one move the strip, and nothing under it.
    var rec: [128]u8 = undefined;
    const at = [2]f32{ in.x0 + 60, (in.y0 + in.y1) / 2 };
    for ([_][]const u8{ "0 -2", "-2 0" }) |turn| {
        const was = offset(&w, STRIP);
        const f = "pointer {d} {d}\nframe\nwheel {s}\nframe\nwheel 0 0\n";
        s = try play(&w, 640, try std.fmt.bufPrint(&rec, f, .{ at[0], at[1], turn }));
        try t.expect(offset(&w, STRIP) >= was + 60);
        try t.expectEqual(0, offset(&w, "dialog.store.list"));
    }
    try t.expect(!try inView(&w, &s, "core.store.tab.plugin")); // the wheel may leave the open one
    // The arrow at the side with more: to the end, where there is none.
    for (0..20) |_| {
        const press = "pointer {d} {d}\nframe\nbuttons left\nframe\nbuttons\n";
        s = try play(&w, 640, try std.fmt.bufPrint(&rec, press, .{ in.x1 - 8, at[1] }));
        if (w.sc().ed.store.view.tab == .pack) break;
        if (try inView(&w, &s, "core.store.tab.pack-p7")) break;
    }
    try t.expect(try inView(&w, &s, "core.store.tab.pack-p7"));
    try t.expectEqual(.plugin, w.sc().ed.store.view.tab); // an arrow opens no tab
    // Whoever opens a tab, it is in view; so it is in a narrower window.
    try w.cmd("store.tab.plugin", "", "");
    s = try play(&w, 640, "");
    for ([_][]const u8{ "p4", "p0", "p7", "p2" }) |key| {
        try w.cmd("store.tab.pack-p9", "", ""); // nobody's
        const name = try std.fmt.allocPrint(w.arena.allocator(), "store.tab.pack-{s}", .{key});
        try w.cmd(name, "", "");
        const id = try std.fmt.allocPrint(w.arena.allocator(), "core.{s}", .{name});
        s = try play(&w, 900, "");
        errdefer std.debug.print("{s}: {any} in {any} at {d}\n", .{
            id, rect(&w, &s, id), rect(&w, &s, STRIP), offset(&w, STRIP),
        });
        try t.expect(try inView(&w, &s, id));
        s = try play(&w, 480, "");
        try t.expect(try inView(&w, &s, id));
    }
}

test "the themes: no tab, two ways to their list, and the way back" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const e = &w.sc().ed;
    var out: std.ArrayList(config.Request) = .empty;
    const a = w.arena.allocator();
    var cfg: config.Config = try .fromSource(t.allocator, "", null, &.{}, a, &out);
    defer cfg.deinit();
    editor.settings_cmd.attach(e, &cfg);
    defer e.cfg = null;
    _ = try w.frame();
    // From the View menu.
    try t.expectEqualStrings("More themes…", overlay_test.labelOf(w.sc(), "view.store.theme"));
    try w.cmd("view.store.theme", "", "view.store.theme");
    var s = try w.frame();
    try t.expectEqual(.theme, e.store.view.tab);
    try t.expect(w.sc().strings.find("core.store.tab.theme") == null);
    try t.expectEqualStrings("‹ Marketplace", overlay_test.labelOf(w.sc(), "core.store.back"));
    s = try w.click(&s, "core.store.back");
    try t.expectEqual(.plugin, e.store.view.tab);
    s = try w.frame();
    _ = try rect(&w, &s, "core.store.tab.pdk");
    // The tabs two plugins draw are not there without them.
    try t.expectError(error.NoSuchNode, rect(&w, &s, "core.store.tab.layout"));
    try w.cmd("store.close", "", "");
    // From Settings, beside the choice of a theme; and back there.
    try w.cmd("view.settings", "appearance", "");
    s = try w.frame();
    s = try w.click(&s, "dialog.settings.more_themes");
    try t.expectEqual(.theme, e.store.view.tab);
    s = try w.frame();
    s = try w.click(&s, "core.store.back");
    try t.expect(e.dialogs.open == .settings);
    // The marketplace itself opens on its own tabs, and a search of it finds a theme.
    try w.cmd("settings.cancel", "", "");
    try w.cmd("view.store", "", "");
    try t.expectEqual(.plugin, e.store.view.tab);
    try w.cmd("store.search", "modern", "dialog.store.search");
    _ = try w.frame();
    const i = for (e.store.items, 0..) |it, i| {
        if (it.kind == .theme) break i;
    } else return error.NoTheme;
    var id: [64]u8 = undefined;
    _ = overlay_test.labelOf(w.sc(), try std.fmt.bufPrint(&id, "dialog.store.it.{d}.name", .{i}));
}
