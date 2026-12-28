//! The ask that waits for the person, pinned over the composer while it is open (plan 6.2): the
//! harness's exact question, the tool, every argument it would run with, and the answers, a
//! numbered row each. The oldest one that waits; the rest are counted. Only the shown
//! conversation's: its answer goes to that conversation.
//!
//! Every answer is a `core.` node named by the ask's id (`core.agent.allow.<id>`), so it is
//! answered by a click on it, or by the person's key on it (`view/gui/field.zig`), and nothing
//! else. Always in this chat (`core.agent.allow.<id>a<hash>`) takes a click only, and its hash
//! binds it to the words the card drew. Pure: the pane in, records out.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const rec = @import("../editor/contribution.zig").records;
const view = @import("chat.zig");
const icons = @import("icons.zig");
const rows = @import("rows.zig");

/// What of an ask the pane shows: its id, its question, the call's tool and arguments ("" when
/// the call is not known), and how many asks wait.
pub const Ask = struct {
    id: u32,
    why: []const u8,
    tool: []const u8 = "",
    args: []const u8 = "",
    waiting: u32 = 1,
    /// What Always would grant, and the hash the button carries of it; null: it takes none.
    always: ?struct { words: []const u8, hash: u64 } = null,
};

/// An Always the person gave: its number at the door and its words.
pub const Granted = struct { id: u32, words: []const u8 };

/// Bytes of arguments past which they scroll in a box of a fixed height.
const LONG = 160;
/// The box of the answers: the one place a key looks for one.
const LIST = "core.agent.ask.buttons";

/// The pinned card, while an ask waits.
pub fn pinned(w: *Writer, in: view.Inputs) Writer.Error!void {
    assert(in.gate != .off);
    const a = in.ask orelse return;
    assert(a.id > 0);
    assert(a.waiting > 0);
    const start = w.end;
    const card = "core.agent.ask";
    try view.node(w, card, "panel", "agent.dock", "core.chat-ask");
    const head = "core.agent.ask.head";
    try view.node(w, head, "panel", card, "core.chat-ask-head");
    try view.label(w, "core.agent.ask.title", head, "core.chat-ask-title", "Permission");
    try rec.attr(w, "icon", icons.ICON_SHIELD);
    if (a.tool.len > 0) {
        try view.label(w, "core.agent.ask.tool", head, "core.chat-ask-tool", a.tool);
    }
    var buf: [64]u8 = undefined;
    if (a.waiting > 1) {
        const more = view.print(&buf, "1 of {d}", .{a.waiting});
        try view.label(w, "core.agent.ask.count", head, "core.chat-ask-tool", more);
    }
    try view.node(w, "core.agent.ask.why", "prose", card, "core.chat-ask-why");
    try rec.attr(w, "value", a.why);
    if (a.args.len > 2) { // not `{}`
        // All of it: a cut argument would hide what is allowed, so it scrolls.
        const long = a.args.len > LONG;
        const box: []const u8 = if (long) "scroll" else "panel";
        const style: []const u8 = if (long) "core.chat-ask-long" else "core.chat-ask-args";
        try view.node(w, "core.agent.ask.box", box, card, style);
        const text = "core.agent.ask.args";
        try view.node(w, text, "prose", "core.agent.ask.box", "core.chat-ask-text");
        try w.writeAll("  value \"~~~\\n");
        try rows.laid(w, a.args);
        try w.writeAll("\\n~~~\"\n");
    }
    try answers(w, a);
    assert(w.end > start);
}

/// The answers, one to a row, numbered, all of one look: yes once, Always where the ask takes it,
/// no, and no with the words in the box. None is picked before the person picks it.
fn answers(w: *Writer, a: Ask) Writer.Error!void {
    assert(a.id > 0);
    try view.node(w, LIST, "panel", "core.agent.ask", "core.chat-ask-list");
    var buf: [64]u8 = undefined;
    var k: u32 = 1;
    const allow = view.print(&buf, "core.agent.allow.{d}", .{a.id});
    try answer(w, k, allow, "Yes, allow this time", "Allow this once (Alt+Y in the message box)");
    if (a.always) |o| {
        k += 1;
        try line(w, k);
        try always(w, k, a.id, o.words, o.hash);
    }
    k += 1;
    try line(w, k);
    const deny = view.print(&buf, "core.agent.deny.{d}", .{a.id});
    try answer(w, k, deny, "Deny", "Deny (Alt+N in the message box)");
    k += 1;
    try line(w, k);
    const words = view.print(&buf, "core.agent.deny.{d}w", .{a.id});
    const reads = "The agent reads the words in the message box, and goes on";
    try answer(w, k, words, "Deny, and say what I typed", reads);
    assert(k <= 4);
}

/// Answer `k`: the row `id`, whose own id is its command; a click anywhere on it answers.
fn answer(w: *Writer, k: u32, id: []const u8, text: []const u8, tip: []const u8) !void {
    try row(w, k, id, "core.chat-ask-row", tip);
    var buf: [32]u8 = undefined;
    const says = view.print(&buf, "core.agent.ask.o{d}.t", .{k});
    try view.label(w, says, id, "core.chat-ask-says", text);
}

/// An answer's row and its number. The ids in it are the card's: those that begin as an answer's do
/// are what a key looks for (`view/gui/field.zig`).
fn row(w: *Writer, k: u32, id: []const u8, style: []const u8, tip: []const u8) Writer.Error!void {
    assert(std.mem.startsWith(u8, id, "core.agent.")); // no plugin or theme reaches it
    assert(k > 0);
    try view.node(w, id, "panel", LIST, style);
    try rec.attr(w, "tooltip", tip);
    try rec.attr(w, "command", id);
    var buf: [32]u8 = undefined;
    var n: [8]u8 = undefined;
    const number = view.print(&buf, "core.agent.ask.o{d}.n", .{k});
    try view.label(w, number, id, "core.chat-ask-n", view.print(&n, "{d}", .{k}));
}

/// The line over answer `k`.
fn line(w: *Writer, k: u32) Writer.Error!void {
    assert(k > 1);
    var buf: [32]u8 = undefined;
    const id = view.print(&buf, "core.agent.ask.o{d}.over", .{k});
    try view.node(w, id, "panel", LIST, "core.chat-ask-line");
}

/// Always: the answer, and under it what it grants, whole and as text (it is wider than the call
/// above it). No key presses it.
fn always(w: *Writer, k: u32, ask: u32, words: []const u8, hash: u64) Writer.Error!void {
    assert(words.len > 0);
    var buf: [64]u8 = undefined;
    const id = view.print(&buf, "core.agent.allow.{d}a{x:0>16}", .{ ask, hash });
    const until = "Until you take it back in the ⋮ menu, or leave this chat. A click only";
    try row(w, k, id, "core.chat-ask-scope", until);
    const box = "core.agent.ask.always";
    try view.node(w, box, "panel", id, "core.chat-ask-more");
    var says: [32]u8 = undefined;
    const title = view.print(&says, "core.agent.ask.o{d}.t", .{k});
    try view.label(w, title, box, "core.chat-ask-says", "Yes, always allow in this chat");
    // Longer than that, it scrolls: the answers below stay in sight.
    const long = words.len > 4 * LONG;
    if (long) try view.node(w, "core.agent.ask.scopebox", "scroll", box, "core.chat-ask-long");
    const in = if (long) "core.agent.ask.scopebox" else box;
    try view.node(w, "core.agent.ask.scope", "prose", in, "core.chat-ask-text");
    try w.writeAll("  value \"Without asking, every call of\\n~~~\\n");
    try rows.fenced(w, words);
    try w.writeAll("\\n~~~\"\n");
}

/// The ⋮ menu's rows that take an Always back.
pub fn grants(w: *Writer, in: view.Inputs) Writer.Error!void {
    assert(in.gate == .open);
    for (in.granted) |g| {
        assert(g.words.len > 0);
        var buf: [40]u8 = undefined;
        const id = view.print(&buf, "core.agent.deny.g{d}", .{g.id});
        try view.node(w, id, "item", "agent.more", "chat-item");
        try w.writeAll("  label \"Always allowed: ");
        try rec.escape(w, g.words);
        try w.writeAll(" (take it back)\"\n");
        try rec.attr(w, "tooltip", g.words);
        try rec.attr(w, "command", id);
    }
}
