//! Plan mode in the chat: the pane's third mode is the door's, and the
//! plan the agent staged is a card the person edits in place (`agent.prompt`), builds
//! (`core.agent.approve.p<id>`), builds in a new chat (`q<id>`), or keeps talking about. Building
//! writes the plan's file as the person sees it, through the door every staged file is written
//! by, and only a click on the chat's own button does. It never turns Dangerously Allow on: that
//! went off when Plan was picked.
//!
//! Contents: frame, mode, shown, edit, settle, build. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const editor = @import("../commands/editor.zig");
const harness = @import("../harness/harness.zig");
const chat = @import("../../entity/chat/port.zig");
const Chat = @import("chat.zig").Chat;
const Editor = editor.Editor;
const door = harness.plan;

/// The mode word `arg` of `agent.mode.<arg>`; another word is Agent.
pub fn mode(arg: []const u8) chat.pane.Mode {
    if (std.mem.eql(u8, arg, "ask")) return .ask;
    return if (std.mem.eql(u8, arg, "plan")) .plan else .agent;
}

/// One frame: the door plans while the pane says Plan, and the card follows the newest plan.
pub fn frame(c: *Chat) !void {
    c.h.plan.on = c.pane.mode == .plan;
    if (try door.follow(&c.h, c.h.gpa)) c.key +%= 1;
    assert(!c.h.plan.on or c.pane.mode == .plan);
}

/// The plan the pane shows as a card; null when none is staged.
pub fn shown(c: *const Chat) ?chat.pane.Plan {
    const p = &c.h.plan;
    const f = c.h.fileOf(p.id) orelse return null;
    return .{ .id = p.id, .path = f.rel, .text = p.text.items };
}

/// The plan's text as the person types it (nothing is presented: the field draws its own).
pub fn edit(c: *Chat, text: []const u8) !void {
    try door.edit(&c.h, c.h.gpa, text);
}

/// Before another answer to a card: an edit becomes what is staged, so a card that shows the
/// text before it no longer tells the truth, and is made again.
pub fn settle(c: *Chat, e: *Editor) !void {
    try door.settle(&c.h, e.frame.allocator());
    assert(!c.h.plan.dirty);
}

/// Build and Build in a new chat; whether `arg` is one of them. The caller checked the node.
pub fn build(c: *Chat, e: *Editor, arg: []const u8) !bool {
    if (arg.len < 2 or (arg[0] != 'p' and arg[0] != 'q')) return false;
    const id = std.fmt.parseInt(u32, arg[1..], 10) catch return false;
    const v = &c.conv;
    const p = &c.h.plan;
    if (id == 0 or id != p.id or c.h.fileOf(id) == null) {
        try e.say("The plan changed: look at it again.");
        return true;
    }
    if (v.busy) {
        try e.say("The agent is still planning: Stop it, or wait.");
        return true;
    }
    const edited = p.edited;
    const a = e.frame.allocator();
    // The card says what the file held when the plan was shown; an edit changes what is written.
    const card = c.pane.fileCard(id) orelse {
        try e.say("The plan has no card: reject what waits, then look at it again.");
        return true;
    };
    try door.settle(&c.h, a);
    const f = c.h.fileOf(p.id).?;
    const rel = try a.dupe(u8, f.rel);
    const now: harness.tools.Shown = .{ .id = f.id, .hash = f.hash, .base = card.file.?.base };
    var said: std.ArrayList(u8) = .empty;
    const got = try c.h.acceptFile(c.ctx.io, a, now, &said);
    if (got != .written) {
        try e.say(if (said.items.len > 0) said.items else "The plan changed: look at it again.");
        return true;
    }
    card.state = .accepted;
    c.pane.mode = .agent;
    c.h.ports.ask_mode = false;
    p.clear();
    try frame(c);
    if (arg[0] == 'q' and !try c.leave(e)) return true;
    const more = if (edited and arg[0] == 'p') " I edited it: read it first." else "";
    try c.send(e, try std.fmt.allocPrint(a, "Build the plan in @{s}.{s}", .{ rel, more }));
    assert(c.pane.allow != .asking);
    return true;
}
