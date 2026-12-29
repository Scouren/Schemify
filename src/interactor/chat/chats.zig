//! What the person does with a chat besides talking in it: its name, deleting it, and the words
//! they wrote in it and did not send, which it keeps, over a restart too. A chat's own are in its
//! file (`history.zig`, `picks.zig`), the new chat's in `DRAFT` beside them; a private project
//! keeps neither on the disk. Allocation failure is the only error; the rest is said in the pane.

const std = @import("std");
const assert = std.debug.assert;
const asks = @import("../commands/asks.zig");
const editor = @import("../commands/editor.zig");
const harness = @import("../harness/harness.zig");
const platform = @import("../platform/platform.zig");
const answers = @import("answers.zig");
const history = @import("history.zig");
const picker = @import("picker.zig");
const picks = @import("picks.zig");
const Chat = @import("chat.zig").Chat;
const Editor = editor.Editor;

/// The new chat's words, beside the chats.
const DRAFT = "draft.json";
/// Bytes of a name a person gives.
const NAME_MAX = 80;
const FILE_MAX: std.Io.Limit = .limited(history.FILE_MAX);

/// `agent.history.<arg>` of a chat's name and its end: `name<ms>` opens the drawer with the field
/// of its name, `named <text>` is Enter in it, `drop<ms>` asks before it is deleted and `gone<ms>`
/// is the yes. Without a number it is the shown one. False: none of them.
pub fn click(c: *Chat, e: *Editor, arg: []const u8) !bool {
    if (std.mem.cutPrefix(u8, arg, "named ")) |text| {
        try named(c, e, text);
    } else if (std.mem.cutPrefix(u8, arg, "name")) |ms| {
        if (e.dialogs.open != .chats) try picker.open(c, e, false);
        c.picker.naming = of(c, ms) orelse return true;
        e.dialogs.focus_next = "dialog.chats.name";
    } else if (std.mem.cutPrefix(u8, arg, "drop")) |ms| {
        const i = of(c, ms) orelse return true;
        if (c.past[i].ms == c.file_ms and c.conv.busy) {
            if (e.dialogs.open == .chats) e.closeDialog();
            try e.say("The agent is still working in this chat. Stop it first, then delete it.");
            return true;
        }
        try asks.beforeChat(e, c.past[i].title, c.past[i].ms);
    } else if (std.mem.cutPrefix(u8, arg, "gone")) |ms| {
        try drop(c, e, of(c, ms) orelse return true);
        try picker.open(c, e, false);
    } else return false;
    return true;
}

/// The listed chat `ms` names, by its file.
fn of(c: *const Chat, text: []const u8) ?u32 {
    const ms = if (text.len == 0) c.file_ms else std.fmt.parseInt(u64, text, 10) catch return null;
    for (c.past, 0..) |p, i| if (p.ms == ms) return @intCast(i);
    return null;
}

/// Gives the chat whose field is open the name `text`; an empty one leaves the name it has.
fn named(c: *Chat, e: *Editor, text: []const u8) !void {
    const i = c.picker.naming orelse return;
    c.picker.naming = null;
    if (i >= c.past.len) return;
    const ms = c.past[i].ms;
    const line = std.mem.trim(u8, std.mem.sliceTo(text, '\n'), " \t");
    const name = harness.skills.clip(line, NAME_MAX);
    if (name.len == 0) return;
    if (ms == c.file_ms) {
        c.name.clearRetainingCapacity();
        try c.name.appendSlice(c.gpa, name);
        c.saved = c.conv.rows.epoch -% 1;
        if (try c.keep()) |why| try e.sayf("The chat could not be saved: {s}", .{why});
    } else {
        const a = e.frame.allocator();
        try c.flush();
        const path = try history.pathOf(a, c.setup.root, ms);
        const bytes = std.Io.Dir.cwd().readFileAlloc(c.ctx.io, path, a, FILE_MAX) catch return;
        const new = try history.renamed(a, bytes, name) orelse return;
        if (try platform.fs.writeAtomic(c.ctx.io, a, path, new)) |why| {
            try e.sayf("The name could not be saved: {s}", .{why});
        }
    }
    try c.listPast();
}

/// Deletes listed chat `i`, which the person said yes to. The shown one is left for a new chat.
fn drop(c: *Chat, e: *Editor, i: u32) !void {
    const ms = c.past[i].ms;
    if (ms == c.file_ms) {
        if (!try c.leave(e)) return;
    }
    try c.flush(); // a save that waits would write it again
    const path = try history.pathOf(e.frame.allocator(), c.setup.root, ms);
    std.Io.Dir.cwd().deleteFile(c.ctx.io, path) catch |err| {
        if (err != error.FileNotFound) try e.sayf("The chat could not be deleted: {t}", .{err});
    };
    try c.listPast();
}

/// Before the shown chat goes: its file has the words in the box, those of a new chat `DRAFT`.
pub fn putDown(c: *Chat) !void {
    const text = c.pane.draft.items;
    if (c.file_ms > 0) {
        if (std.hash.Wyhash.hash(0, text) != c.draft_key) c.saved = c.conv.rows.epoch -% 1;
        return;
    }
    if (std.hash.Wyhash.hash(0, text) == c.draft_key) return;
    c.fresh.clearRetainingCapacity();
    try c.fresh.appendSlice(c.gpa, text);
    try write(c, text);
}

/// The new chat is shown: the words that wait for it are in the box.
pub fn takeUp(c: *Chat) !void {
    assert(c.file_ms == 0);
    try c.pane.setDraft(c.gpa, c.fresh.items);
    c.draft_key = std.hash.Wyhash.hash(0, c.fresh.items);
}

/// The new chat's words were sent: it is a chat of its own now.
pub fn sent(c: *Chat) !void {
    if (c.fresh.items.len > 0) try write(c, "");
    c.fresh.clearRetainingCapacity();
}

/// At the start: what `DRAFT` holds.
pub fn load(c: *Chat) !void {
    var arena: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ c.setup.root, history.DIR, DRAFT });
    const bytes = std.Io.Dir.cwd().readFileAlloc(c.ctx.io, path, a, FILE_MAX) catch return;
    try c.fresh.appendSlice(c.gpa, (try picks.of(a, bytes)).draft);
    try takeUp(c);
}

fn write(c: *Chat, text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ c.setup.root, history.DIR, DRAFT });
    if (text.len == 0 or try harness.design.privacy(&c.h, a) == .private) {
        // tidy: allow(swallowed-error) it may never have been there
        std.Io.Dir.cwd().deleteFile(c.ctx.io, path) catch {};
        return;
    }
    const bytes = try picks.write(a, .{ .draft = text }, "");
    if (try platform.fs.writeAtomic(c.ctx.io, a, path, bytes)) |why| {
        std.log.warn("{s}: {s}", .{ path, why });
    }
}

/// The window closes: the turn that runs is a stopped one, and what waited in its queue is with the
/// words in the box.
pub fn quit(c: *Chat) !void {
    const v = &c.conv;
    if (v.busy) {
        v.stopped_ms = @intCast(c.wallMs());
        v.returned = try v.queue.all(c.gpa, v.returned);
        try v.ended(.stopped, "");
        try answers.stamp(v, c.wallMs(), true, c.pane.past);
    }
    if (v.takeReturned()) |words| {
        defer c.gpa.free(words);
        const gap = if (c.pane.draft.items.len > 0) "\n" else "";
        const text = try std.mem.concat(c.gpa, u8, &.{ words, gap, c.pane.draft.items });
        defer c.gpa.free(text);
        try c.pane.setDraft(c.gpa, text);
    }
    try putDown(c);
    _ = try c.keep();
}
