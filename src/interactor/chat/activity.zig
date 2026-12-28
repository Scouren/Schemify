//! State of the drawer of background tasks.
const std = @import("std");
const presenter = @import("../../presenter/chat/chat.zig");
const Chat = @import("chat.zig").Chat;
const num = @import("chat.zig").num;
const Editor = @import("../commands/editor.zig").Editor;
const Tasks = @import("../harness/harness.zig").tasks.Tasks;

/// User input local to an open drawer.
pub const Drawer = struct {
    query: std.ArrayList(u8) = .empty,
    task: ?u32 = null,
    /// Every settled task is listed, not only the newest.
    all: bool = false,
};

/// Interpret an activity action, returning whether it handled the command.
pub fn click(c: *Chat, e: *Editor, arg: []const u8) !bool {
    std.debug.assert(arg.len < 1 << 24);
    if (std.mem.eql(u8, arg, "activity")) {
        if (e.dialogs.modal()) return true;
        c.activity.query.clearRetainingCapacity();
        c.activity.task = null;
        c.activity.all = false;
        c.picker.open_drawer = true;
        e.showDialog(.chat_activity, "dialog.chat_activity");
        e.dialogs.focus_next = "dialog.chat_activity.search";
        return true;
    }
    if (e.dialogs.open != .chat_activity) return false;
    if (std.mem.eql(u8, arg, "all")) {
        c.activity.all = true;
        return true;
    }
    if (std.mem.startsWith(u8, arg, "work?")) {
        const q = arg["work?".len..];
        var n = @min(256, q.len);
        while (n < q.len and n > 0 and q[n] & 0xc0 == 0x80) n -= 1;
        c.activity.query.clearRetainingCapacity();
        try c.activity.query.appendSlice(c.gpa, q[0..n]);
        c.activity.task = null;
        return true;
    }
    if (std.mem.startsWith(u8, arg, "task")) {
        const id = num(arg["task".len..]) orelse return true;
        c.activity.task = if (c.activity.task == id) null else id;
        return true;
    }
    return false;
}

/// What the drawer shows; null while it is shut.
pub fn shown(c: *const Chat, e: *const Editor) ?presenter.activity.State {
    const a = &c.activity;
    if (e.dialogs.open != .chat_activity) return null;
    return .{ .query = a.query.items, .task = a.task, .all = a.all };
}

/// Enter opens the first matching task.
pub fn first(c: *Chat, e: *Editor) !void {
    if (e.dialogs.open != .chat_activity) return;
    c.activity.task = presenter.activity.first(&c.h.tasks, c.activity.query.items) orelse return;
    c.key +%= 1;
}

/// Refreshes the drawer when a background job changes between turns, including after completion.
pub fn taskKey(tasks: *const Tasks, seed: u64) u64 {
    var hash = std.hash.Wyhash.init(seed);
    for (tasks.rows.items) |task| {
        std.hash.autoHash(&hash, task.id);
        std.hash.autoHash(&hash, task.state);
        hash.update(task.progress());
    }
    return hash.final();
}
