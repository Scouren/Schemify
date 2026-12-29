//! The chat's commands: each becomes one click row the chat drains after the frame.
//!
//! Consent: a `core.` chat command answers only a click on its own node
//! (`caller.ownNode`); clicks past `CLICKS_MAX` are dropped. Allocation failure is the only
//! error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const chat_mod = @import("../../entity/chat/port.zig");
const ed = @import("editor.zig");
const caller = @import("caller.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;

/// The field of the words looked for in the chat, and what an open call's card shows.
const FIND = "agent.find.text";
const SHOW = ".detail.show";
/// The past conversations' search field, and the name of one: what they hold is no argument of its
/// own.
const CHATS_SEARCH = "dialog.chats.search";
const CHATS_NAME = "dialog.chats.name";

/// Runs chat command `cmd` clicked on `node` with `arg`. Returns whether the UI may have
/// changed: every queued click, except the draft (the field shows its own text, and a key
/// that presented the whole UI again made typing lag).
pub fn runAgent(e: *Editor, cmd: Cmd, arg: []const u8, node: []const u8) Allocator.Error!bool {
    assert(chat_mod.isChatCmd(cmd));
    const core = std.mem.startsWith(u8, cmd.name(), caller.CORE_PREFIX);
    if (core and !caller.ownNode(cmd, arg, node)) {
        try e.sayf("{s}: answers only its own button", .{cmd.name()});
        return false;
    }
    if (e.chat.clicks.items.len >= chat_mod.CLICKS_MAX) return false;
    var with_field: ?[]u8 = null;
    defer if (with_field) |w| e.gpa.free(w);
    if (cmd == .agent_send and std.mem.eql(u8, node, chat_mod.NOW_NODE)) {
        with_field = try std.mem.concat(e.gpa, u8, &.{ chat_mod.NOW, arg });
    }
    if (std.mem.eql(u8, node, CHATS_SEARCH)) {
        with_field = switch (cmd) {
            .agent_history => try std.fmt.allocPrint(e.gpa, "?{s}", .{arg}), // typed
            .agent_pick => try e.gpa.dupe(u8, "chat"), // Enter: the first row
            else => null,
        };
    }
    if (std.mem.eql(u8, node, CHATS_NAME)) {
        with_field = try std.fmt.allocPrint(e.gpa, "named {s}", .{arg});
    }
    if (std.mem.eql(u8, node, "dialog.chat_activity.search")) {
        with_field = switch (cmd) {
            .agent_history => try std.fmt.allocPrint(e.gpa, "work?{s}", .{arg}),
            .agent_pick => try e.gpa.dupe(u8, "activity_first"),
            else => null,
        };
    }
    if (std.mem.eql(u8, node, FIND)) {
        with_field = try std.fmt.allocPrint(e.gpa, "find?{s}", .{arg}); // typed
    }
    // A word clicked in what a tool's row shows: the row, then the word.
    if (cmd == .agent_toggle and std.mem.startsWith(u8, node, "agent.r") and
        std.mem.endsWith(u8, node, SHOW))
    {
        const row = node["agent.r".len .. node.len - SHOW.len];
        with_field = try std.fmt.allocPrint(e.gpa, "w{s} {s}", .{ row, arg });
    }
    const queued = try e.chat.pushClick(e.gpa, cmd, with_field orelse arg);
    assert(queued);
    assert(e.chat.clicks.items.len <= chat_mod.CLICKS_MAX);
    return cmd != .agent_draft;
}
