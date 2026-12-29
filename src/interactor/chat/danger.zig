//! Dangerously Allow: while it is on, every ask of the conversation is answered yes, those of the
//! agent program's own tools too, and every card of the chat is accepted, through the doors a click
//! takes (`Thread.answer`, `stage_port.decide`, `Harness.acceptFile`) and into their journal.
//!
//! It is turned on by two clicks of the person, each on a `core.` node the chat itself drew
//! (`Chat.drew`): the choice in the mode picker, then the confirm. No other way leads here: the
//! commands need the person (`Cmd.needsUser`), so the agent, a plugin, Lua and the command
//! stream are refused before this, and a key, a menu or the palette names no such node. It is
//! one field of the pane, in memory, and ends with the conversation.
//!
//! It answers asks; it lifts no denial. A refused call never asks, so it is refused as ever:
//! the organisation's deny, kit text, a private project, `commit` and `consent` effects,
//! `python.run` while `agent_python` is off. An ask the organisation wants a person for, and an
//! init file change that is more than ordinary options, still wait (`consent.automatic`, judged
//! again at the answer), and so does a change of a frozen bench or file (`theirs`): moving the
//! goalposts is what a person must see. The Store's permission dialog is the person's. Allocation
//! failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const editor = @import("../commands/editor.zig");
const harness = @import("../harness/harness.zig");
const presenter = @import("../../presenter/chat/chat.zig");
const staged = @import("staged.zig");
const stacks = @import("stacks.zig");
const Chat = @import("chat.zig").Chat;

const Editor = editor.Editor;
const Card = @import("../../entity/chat/port.zig").pane.Card;
const ON = "**Dangerously Allow is on.** Asks are allowed and changes accepted without you, " ++
    "until you turn it off or leave this chat. Rules of your organisation still hold.";
/// Asks answered in one frame.
const ASKS_MAX = 64;
const OFF = "Dangerously Allow is off: the agent asks again.";

/// The click on one of its two nodes; whether `arg` named one. The caller checked the node.
pub fn click(c: *Chat, arg: []const u8) !bool {
    if (std.mem.eql(u8, arg, suffix(presenter.danger.CHOOSE))) {
        if (c.pane.allow == .off) c.pane.allow = .asking;
        return true;
    }
    if (!std.mem.eql(u8, arg, suffix(presenter.danger.CONFIRM))) return false;
    if (c.pane.allow != .asking) return true;
    c.pane.allow = .on;
    c.pane.mode = .agent;
    c.h.ports.ask_mode = false;
    _ = try c.conv.rows.push(c.gpa, .note, .failed, ON, ""); // in red: nothing asks any more
    return true;
}

/// Turned off: said in the transcript if it was on.
pub fn off(c: *Chat) !void {
    const was = c.pane.allow;
    c.pane.allow = .off;
    if (was != .on) return;
    _ = try c.conv.rows.push(c.gpa, .note, .ok, OFF, "");
    assert(c.pane.allow == .off);
}

/// Answers every ask that waits: of the program's own tools, and of Schemify's that may be.
pub fn asks(c: *Chat) !void {
    const v = &c.conv;
    if (c.pane.allow != .on) return;
    // A conversation emptied behind the chat is another one: the note that it is on is gone.
    if (v.rows.len() == 0) return off(c);
    // Bounded: each pass answers an ask or ends.
    for (0..ASKS_MAX) |_| {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const rows = &v.rows;
        const id, const i = for (rows.rows.items(.kind), rows.rows.items(.ask), 0..) |kind, n, i| {
            if (kind != .ask or rows.rows.items(.state)[i] != .running) continue;
            const own = for (v.asks.items) |q| {
                if (q.n == n) break true;
            } else false;
            if (own or try c.h.mayAnswer(arena.allocator(), n)) break .{ n, i };
        } else return;
        try rows.takenBy(c.gpa, @intCast(i), presenter.AUTO);
        try v.answer(id, .yes);
    }
}

/// Accepts every open card; one that did not land waits for the person.
pub fn cards(c: *Chat, e: *Editor) !void {
    if (c.pane.allow != .on) return;
    var n = c.pane.cards.items.len;
    var tried: u64 = 0;
    // The agent's changes of one document stand on each other: accepted oldest first.
    for (c.pane.cards.items) |*card| {
        if (card.state != .open or card.tried or card.file != null) continue;
        card.tried = true;
        tried += 1;
        if (try theirs(c, e, card)) continue;
        _ = try stacks.take(c, e, card, card.stages.len, true);
        if (try stacks.settle(e, card) and card.state == .accepted) card.state = .auto;
    }
    // Newest first: a card that goes leaves those before it in place.
    while (n > 0) : (n -= 1) {
        const card = &c.pane.cards.items[n - 1];
        if (card.state != .open or card.tried) continue;
        card.tried = true;
        tried += 1;
        if (try theirs(c, e, card)) continue;
        if (try staged.accept(c, e, card)) card.state = .auto;
    }
    c.key +%= tried;
    assert(n == 0);
}

/// Whether open card `card` is the person's alone: it changes a frozen bench (its specs with it)
/// or another frozen file. Read from what would be written and the gate state, never from what
/// the change says of itself; a card whose target is not known is theirs. A stack waits whole.
fn theirs(c: *Chat, e: *Editor, card: *const Card) !bool {
    assert(card.state == .open);
    const a = e.frame.allocator();
    const path: ?[]const u8 = if (card.file) |f|
        if (c.h.fileOf(f.id)) |x| x.abs else null
    else
        e.session.docs.pathOf(.{ .index = card.doc[0], .generation = card.doc[1] });
    const known = path != null and std.fs.path.isAbsolute(path.?);
    if (known and !try harness.gate_state.guarded(&c.h, a, path.?)) return false;
    try e.sayf("{s} is frozen: Dangerously Allow leaves its change to you", .{card.path});
    return true;
}

/// The argument of `core.agent.allow.<arg>`.
fn suffix(comptime id: []const u8) []const u8 {
    comptime assert(std.mem.startsWith(u8, id, "core.agent.allow."));
    return id["core.agent.allow.".len..];
}
