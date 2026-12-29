//! The ask that waits for the person, pinned over the composer while it is open: the harness's
//! exact question, the tool, everything it would run with, and the answers, a row each. The oldest
//! one that waits; the rest are counted. Only the shown conversation's: its answer goes to that
//! conversation. What is asked scrolls and gives way in a low pane; the answers never do.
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

/// What of an ask the pane shows: its id, its question, the call's tool, and how many asks wait.
pub const Ask = struct {
    id: u32,
    why: []const u8,
    tool: []const u8 = "",
    /// What the call runs, as text (a program's command line), and what the agent says it is for;
    /// "" when the call has none.
    command: []const u8 = "",
    about: []const u8 = "",
    /// Its other arguments, as JSON ("" when the call is not known).
    args: []const u8 = "",
    waiting: u32 = 1,
    /// What Always would grant, and the hash the button carries of it; null: it takes none.
    always: ?struct { words: []const u8, hash: u64 } = null,
};

/// An Always the person gave: what takes it back (`core.agent.deny.<id>`) and its words.
pub const Granted = struct { id: []const u8, words: []const u8 };

/// Bytes and lines of what is asked past which it scrolls in a box of a fixed height.
const LONG = 400;
const LINES = 8;
/// Bytes of a question that is the card's title: under the canvas, and at the side, where the pane
/// may be narrow.
const LINE = [2]usize{ 48, 28 };
/// Bytes of what Always grants that stand in its answer's own words.
const SHORT = 36;
/// The box of the answers: the one place a key looks for one.
const LIST = "core.agent.ask.buttons";
/// The box of what is asked.
const TEXT = "core.agent.ask.box";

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
    // A question of a line is the head; one that says more stands under it.
    const line_ = std.mem.indexOfAny(u8, a.why, "\n`*") == null and
        a.why.len <= LINE[@intFromBool(!in.wide)];
    const title = if (line_) a.why else "Permission";
    try view.label(w, "core.agent.ask.title", head, "core.chat-ask-title", title);
    try rec.attr(w, "icon", icons.ICON_SHIELD);
    if (a.tool.len > 0 and !(line_ and std.mem.indexOf(u8, a.why, a.tool) != null)) {
        try view.label(w, "core.agent.ask.tool", head, "core.chat-ask-tool", a.tool);
    }
    var buf: [64]u8 = undefined;
    if (a.waiting > 1) {
        const more = view.print(&buf, "1 of {d}", .{a.waiting});
        try view.label(w, "core.agent.ask.count", head, "core.chat-ask-tool", more);
    }
    if (in.low and in.pane.queued.len > 0) { // their list has no room (`chat.zig` `dock`)
        const waits = view.print(&buf, "{d} queued", .{in.pane.queued.len});
        try view.label(w, "core.agent.ask.queued", head, "core.chat-ask-tool", waits);
    }
    // All of it: a cut argument would hide what is allowed, so it scrolls.
    const bytes = a.why.len + a.about.len + a.command.len + a.args.len;
    const lines = std.mem.countScalar(u8, a.command, '\n') + std.mem.countScalar(u8, a.args, ',');
    const long = bytes > LONG or lines > LINES;
    const style = if (long) "core.chat-ask-long" else "core.chat-ask-args";
    try view.node(w, TEXT, "scroll", card, style);
    if (!line_) {
        try view.node(w, "core.agent.ask.why", "prose", TEXT, "core.chat-ask-why");
        try rec.attr(w, "value", a.why);
    }
    if (a.about.len > 0) { // the agent's words, as they are: no Markdown
        try view.node(w, "core.agent.ask.said", "prose", TEXT, "core.chat-ask-about");
        try rec.attr(w, "value", a.about);
    }
    if (a.command.len > 0) {
        try view.node(w, "core.agent.ask.command", "prose", TEXT, "core.chat-ask-text");
        try w.writeAll("  value \"~~~\\n");
        try rows.fenced(w, a.command);
        try w.writeAll("\\n~~~\"\n");
    }
    if (a.args.len > 2) { // not `{}`
        try view.node(w, "core.agent.ask.args", "prose", TEXT, "core.chat-ask-text");
        try w.writeAll("  value \"~~~\\n");
        try rows.laid(w, a.args);
        try w.writeAll("\\n~~~\"\n");
    }
    try answers(w, in, a);
    assert(w.end > start);
}

/// The answers, one to a row, or in a pane that is wide and low as many to a line as fit, all of
/// one look: yes once, Always where the ask takes it, no, and no with the words in the box. None is
/// picked before the person picks it. The two a key answers say which.
fn answers(w: *Writer, in: view.Inputs, a: Ask) Writer.Error!void {
    assert(a.id > 0);
    const list = if (in.wide) "core.chat-ask-list-wide" else "core.chat-ask-list";
    try view.node(w, LIST, "panel", "core.agent.ask", list);
    var buf: [64]u8 = undefined;
    var k: u32 = 1;
    const allow = view.print(&buf, "core.agent.allow.{d}", .{a.id});
    try answer(w, in, k, .{ allow, "Yes, allow this time", "Alt+Y", "Allow this once" });
    if (a.always) |o| {
        k += 1;
        if (!in.wide) try line(w, k);
        try always(w, in, k, a.id, o.words, o.hash);
    }
    k += 1;
    if (!in.wide) try line(w, k);
    const deny = view.print(&buf, "core.agent.deny.{d}", .{a.id});
    const goes = "Refuse this call; the agent goes on without it";
    try answer(w, in, k, .{ deny, "Deny", "Alt+N", goes });
    k += 1;
    if (!in.wide) try line(w, k);
    const words = view.print(&buf, "core.agent.deny.{d}w", .{a.id});
    const reads = "The agent reads the words in the message box, and goes on";
    try answer(w, in, k, .{ words, "Deny, and say what I typed", "", reads });
    assert(k <= 4);
}

/// Answer `k`: the row `id`, whose own id is its command, its text, key and tooltip; a click
/// anywhere on it answers, and so does the key ("" none does).
fn answer(w: *Writer, in: view.Inputs, k: u32, x: [4][]const u8) Writer.Error!void {
    const id, const text, const key, const tip = x;
    try row(w, id, rowOf(in), tip);
    var buf: [32]u8 = undefined;
    const says = view.print(&buf, "core.agent.ask.o{d}.t", .{k});
    try view.label(w, says, id, saysOf(in), text);
    if (key.len == 0) return;
    const cap = view.print(&buf, "core.agent.ask.o{d}.key", .{k});
    try view.label(w, cap, id, "core.chat-ask-key", key);
}

fn rowOf(in: view.Inputs) []const u8 {
    return if (in.wide) "core.chat-ask-row-wide" else "core.chat-ask-row";
}

fn saysOf(in: view.Inputs) []const u8 {
    return if (in.wide) "core.chat-ask-says-wide" else "core.chat-ask-says";
}

/// An answer's row. The ids in it are the card's: those that begin as an answer's do are what a key
/// looks for (`view/gui/field.zig`).
fn row(w: *Writer, id: []const u8, style: []const u8, tip: []const u8) Writer.Error!void {
    assert(std.mem.startsWith(u8, id, "core.agent.")); // no plugin or theme reaches it
    try view.node(w, id, "panel", LIST, style);
    try rec.attr(w, "tooltip", tip);
    try rec.attr(w, "command", id);
}

/// The line over answer `k`.
fn line(w: *Writer, k: u32) Writer.Error!void {
    assert(k > 1);
    var buf: [32]u8 = undefined;
    const id = view.print(&buf, "core.agent.ask.o{d}.over", .{k});
    try view.node(w, id, "panel", LIST, "core.chat-ask-line");
}

/// Always: the answer, and what it grants, whole and as text (it is wider than the call above it):
/// in its line, which breaks where the pane is narrow, or under it. No key presses it.
fn always(
    w: *Writer,
    in: view.Inputs,
    k: u32,
    ask: u32,
    words: []const u8,
    hash: u64,
) Writer.Error!void {
    assert(words.len > 0);
    var buf: [64]u8 = undefined;
    const id = view.print(&buf, "core.agent.allow.{d}a{x:0>16}", .{ ask, hash });
    const until = "Until you take it back in the ⋮ menu, or leave this chat. A click only";
    var says: [32]u8 = undefined;
    const title = view.print(&says, "core.agent.ask.o{d}.t", .{k});
    if (words.len <= SHORT and std.mem.indexOfScalar(u8, words, '\n') == null) {
        if (in.wide) {
            try row(w, id, rowOf(in), until);
            try view.node(w, title, "label", id, saysOf(in));
        } else {
            try row(w, id, "core.chat-ask-scope", until);
            // `.said`: as it is, no Markdown (`view/gui/prose_node.zig`).
            const said = view.print(&says, "core.agent.ask.o{d}.said", .{k});
            try view.node(w, said, "prose", id, "core.chat-ask-says-long");
        }
        try w.print("  {s} \"Yes, always allow ", .{if (in.wide) "label" else "value"});
        try rec.escape(w, words);
        return w.writeAll(" in this chat\"\n");
    }
    try row(w, id, "core.chat-ask-scope", until);
    const box = "core.agent.ask.always";
    try view.node(w, box, "panel", id, "core.chat-ask-more");
    try view.label(w, title, box, "core.chat-ask-says", "Yes, always allow in this chat");
    // Longer than that, it scrolls: the answers below stay in sight.
    const long = words.len > LONG;
    if (long) try view.node(w, "core.agent.ask.scopebox", "scroll", box, "core.chat-ask-long");
    const at = if (long) "core.agent.ask.scopebox" else box;
    try view.node(w, "core.agent.ask.scope", "prose", at, "core.chat-ask-text");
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
        const id = view.print(&buf, "core.agent.deny.{s}", .{g.id});
        try view.node(w, id, "item", "agent.more", "chat-item");
        try w.writeAll("  label \"Always allowed: ");
        try rec.escape(w, g.words);
        try w.writeAll(" (take it back)\"\n");
        try rec.attr(w, "tooltip", g.words);
        try rec.attr(w, "command", id);
    }
}
