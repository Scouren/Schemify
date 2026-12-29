//! The views of a tab's main area as commands: which views a cell has, which the strip's right
//! click offers and why not, `view.open`, `view.open_menu` and `view.split`, what of the halves has
//! room, and the keys that go to neither. The rules of the halves are `session.work`'s; here they
//! meet the cell's kind, the window and the status line.
//!
//! A command acts on the half with the keyboard: a press on a strip gives its half the keyboard
//! first (`press`, from the app). Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const Dock = @import("../../entity/panes/panes.zig").docks.Dock;
const session = @import("../../entity/session/session.zig");
const ed = @import("editor.zig");
const family_mod = @import("family.zig");
const view = @import("view.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;
const Pane = session.work.Pane;
const Side = session.work.Side;
const Work = session.work.Work;

/// The views of a cell by the names its strip has, in the strip's order.
pub const Name = enum(u8) {
    schematic,
    symbol,
    layout,
    docs,
    settings,

    /// The pane it is shown in.
    pub fn pane(n: Name) Pane {
        return switch (n) {
            .schematic, .symbol => .canvas,
            .layout => .layout,
            .docs => .docs,
            .settings => .settings,
        };
    }
};

/// The names, for who asks for another one.
const NAMES = names: {
    var all: []const u8 = "";
    for (std.enums.values(Name)) |n| all = all ++ " " ++ @tagName(n);
    break :names all;
};

/// Px a half needs: below, only the half with the keyboard is shown.
const HALF_MIN = [2]f64{ 320, 200 };

/// Why the open cell has no view `n`; null when it has one.
pub fn missing(e: *const Editor, n: Name) ?[]const u8 {
    if (e.session.tabs.area() == null) return "open a cell";
    const kind = e.activeKind() orelse return "open a cell";
    return switch (n) {
        .schematic => if (kind == .shprim) "a primitive has no schematic" else null,
        .symbol => if (kind == .shbench) "a testbench has no symbol" else null,
        .layout => switch (kind) {
            .shbench => "a testbench has no layout",
            .shprim => "a primitive has no layout",
            else => null,
        },
        .docs, .settings => null,
    };
}

/// Whether view `n` is on screen, and in which half.
pub fn shows(e: *const Editor, n: Name) ?u1 {
    const w = e.session.tabs.area() orelse return null;
    assert(!w.two or w.panes[0] != w.panes[1]);
    const h = w.half(n.pane()) orelse return null;
    if (n.pane() != .canvas) return h;
    const a = e.active() orelse return null;
    return if ((a[1] == .symbol) == (n == .symbol)) h else null;
}

/// Why view `n` cannot open beside what the half with the keyboard shows; null when it can.
pub fn alone(e: *const Editor, n: Name) ?[]const u8 {
    const w = e.session.tabs.area() orelse return "open a cell";
    if (missing(e, n)) |why| return why;
    // ponytail: one canvas, so schematic and symbol take turns in it (step 10 of the plan).
    if (n.pane() == .canvas and w.front() == .canvas and shows(e, n) == null) {
        return "schematic and symbol share a half: a click shows the other one";
    }
    const whole = !w.two and shows(e, n) != null;
    return if (whole) "it has the whole area: nothing is beside it" else null;
}

/// The panes on screen, by place: both halves, or the one with the keyboard where the window has
/// no room for two. Null without a cell.
pub fn seen(e: *const Editor) ?[]const Pane {
    const w = e.session.tabs.area() orelse return null;
    if (!w.two or hasRoom(e, w.stacked)) return w.shown();
    return w.panes[w.keys..][0..1];
}

/// Whether pane `p` is on screen.
pub fn onScreen(e: *const Editor, p: Pane) bool {
    const panes = seen(e) orelse return false;
    assert(panes.len == 1 or panes.len == 2);
    return std.mem.indexOfScalar(Pane, panes, p) != null;
}

/// Whether the main area has room for two halves. One that no frame laid out yet has.
pub fn hasRoom(e: *const Editor, stacked: bool) bool {
    const i: usize = @intFromBool(stacked);
    const size = if (stacked) e.area.height() else e.area.width();
    assert(size >= 0);
    return size == 0 or size >= 2 * HALF_MIN[i];
}

/// Gives the keyboard to the half that shows `p` (the person pressed in it).
pub fn press(e: *Editor, p: Pane) void {
    const tab = e.session.tabs.activeTab() orelse return;
    const h = tab.work.half(p) orelse return;
    if (tab.work.keys == h) return;
    tab.work.keys = h;
    e.flags.ui_stale = true;
    assert(tab.work.front() == p);
}

/// `view.schematic` and `view.symbol`: that side of the cell on the canvas, in the half it has.
pub fn onCanvas(e: *Editor, n: Name) Allocator.Error!void {
    assert(n.pane() == .canvas);
    if (missing(e, n)) |why| return e.say(why);
    press(e, .canvas);
    open(e, &e.session.tabs.activeTab().?.work, n);
    assert(e.session.tabs.area().?.front() == .canvas);
}

/// Runs `view.open`, `view.open_menu` or `view.split` with its word. Returns whether anything
/// visible changed.
pub fn run(e: *Editor, cmd: Cmd, arg: []const u8) Allocator.Error!bool {
    const tab = e.session.tabs.activeTab().?;
    assert(tab.text == null); // `dispatch.run` refused it
    const word = std.mem.trim(u8, arg, " \t\r\n");
    if (cmd == .view_split) {
        if (std.mem.eql(u8, word, "close")) {
            tab.work.close();
        } else if (std.mem.eql(u8, word, "swap")) {
            tab.work.swap();
        } else try e.sayf("{s}: close or swap", .{cmd.name()});
        return true;
    }
    const cut = std.mem.findScalar(u8, word, '_') orelse word.len;
    const n = std.meta.stringToEnum(Name, word[0..cut]) orelse {
        try e.sayf("{s}: one of{s}", .{ cmd.name(), NAMES });
        return true;
    };
    if (cmd == .view_open_menu) {
        if (missing(e, n) == null) {
            e.dialogs.showAt(.{ .view_menu = @backingInt(n) }, "dialog.ctx", e.window_at);
        }
        return true;
    }
    assert(cmd == .view_open);
    if (cut == word.len) {
        if (missing(e, n)) |why| try e.say(why) else open(e, &tab.work, n);
        return true;
    }
    const side = std.meta.stringToEnum(Side, word[cut + 1 ..]) orelse {
        try e.sayf("{s}.{t}: _right, _left, _top or _bottom", .{ cmd.name(), n });
        return true;
    };
    if (alone(e, n)) |why| try e.say(why) else try beside(e, &tab.work, n, side);
    return true;
}

/// Shows view `n` in the half with the keyboard.
fn open(e: *Editor, w: *Work, n: Name) void {
    w.open(n.pane());
    if (n.pane() == .canvas) view.switchTo(e, if (n == .symbol) .symbol else .schematic);
    assert(w.front() == n.pane());
}

/// Shows view `n` at `side` of the half with the keyboard. Where there is room for one only, that
/// one is the new view.
fn beside(e: *Editor, w: *Work, n: Name, side: Side) Allocator.Error!void {
    assert(missing(e, n) == null);
    if (!w.beside(n.pane(), side)) return;
    assert(w.two);
    if (n.pane() == .canvas) view.switchTo(e, if (n == .symbol) .symbol else .schematic);
    if (hasRoom(e, w.stacked)) return;
    w.keys = w.half(n.pane()).?;
    try e.say("the window has no room for two views: this one is shown, the other comes back " ++
        "when it is larger");
}

/// `view.docs` and `view.cell`: the pane at the right of the canvas, or away.
pub fn toggle(e: *Editor, p: Pane) void {
    assert(p != .canvas);
    const tab = e.session.tabs.activeTab() orelse return;
    tab.work.toggle(p);
    assert(tab.work.shown().len >= 1);
    e.flags.ui_stale = true;
}

/// Shows pane `p` beside the canvas unless it is on screen already.
pub fn show(e: *Editor, p: Pane) void {
    const w = e.session.tabs.area() orelse return;
    if (w.half(p) == null) toggle(e, p);
    assert(e.session.tabs.area().?.half(p) != null);
}

/// Whether pane `id` was one of the two the Layout view had before it was a view of the cell.
pub fn isOld(id: []const u8) bool {
    return std.mem.eql(u8, id, "layout") or std.mem.eql(u8, id, "klayout");
}

/// What a dock command did to those panes, on the Layout view: `view.pane.layout` at the right of
/// the canvas or away, `view.pane_left.layout` and its like at that side, its menu.
pub fn oldPane(e: *Editor, cmd: Cmd) Allocator.Error!bool {
    e.flags.ui_stale = true;
    const why = missing(e, .layout);
    switch (cmd) {
        .pane_to_left => try oldDock(e, .left),
        .pane_to_right => try oldDock(e, .right),
        .pane_to_bottom => try oldDock(e, .bottom),
        .pane_menu => if (why == null) {
            _ = try run(e, .view_open_menu, "layout");
        },
        else => if (why) |text| try e.say(text) else toggle(e, .layout),
    }
    return true;
}

/// Shows the Layout view at the side of the main area where `dock` is.
pub fn oldDock(e: *Editor, dock: Dock) Allocator.Error!void {
    if (missing(e, .layout)) |why| return e.say(why);
    const at: Side = switch (dock) {
        .left => .left,
        .right => .right,
        .bottom => .bottom,
    };
    try beside(e, &e.session.tabs.activeTab().?.work, .layout, at);
    e.flags.ui_stale = true;
}

/// Whether the key of command `name` must not run: it edits objects of the canvas, and the half
/// with the keyboard shows something else. Says so.
pub fn refusesKey(e: *Editor, name: []const u8) Allocator.Error!bool {
    assert(name.len > 0);
    const w = e.session.tabs.area() orelse return false;
    if (w.front() == .canvas) return false;
    const target, _ = e.commands.resolveArg(name);
    const cmd = switch (target) {
        .core => |c| c,
        else => return false,
    };
    if (family_mod.family(cmd) != .edit) return false;
    switch (cmd) {
        .undo, .redo, .search => return false, // of the cell, not of what is under the pointer
        else => {},
    }
    try e.refuse("click the schematic to edit it");
    return true;
}

const t = std.testing;

/// Runs `cmd` with `word` and checks what is on screen after it.
fn expectOpen(e: *Editor, cmd: Cmd, word: []const u8, want: []const Pane) !void {
    _ = try run(e, cmd, word);
    try t.expectEqualSlices(Pane, want, seen(e).?);
}

fn testEditor(file: []const u8) !Editor {
    const dispatch_test = @import("test/dispatch_test.zig");
    const text = try dispatch_test.fixture(file);
    defer t.allocator.free(text);
    return dispatch_test.open(text, file);
}

test "the strip's clicks and its menu on a cell" {
    var e = try testEditor("ota5t.shcomp");
    defer e.deinit();
    try expectOpen(&e, .view_open, "layout_right", &.{ .canvas, .layout });
    try expectOpen(&e, .view_open, "symbol", &.{ .canvas, .layout });
    try t.expect(shows(&e, .symbol) == 0 and shows(&e, .schematic) == null);
    try expectOpen(&e, .view_open, "schematic_left", &.{ .canvas, .layout }); // shares the half
    try t.expect(shows(&e, .symbol) == 0);
    press(&e, .layout);
    try expectOpen(&e, .view_open, "docs_bottom", &.{ .layout, .docs });
    try expectOpen(&e, .view_split, "swap", &.{ .docs, .layout });
    try expectOpen(&e, .view_split, "close", &.{.docs});
    try expectOpen(&e, .view_open, "schematic", &.{.canvas});
    try t.expect(shows(&e, .schematic) == 0);
    try expectOpen(&e, .view_open, "nothing", &.{.canvas});
    try expectOpen(&e, .view_open, "docs_under", &.{.canvas});
    try expectOpen(&e, .view_open, "schematic_top", &.{.canvas});
    try expectOpen(&e, .view_open_menu, "layout", &.{.canvas});
    try t.expect(e.dialogs.open == .view_menu);
}

test "a view the cell does not have is refused with the reason" {
    var bench = try testEditor("ota_ac.shbench");
    defer bench.deinit();
    try expectOpen(&bench, .view_open, "layout", &.{.canvas});
    try t.expectEqualStrings("a testbench has no layout", bench.status());
    try expectOpen(&bench, .view_open, "symbol_right", &.{.canvas});
    try t.expectEqualStrings("a testbench has no symbol", bench.status());
    _ = try run(&bench, .view_open_menu, "layout");
    try t.expect(bench.dialogs.open == .none);
    var prim = try testEditor("nfet_01v8.shprim");
    defer prim.deinit();
    try expectOpen(&prim, .view_open, "schematic", &.{.canvas});
    try t.expectEqualStrings("a primitive has no schematic", prim.status());
}

test "without room for two halves the one with the keyboard is shown" {
    var e = try testEditor("ota5t.shcomp");
    defer e.deinit();
    e.area = .{ .x0 = 0, .y0 = 0, .x1 = 500, .y1 = 420 };
    try expectOpen(&e, .view_open, "docs_right", &.{.docs}); // the one just asked for
    try expectOpen(&e, .view_open, "docs_bottom", &.{ .canvas, .docs }); // there is the height
    e.area.y1 = 300;
    try t.expectEqualSlices(Pane, &.{.docs}, seen(&e).?);
    e.area.x1 = 1000;
    e.area.y1 = 700;
    try t.expectEqualSlices(Pane, &.{ .canvas, .docs }, seen(&e).?);
}

test "an editing key does nothing while another view has the keyboard" {
    var e = try testEditor("ota5t.shcomp");
    defer e.deinit();
    try t.expect(!try refusesKey(&e, "edit.delete"));
    _ = try run(&e, .view_open, "docs_right");
    try t.expect(!try refusesKey(&e, "edit.delete")); // the canvas kept the keyboard
    press(&e, .docs);
    try t.expect(try refusesKey(&e, "edit.delete"));
    try t.expectEqualStrings("click the schematic to edit it", e.status());
    for ([_][]const u8{ "edit.undo", "file.save", "view.zoom_in", "no.such" }) |name| {
        try t.expect(!try refusesKey(&e, name));
    }
}
