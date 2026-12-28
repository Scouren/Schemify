//! Replay tests of the main area's halves in the whole editor window: the strip's clicks, its
//! right click and the menu's rows, the divider, small windows, tabs, and the keys while another
//! view is in front. Real presses at the laid-out places.
// tidy: allow-file(missing-assertion) replay tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const lcgf = @import("lcgf");
const replay = @import("lcgf_app").replay;
const gui = @import("../gui.zig");
const platform = @import("../../../interactor/platform/platform.zig");
const session = @import("../../../entity/session/session.zig");
const app_mod = @import("../../../app.zig");

const App = app_mod.App;
const Pane = session.work.Pane;
const Rect = lcgf.types.Rect;

/// The app in a window of its own size, pressed at nodes.
pub const Window = struct {
    env: std.process.Environ.Map,
    app: App,
    size: [2]u32 = .{ 1280, 800 },
    last: replay.Run = undefined,

    /// The editor over an untitled schematic.
    pub fn init(w: *Window) !void {
        w.* = .{ .env = .init(t.allocator), .app = undefined };
        const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &w.env };
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        w.app = .{ .ed = try .create(&ctx, arena.allocator(), null) };
        try w.play("");
    }

    /// Frees the app.
    pub fn deinit(w: *Window) void {
        w.app.deinit();
        w.env.deinit();
    }

    /// Plays `records` in a settled window, then settles it again.
    pub fn play(w: *Window, records: []const u8) !void {
        var buf: [1024]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "frame\nviewport {d} {d}\nframe\npointer 3 3\n" ++
            "frame\n{s}frame\npointer 2 3\nframe\npointer 3 3\nframe\npointer 2 3\nframe\n", .{
            w.size[0], w.size[1], records,
        });
        w.last = try replay.runWith(&w.app, text, .{ .size = .{ 1600, 900 } });
    }

    /// Where node `name` is; an error when it is not laid out.
    pub fn at(w: *const Window, name: []const u8) !Rect {
        const sc = w.app.ed.?;
        const sym = sc.strings.find(name) orelse return error.NoSuchNode;
        const i = sc.tables.nodes.find(sym) orelse return error.NoSuchNode;
        const r = app_mod.laidRect(&w.last, gui.ui.idOf(&sc.tables, i)) orelse
            return error.NotLaidOut;
        return if (r.x1 > r.x0 and r.y1 > r.y0) r else error.NotLaidOut;
    }

    /// A click with `button` in the middle of node `name`.
    pub fn press(w: *Window, name: []const u8, button: []const u8) !void {
        const p = replay.center(try w.at(name));
        var buf: [256]u8 = undefined;
        try w.play(try std.fmt.bufPrint(&buf, "pointer {d} {d}\nframe\nbuttons {s}\nframe\n" ++
            "buttons\nframe\n", .{ p[0], p[1], button }));
    }

    /// The menu row labelled `label`, clicked after a right click on `name`.
    pub fn choose(w: *Window, name: []const u8, label: []const u8) !void {
        try w.press(name, "right");
        const sc = w.app.ed.?;
        var buf: [64]u8 = undefined;
        for (0..8) |i| {
            const id = try std.fmt.bufPrint(&buf, "dialog.ctx.row.{d}", .{i});
            const n = sc.tables.nodes.find(sc.strings.find(id) orelse break) orelse break;
            const said = sc.strings.get(sc.tables.nodes.items(.label)[n]);
            if (std.mem.eql(u8, said, label)) return w.press(id, "left");
        }
        return error.NoSuchRow;
    }

    /// The panes on screen.
    pub fn seen(w: *const Window) []const Pane {
        return w.app.ed.?.ed.session.tabs.area().?.shown();
    }
};

test "a right click on a strip button opens its view at each side of the canvas" {
    var w: Window = undefined;
    try w.init();
    defer w.deinit();
    const whole = try w.at("canvas");
    const sides = [_]struct { []const u8, usize, bool }{
        .{ "Open to the right", 0, false },
        .{ "Open to the left", 0, true },
        .{ "Open above", 1, true },
        .{ "Open below", 1, false },
    };
    for (sides) |x| {
        try w.choose("switch.docs", x[0]);
        const cv, const page = .{ try w.at("canvas"), try w.at("docs.pane") };
        const a, const b = if (x[2]) .{ page, cv } else .{ cv, page };
        const lo = [2][2]f32{ .{ a.x0, a.y0 }, .{ b.x0, b.y0 } };
        const hi = [2][2]f32{ .{ a.x1, a.y1 }, .{ b.x1, b.y1 } };
        try t.expect(lo[1][x[1]] >= hi[0][x[1]]); // one after the other
        try t.expectEqual(lo[0][1 - x[1]], lo[1][1 - x[1]]); // as long as each other
        try t.expectEqual(hi[0][1 - x[1]], hi[1][1 - x[1]]);
        try t.expectEqual(whole.x1, hi[1][0]);
        try t.expectEqual(whole.y1, hi[1][1]);
        // Closing it with its own x: the canvas has its room back.
        const strip = if (x[2]) "switch.close" else "switch.2.close";
        try w.press(strip, "left");
        try t.expectEqual(whole, try w.at("canvas"));
    }
}

test "a click shows a view in its own half, and the two change places" {
    var w: Window = undefined;
    try w.init();
    defer w.deinit();
    try w.press("switch.docs", "left");
    try t.expectEqualSlices(Pane, &.{.docs}, w.seen());
    const page = try w.at("docs.pane");
    try t.expect(page.x1 - page.x0 > 1000); // the whole area, not its width beside the canvas
    try t.expectError(error.NoSuchNode, w.at("canvas"));
    try w.choose("switch.schematic", "Open to the left");
    try t.expectEqualSlices(Pane, &.{ .canvas, .docs }, w.seen());
    try w.press("switch.2.cell", "left"); // the docs' half
    try t.expectEqualSlices(Pane, &.{ .canvas, .settings }, w.seen());
    try w.press("switch.cell", "left"); // the canvas' half asks for what the other one has
    try t.expectEqualSlices(Pane, &.{ .settings, .canvas }, w.seen());
    try w.choose("switch.cell", "Swap the two halves");
    try t.expectEqualSlices(Pane, &.{ .canvas, .settings }, w.seen());
    try w.choose("switch.schematic", "Close this half");
    try t.expectEqualSlices(Pane, &.{.settings}, w.seen());
}

test "the divider is dragged, and turning the halves puts it back in the middle" {
    var w: Window = undefined;
    try w.init();
    defer w.deinit();
    try w.choose("switch.docs", "Open below");
    var cv = try w.at("canvas");
    const area = w.app.ed.?.ed.area;
    try t.expectApproxEqAbs(@as(f32, @floatCast(area.height() / 2)), cv.y1 - cv.y0, 4);
    var buf: [256]u8 = undefined;
    const mid = [2]f32{ (cv.x0 + cv.x1) / 2, cv.y1 + 2 };
    try w.play(try std.fmt.bufPrint(&buf, "pointer {d} {d}\nframe\nbuttons left\nframe\n" ++
        "pointer {d} {d}\nframe\nbuttons\nframe\n", .{ mid[0], mid[1], mid[0], mid[1] - 100 }));
    const high = cv.y1 - cv.y0;
    cv = try w.at("canvas");
    try t.expectApproxEqAbs(high - 100, cv.y1 - cv.y0, 3);
    try w.choose("switch.docs", "Open to the right");
    const page = try w.at("docs.pane");
    try t.expectApproxEqAbs(@as(f32, 560), page.x1 - page.x0, 1); // its own width again
}

test "a window without room shows the half with the keyboard, and the other comes back" {
    var w: Window = undefined;
    try w.init();
    defer w.deinit();
    try w.choose("switch.docs", "Open to the right");
    w.size = .{ 600, 500 };
    try w.play("");
    try t.expectError(error.NoSuchNode, w.at("docs.pane")); // the canvas kept the keyboard
    const cv = try w.at("canvas");
    try t.expect(cv.x1 - cv.x0 > 500);
    w.size = .{ 1280, 800 };
    try w.play("");
    _ = try w.at("docs.pane");
}

test "each tab has its halves, and a new one starts like the one it came from" {
    var w: Window = undefined;
    try w.init();
    defer w.deinit();
    try w.choose("switch.docs", "Open to the right");
    try w.press("tab.new", "left");
    const tabs = &w.app.ed.?.ed.session.tabs;
    try t.expectEqual(@as(usize, 2), tabs.tabs.items.len);
    try t.expectEqualSlices(Pane, &.{ .canvas, .docs }, w.seen());
    try w.press("switch.2.close", "left");
    try t.expectEqualSlices(Pane, &.{.canvas}, w.seen());
    try w.press("tab.0", "left");
    try t.expectEqualSlices(Pane, &.{ .canvas, .docs }, w.seen());
}

test "an editing key waits for a press on the schematic" {
    var w: Window = undefined;
    try w.init();
    defer w.deinit();
    const e = &w.app.ed.?.ed;
    try w.choose("switch.docs", "Open to the right");
    const w_key = "press 26\nframe\nrelease 26\nframe\n"; // `w`: insert a wire
    try w.press("docs.page", "left");
    try w.play(w_key);
    try t.expect(e.g.tool == .idle);
    try t.expectEqualStrings("click the schematic to edit it", e.status());
    const cv = try w.at("canvas");
    var buf: [128]u8 = undefined;
    const click = "pointer {d} {d}\nframe\nbuttons left\nframe\nbuttons\nframe\n" ++ w_key;
    try w.play(try std.fmt.bufPrint(&buf, click, .{ cv.x0 + 60, cv.y1 - 60 }));
    try t.expect(e.g.tool == .wire);
}

test "the strip of the narrowest half shown has all its buttons, and its x, inside the half" {
    var w: Window = undefined;
    try w.init();
    defer w.deinit();
    try w.choose("switch.layout", "Open to the right");
    const wide = try w.at("switch.schematic");
    var buf: [32]u8 = undefined;
    const rail: u32 = @intFromFloat((try w.at("canvas")).x0);
    w.size = .{ rail + 2 * 320 + 8, 500 };
    try w.play("");
    const seen = @import("../../../interactor/commands/editor.zig").work_cmd.seen(&w.app.ed.?.ed).?;
    try t.expectEqual(@as(usize, 2), seen.len); // there is room for both
    const halves = [_][2][]const u8{ .{ "canvas", "switch" }, .{ "layout.canvas", "switch.2" } };
    for (halves) |h| {
        const half = try w.at(h[0]);
        for ([_][]const u8{ "schematic", "symbol", "layout", "docs", "cell", "close" }) |n| {
            const r = try w.at(try std.fmt.bufPrint(&buf, "{s}.{s}", .{ h[1], n }));
            try t.expect(r.x0 >= half.x0 and r.x1 <= half.x1);
        }
    }
    w.size = .{ 1280, 800 };
    try w.play("");
    const again = try w.at("switch.schematic");
    try t.expectEqual(wide.x1 - wide.x0, again.x1 - again.x0);
}

test "the strip stands at the same place in every view, whole and in halves" {
    var w: Window = undefined;
    try w.init();
    defer w.deinit();
    const home = try w.at("view.switch");
    const names = [_][]const u8{ "symbol", "layout", "docs", "cell", "schematic" };
    var id: [32]u8 = undefined;
    for (names) |n| {
        const button = try std.fmt.bufPrint(&id, "switch.{s}", .{n});
        const before = try w.at(button);
        try w.press(button, "left");
        try t.expectEqual(home.y0, (try w.at("view.switch")).y0);
        try t.expectApproxEqAbs(before.x0, (try w.at(button)).x0, 1); // still under the pointer
        try t.expectEqual(before.y0, (try w.at(button)).y0);
    }
    for ([_][]const u8{ "layout", "docs", "cell" }) |n| {
        const button = try std.fmt.bufPrint(&id, "switch.{s}", .{n});
        try w.choose(button, "Open to the right");
        try t.expectEqual(home.y0, (try w.at("view.switch")).y0);
        try t.expectEqual(home.y0, (try w.at("view.switch.2")).y0);
        try w.press("switch.2.close", "left");
    }
}
