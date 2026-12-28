//! The chat's head: the conversations and their search at the left, the title, and at the right
//! what else there is to do with the conversation (`⋮`), a new one, and its activity. The ⋮
//! menu also holds the nodes the composer's keys press (`view/gui/field.zig`). Pure: the pane in,
//! records out.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const harness = @import("../../entity/harness/harness.zig");
const rec = @import("../editor/contribution.zig").records;
const view = @import("chat.zig");
const ask_mod = @import("ask.zig");
const composer = @import("composer.zig");
const icons = @import("icons.zig");

const BAR = "agent.head";
const RIGHT = "agent.head.right";

/// The bar of buttons and the title over the conversation.
pub fn draw(w: *Writer, in: view.Inputs) Writer.Error!void {
    assert(in.gate == .open);
    const start = w.end;
    try view.node(w, BAR, "panel", "agent.pane", "chat-head");
    const past = "Conversations";
    try view.icon(w, "agent.past", BAR, past, icons.ICON_HISTORY, "agent.history.list");
    const seek = "Search conversations";
    try view.icon(w, "agent.seek", BAR, seek, icons.ICON_SEARCH, "agent.history.search");
    try view.label(w, "agent.title", BAR, "chat-thread-title", harness.transcript.title(in.rows));
    try view.node(w, RIGHT, "panel", BAR, "chat-head-right");
    try more(w, in);
    try view.icon(w, "agent.new", RIGHT, "New conversation", icons.ICON_PLUS, "agent.new");
    const work = "Background tasks";
    try view.icon(w, "agent.activity", RIGHT, work, icons.ICON_PANE, "agent.history.activity");
    assert(w.end > start);
}

/// What else there is to do with the conversation.
fn more(w: *Writer, in: view.Inputs) Writer.Error!void {
    assert(in.gate == .open);
    try view.node(w, "agent.more", "dropdown", RIGHT, "chat-icon");
    try rec.attr(w, "label", "More");
    try rec.attr(w, "icon", icons.ICON_MORE);
    try rec.attr(w, "tooltip", "More");
    try view.item(w, "agent.more.find", "Search in conversation (Ctrl+F)", "agent.toggle.find");
    try ask_mod.grants(w, in);
    try composer.keys(w, in);
    try view.node(w, "agent.more.sep", "separator", "agent.more", "chat-sep");
    try view.item(w, "agent.more.recall", "Take back my last words (Up)", "agent.edit.recall");
    const ask = in.pane.mode == .ask;
    const to = if (ask) "Agent mode (Shift+Tab)" else "Ask mode (Shift+Tab)";
    try view.item(w, "agent.more.mode", to, if (ask) "agent.mode.agent" else "agent.mode.ask");
    try view.item(w, "agent.move", "Move or close the panel…", "view.pane_menu.agent");
}
