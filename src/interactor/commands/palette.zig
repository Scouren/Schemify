//! The command palette's commands: `view.palette` opens it over every runnable command,
//! `palette.search` reranks for the typed text, `palette.run` closes it and runs the picked row as
//! the user's own input (`.user`, as a menu row), then moves it to the front of the recent list.
//!
//! `palette.run` is a consent command: it runs only for the window's input, so a plugin, a
//! Lua call or the command stream cannot open the palette and pick a consent command
//! through it. The rows themselves are the palette presenter's. Allocation failure is the
//! only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const keymap = @import("../../entity/keymap/keymap.zig");
const ed = @import("editor.zig");
const apply = @import("apply.zig");
const dispatch = @import("dispatch.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;

/// The `(name, title)` rows no menu may name: the config's, then the plugins' commands (a package
/// that waits for its first command has no menu row yet). In `a`.
pub fn extra(e: *const Editor, a: Allocator) Allocator.Error![]const [2][]const u8 {
    const names = &e.commands.plugin;
    var rows: std.ArrayList([2][]const u8) = .empty;
    try rows.ensureTotalCapacity(a, e.palette_extra.len + names.len());
    rows.appendSliceAssumeCapacity(e.palette_extra);
    for (0..names.len()) |i| {
        const name = names.get(i);
        if (std.mem.startsWith(u8, name, keymap.commands.TAB_PREFIX)) continue; // a page's button
        rows.appendAssumeCapacity(.{ name, "" });
    }
    return rows.items;
}

/// One palette command; `arg` is the row (empty: the first), or from the search field `node` its
/// text. Returns whether anything visible changed.
pub fn run(
    e: *Editor,
    reqs: *apply.Reqs,
    cmd: Cmd,
    arg: []const u8,
    node: []const u8,
) Allocator.Error!bool {
    assert(cmd == .palette or cmd == .palette_search or cmd == .palette_run);
    const p = &e.palette;
    switch (cmd) {
        .palette => {
            const s = e.ui_strings orelse return false; // no composed UI: nothing to list
            const t = e.ui_tables orelse return false;
            try p.open(e.gpa, t, s, try extra(e, e.frame.allocator()));
            e.showDialog(.palette, "dialog.palette");
            e.dialogs.focus_next = "dialog.palette.search";
            assert(e.dialogs.open == .palette);
        },
        .palette_search => if (e.dialogs.open == .palette) try p.search(e.gpa, arg),
        else => {
            if (e.dialogs.open != .palette) return false;
            // Enter in the search field takes the first row, whatever number was typed there.
            const typed = std.mem.eql(u8, node, "dialog.palette.search");
            const row = if (typed) 0 else std.fmt.parseInt(usize, arg, 10) catch 0;
            const picked = p.pick(row) orelse return false;
            const name = try e.gpa.dupe(u8, picked); // the next open drops the entries
            defer e.gpa.free(name);
            e.closeDialog();
            try @import("../../entity/panes/panes.zig").palette.remember(e.gpa, &p.recent, name);
            // The user picked it: it runs as their own click on a menu row would.
            _ = try dispatch.dispatch(e, reqs, name, "", "palette", .user);
            assert(e.dialogs.open != .palette);
        },
    }
    e.flags.ui_stale = true;
    return true;
}
