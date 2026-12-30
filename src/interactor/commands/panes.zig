//! The Explorer's toggle, the dock commands and the Explorer's marks.
//!
//! The docks are `entity/panes` tables over the declared panes (`Editor.panes`); a refused
//! dock write says `<cmd>: <why>`. Named layouts and the layout file's I/O are the config
//! and files specs' (stubs). Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const panes_mod = @import("../../entity/panes/panes.zig");
const text = @import("../../entity/text/text.zig");
const abi = @import("../../abi/abi.zig");
const ed = @import("editor.zig");
const layout_cmd = @import("layout_cmd.zig");
const work_cmd = @import("work_cmd.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;
const Docks = panes_mod.docks.Docks;
const Dock = panes_mod.docks.Dock;
const DebugStr = text.unicode.DebugStr;

/// `explorer.toggle.<g>`: expands or collapses group `arg`.
pub fn explorerToggle(e: *Editor, arg: []const u8) Allocator.Error!bool {
    assert(arg.len < 1 << 16);
    if (!e.explorer.toggle(arg)) {
        try e.sayf("explorer.toggle: no group {f}", .{DebugStr{ .s = arg }});
    }
    e.flags.ui_stale = true;
    return true;
}

/// Runs dock command `cmd` on pane `arg` (the `<id>` suffix, or a script's argument).
pub fn runLayout(e: *Editor, cmd: Cmd, arg: []const u8) Allocator.Error!bool {
    assert(arg.len < 1 << 16);
    switch (cmd) {
        .layout => return layout_cmd.apply(e, arg),
        .layout_delete => return layout_cmd.delete(e, arg),
        .zen => return toggleZen(e),
        .layout_save => {
            e.openText(.layout_name, "Name this layout: the panes that are open and their sizes");
            return true;
        },
        else => dropZen(e),
    }
    const pane: []const u8 = switch (cmd) {
        .checks_toggle, .erc_window => "checks",
        .results_toggle => "results",
        .dock_right => AGENT,
        else => std.mem.trim(u8, arg, " \t\r\n"),
    };
    if (work_cmd.isOld(pane)) return work_cmd.oldPane(e, cmd);
    e.flags.tree_stale = true; // opening a pane may show the Explorer: list again
    const menu = cmd == .pane_menu and pane.len > 0 and e.docks.dockOf(e.panes, pane) != null;
    const had = e.docks.isOpen(AGENT);
    const done = write(e, cmd, pane, menu);
    // Asked for or moved, the agent is there to be written to.
    const asked = cmd != .pane_menu and std.mem.eql(u8, pane, AGENT);
    if (e.docks.isOpen(AGENT) and (asked or !had)) e.chat.opened = true;
    if (menu) {
        const id = try e.dialogs.strings().dupe(u8, pane);
        e.dialogs.showAt(.{ .pane_menu = id }, "dialog.ctx", e.window_at);
    }
    done catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownPane => try e.sayf("{s}: no pane named {f}", .{
            cmd.name(),
            DebugStr{ .s = pane },
        }),
        error.EmptyDock => try e.sayf("{s}: no pane docks {s}", .{
            cmd.name(),
            @tagName(dockOf(cmd)),
        }),
    };
    if (cmd == .pane_toggle and std.mem.eql(u8, pane, "search") and e.docks.isOpen(pane)) {
        e.dialogs.focus_next = SEARCH; // one opens it to type
    }
    e.flags.ui_stale = true;
    return true;
}

/// The agent chat's pane, which `view.toggle_right` shows wherever it is docked.
const AGENT = "agent";

/// The field of the Search pane.
pub const SEARCH = "search.query";

/// The Explorer's marks from the composed `annotations` records of scope `explorer`, in composition
/// order; a malformed one is skipped. `records` are `(scope, text)`.
pub fn setBadges(e: *Editor, records: []const [2][]const u8) Allocator.Error!void {
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var rows: std.ArrayList([2][]const u8) = .empty;
    for (records) |r| {
        if (!std.mem.eql(u8, r[0], panes_mod.explorer.SCOPE)) continue;
        if (try markOf(a, r[1])) |row| try rows.append(a, row);
    }
    try e.explorer.badges.set(e.gpa, rows.items, panes_mod.explorer.BADGE_CHARS_MAX);
    assert(e.explorer.badges.paths.items.len <= rows.items.len);
}

fn markOf(a: Allocator, record: []const u8) Allocator.Error!?[2][]const u8 {
    const head = record[0 .. std.mem.indexOfScalar(u8, record, '\n') orelse record.len];
    assert(head.len <= record.len);
    if (!std.mem.startsWith(u8, head, "mark ")) return null;
    var it = abi.text.values(head["mark ".len..]);
    const path = (it.next(a) catch |err| return orNull(err)) orelse return null;
    _ = (it.next(a) catch |err| return orNull(err)) orelse return null;
    const mark = (it.next(a) catch |err| return orNull(err)) orelse return null;
    return .{ path.bytes, mark.bytes };
}

fn orNull(err: error{ Parse, OutOfMemory }) Allocator.Error!?[2][]const u8 {
    return if (err == error.OutOfMemory) error.OutOfMemory else null;
}

fn write(e: *Editor, cmd: Cmd, pane: []const u8, menu: bool) panes_mod.docks.Error!void {
    const gpa = e.gpa;
    assert(!menu or cmd == .pane_menu);
    assert(e.panes.len <= panes_mod.docks.MOVED_MAX);
    switch (cmd) {
        .dock_left, .dock_bottom => try e.docks.toggleDock(gpa, e.panes, dockOf(cmd)),
        // Only from its own box does it go: from anywhere else the caret goes there.
        .dock_right => {
            const here = e.chat.typing == 1 or !e.chat.hasBox();
            if (here or !e.docks.isOpen(AGENT)) _ = try e.docks.toggle(gpa, e.panes, AGENT);
        },
        .pane_to_left, .pane_to_right, .pane_to_bottom => {
            if (pane.len == 0) return error.UnknownPane;
            try e.docks.moveTo(gpa, e.panes, pane, dockOf(cmd));
        },
        .pane_menu => if (!menu) return error.UnknownPane,
        else => {
            if (pane.len == 0) return error.UnknownPane;
            _ = try e.docks.toggle(gpa, e.panes, pane);
        },
    }
}

fn dockOf(cmd: Cmd) Dock {
    return switch (cmd) {
        .pane_to_right => .right,
        .dock_bottom, .pane_to_bottom => .bottom,
        else => .left,
    };
}

/// `view.zen`: hides every dock, remembering them; again (before any other dock command),
/// brings them back.
fn toggleZen(e: *Editor) Allocator.Error!bool {
    e.flags.ui_stale = true;
    if (e.zen) |before| {
        e.docks.deinit(e.gpa);
        e.docks = before;
        e.zen = null;
        return true;
    }
    e.zen = try clone(e.gpa, &e.docks);
    e.docks.is_shown = @splat(false);
    for (std.enums.values(Dock)) |d| assert(e.docks.shown(d) == null);
    return true;
}

/// Leaves Zen mode: frees its saved layout.
pub fn dropZen(e: *Editor) void {
    if (e.zen) |*z| z.deinit(e.gpa);
    e.zen = null;
    assert(e.zen == null);
}

fn clone(gpa: Allocator, d: *const Docks) Allocator.Error!Docks {
    var out: Docks = .{ .is_shown = d.is_shown };
    errdefer out.deinit(gpa);
    for (d.pane, &out.pane) |p, *o| if (p) |x| {
        o.* = try gpa.dupe(u8, x);
    };
    try out.moved.ensureTotalCapacity(gpa, d.moved.items.len);
    for (d.moved.items) |m| {
        out.moved.appendAssumeCapacity(.{ .id = try gpa.dupe(u8, m.id), .dock = m.dock });
    }
    assert(out.moved.items.len == d.moved.items.len);
    return out;
}
