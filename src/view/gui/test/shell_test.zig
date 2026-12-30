//! The frame of the window, played through its own input: the menu bar and the context menus by
//! keyboard, a page beside its icon bar, the tabs, and the panes of a small window.
// tidy: allow-file(missing-assertion) replay tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const lcgf = @import("lcgf");
const replay = @import("lcgf_app").replay;
const gui = @import("../gui.zig");
const ui = @import("../../../entity/ui/ui.zig");
const platform = @import("../../../interactor/platform/platform.zig");
const app_mod = @import("../../../app.zig");

const Screen = app_mod.Screen;
const SETTLE = "frame\nviewport 800 600\nframe\npointer 400 300\nframe\n";
/// HID codes.
const F10 = "press 67\nframe\n";
const DOWN = "press 81\nframe\n";
const RIGHT = "press 79\nframe\n";
const ESCAPE = "press 41\nframe\n";
const ENTER = "press 40\nframe\n";
/// A right click on the empty sheet, beside the list of first steps.
const CLICK = "pointer 100 500\nframe\nbuttons right\nframe\nbuttons\nframe\nframe\n";

const Window = struct {
    env: std.process.Environ.Map,
    app: app_mod.App,
    last: replay.Run = undefined,

    fn init(w: *Window) !void {
        w.env = .init(t.allocator);
        const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &w.env };
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        w.app = .{ .ed = try Screen.create(&ctx, arena.allocator(), null) };
        try w.play("");
    }

    fn deinit(w: *Window) void {
        w.app.deinit();
        w.env.deinit();
    }

    fn sc(w: *Window) *Screen {
        return w.app.ed.?;
    }

    fn play(w: *Window, what: []const u8) !void {
        var buf: [1024]u8 = undefined;
        w.last = try replay.run(&w.app, try std.fmt.bufPrint(&buf, SETTLE ++ "{s}", .{what}));
    }

    fn at(w: *Window, name: []const u8) !lcgf.types.Rect {
        const s = w.sc();
        const sym = s.strings.find(name) orelse return error.NoSuchNode;
        const i = s.tables.nodes.find(sym) orelse return error.NoSuchNode;
        return app_mod.laidRect(&w.last, gui.ui.idOf(&s.tables, i)) orelse error.NotLaidOut;
    }

    /// `button` pressed on `from` and let go on `to`.
    fn press(w: *Window, from: []const u8, to: []const u8, button: []const u8) !void {
        const a, const b = .{ replay.center(try w.at(from)), replay.center(try w.at(to)) };
        var buf: [512]u8 = undefined;
        const f = "pointer {d} {d}\nframe\nbuttons {s}\nframe\npointer {d} {d}\nframe\n" ++
            "pointer {d} {d}\nframe\nbuttons\nframe\nframe\n";
        try w.play(try std.fmt.bufPrint(&buf, f, .{ a[0], a[1], button, b[0], b[1], b[0], b[1] }));
    }

    /// The row Enter runs.
    fn marked(w: *Window) []const u8 {
        const s = w.sc();
        return s.strings.get(s.tables.nodes.items(.id)[s.chrome.hl]);
    }

    fn label(w: *Window, i: ui.NodeIx) []const u8 {
        const s = w.sc();
        return s.strings.get(s.tables.nodes.items(.label)[i]);
    }
};

test "F10 opens the menu bar on its first item, the arrows walk it, F10 closes it" {
    var w: Window = undefined;
    try w.init();
    defer w.deinit();
    try w.play(F10);
    const ch = &w.sc().chrome;
    try t.expectEqual(1, ch.menus_len);
    try t.expectEqualStrings("File", w.label(ch.menus[0]));
    try t.expectEqualStrings("New schematic", w.label(ch.hl));
    try w.play(RIGHT);
    try t.expectEqualStrings("Edit", w.label(ch.menus[0]));
    // What can do nothing now is passed over: there is no edit to undo and nothing to cut.
    try t.expectEqualStrings("Select all", w.label(ch.hl));
    try w.play(F10);
    try t.expectEqual(0, ch.menus_len);
}

test "a context menu takes the arrows and Enter; its Escape leaves the canvas alone" {
    var w: Window = undefined;
    try w.init();
    defer w.deinit();
    const e = &w.sc().ed;
    try w.play(CLICK);
    try t.expect(e.dialogs.open == .ctx);
    const cam = e.camera();
    try w.play(DOWN);
    try t.expectEqualStrings("Select all", w.label(w.sc().chrome.hl)); // Paste is off
    try t.expectEqual(cam, e.camera()); // the arrow is not the canvas's
    // The pointer that comes onto a row takes the mark, and the arrows go on from there.
    const on = replay.center(try w.at("dialog.ctx.row.4"));
    var buf: [64]u8 = undefined;
    try w.play(try std.fmt.bufPrint(&buf, "pointer {d} {d}\nframe\nframe\n", .{ on[0], on[1] }));
    try t.expectEqualStrings("dialog.ctx.row.4", w.marked());
    try w.play(DOWN);
    try t.expectEqualStrings("dialog.ctx.row.5", w.marked());
    e.g.tool = .unselect_armed;
    try w.play(ESCAPE);
    try t.expect(e.dialogs.open == .none);
    try t.expect(e.g.tool == .unselect_armed); // nor is Escape
    e.g.tool = .idle;
    try w.play(CLICK);
    try w.play(DOWN ++ DOWN ++ ENTER);
    try t.expect(e.dialogs.open == .choose); // Insert a part
}

test "beside a page one press does what the control says; the page's own icon closes it" {
    var w: Window = undefined;
    try w.init();
    defer w.deinit();
    const e = &w.sc().ed;
    try w.press("activity.settings", "activity.settings", "left");
    try t.expect(e.dialogs.open == .settings);
    try w.press("activity.packages", "activity.packages", "left");
    try t.expect(e.dialogs.open == .store);
    try w.press("activity.explorer", "activity.explorer", "left");
    try t.expect(e.dialogs.open == .none and e.docks.isOpen("explorer"));
    try w.press("activity.settings", "activity.settings", "left");
    try w.press("menu.view", "menu.view", "left");
    try t.expectEqual(1, w.sc().chrome.menus_len);
    try w.play(ESCAPE); // the menu's
    try t.expect(e.dialogs.open == .settings);
    try w.press("activity.settings", "activity.settings", "left");
    try t.expect(e.dialogs.open == .none);
}

test "a tab is dragged to another place, closed by the middle button, and has a menu" {
    var w: Window = undefined;
    try w.init();
    defer w.deinit();
    const e = &w.sc().ed;
    const tabs = &e.session.tabs;
    for (0..2) |_| try w.press("tab.new", "tab.new", "left");
    const first = tabs.tabs.items[0].block;
    try w.press("tab.0", "tab.2", "left");
    try t.expectEqual(3, tabs.tabs.items.len);
    try t.expectEqual(first, tabs.tabs.items[2].block);
    try w.press("tab.1", "tab.1", "middle");
    try t.expectEqual(2, tabs.tabs.items.len);
    try w.press("tab.1", "tab.1", "right");
    try t.expect(e.dialogs.open == .tab_menu);
    try w.play(DOWN ++ DOWN ++ ENTER); // Close the others
    try t.expectEqual(1, tabs.tabs.items.len);
    try t.expectEqual(first, tabs.tabs.items[0].block);
}

test "a small window takes from the side panes, not from the drawing" {
    var w: Window = undefined;
    try w.init();
    defer w.deinit();
    try w.press("activity.explorer", "activity.explorer", "left");
    try w.press("activity.agent", "activity.agent", "left");
    try w.play("frame\nframe\n");
    const drawing = try w.at("stage"); // with its rail of tools
    try t.expect(drawing.x1 - drawing.x0 >= 320);
    for ([_][]const u8{ "dock.left", "dock.right" }) |name| {
        const r = try w.at(name);
        try t.expect(r.x1 - r.x0 >= 150 and r.x1 <= 800);
    }
    const chat = try w.at("dock.right"); // the row under its message box
    try t.expect(chat.x1 - chat.x0 >= 278);
    try w.press("activity.agent", "activity.agent", "left");
    // Dragged past its least the pane keeps it; a double click gives it its own width back.
    const line = try w.at("dock.left");
    var buf: [256]u8 = undefined;
    const drag = "pointer {d} 200\nframe\nbuttons left\nframe\npointer 50 200\nframe\nbuttons\n" ++
        "frame\nframe\n";
    try w.play(try std.fmt.bufPrint(&buf, drag, .{line.x1 + 2}));
    const least = try w.at("dock.left");
    try t.expectApproxEqAbs(150, least.x1 - least.x0, 1);
    const twice = "pointer {d} 200\nframe\nbuttons left\nframe\nbuttons\nframe\n" ++
        "buttons left\nframe\nbuttons\nframe\nframe\nframe\n";
    try w.play(try std.fmt.bufPrint(&buf, twice, .{least.x1 + 2}));
    const own = try w.at("dock.left");
    try t.expectApproxEqAbs(240, own.x1 - own.x0, 1);
}
