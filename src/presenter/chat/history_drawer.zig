//! The chats' drawer over the left of the pane: a new one, the Marketplace, the project's chats,
//! newest first, each with Rename and Delete, and the settings of the agent. The header's first
//! icon opens it to browse, the second with a search field that has the keyboard
//! (`interactor/chat/picker.zig`). Pure: the chats in, records out.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const rec = @import("../editor/contribution.zig").records;
const icons = @import("icons.zig");
const view = @import("chat.zig");

const D = "dialog.chats";
/// Bytes of a title a row shows whole.
const TITLE = 24;

/// The drawer, while it is open.
pub fn draw(w: *Writer, in: view.Inputs) Writer.Error!void {
    if (!in.picking) return;
    assert(in.gate == .open);
    assert(in.past.len <= in.chats_all);
    try w.writeAll("node " ++ D ++ " dialog\n  label \"Chats\"\n" ++
        "  style chat-history-drawer\n");
    try view.node(w, D ++ ".head", "panel", D, "chat-history-head");
    try view.icon(w, D ++ ".close", D ++ ".head", "Close", icons.ICON_BAD, "dialog.close");
    try view.node(w, D ++ ".gap", "panel", D, "chat-drawer-gap");
    if (in.seeking) try view.activity.search(w, D, D, "Search chats", in.find);
    try view.node(w, D ++ ".new", "button", D, "chat-history-action");
    try rec.attr(w, "label", "New chat");
    try rec.attr(w, "icon", icons.ICON_PLUS);
    try rec.attr(w, "command", "agent.new");
    try nav(w, "tools", icons.ICON_TOOLBOX, "Marketplace", "view.store.plugin");
    try view.node(w, D ++ ".heading", "panel", D, "chat-nav-top");
    try view.label(w, D ++ ".heading.text", D ++ ".heading", "chat-nav-note", "Chats");
    try view.node(w, D ++ ".box", "scroll", D, "chat-history-list");
    try view.node(w, D ++ ".list", "panel", D ++ ".box", "chat-history-rows");
    for (in.past, 0..) |p, k| try row(w, in, p, k);
    if (in.past.len == 0) {
        const none = if (in.chats_all == 0) "No chats in this project yet" else "No chat matches";
        try view.label(w, D ++ ".none", D ++ ".list", "palette-empty", none);
    }
    try nav(w, "settings", icons.ICON_GEAR, "AI settings", "view.settings.AI");
    try view.node(w, D ++ ".end", "panel", D, "chat-drawer-end");
}

/// A row that leads elsewhere: an icon and a word.
fn nav(
    w: *Writer,
    comptime name: []const u8,
    icon: []const u8,
    text: []const u8,
    command: []const u8,
) Writer.Error!void {
    assert(command.len > 0);
    const id = D ++ "." ++ name;
    try view.node(w, id, "panel", D, "chat-nav");
    try rec.attr(w, "command", command);
    try view.label(w, id ++ ".text", id, "chat-nav-text", text);
    try rec.attr(w, "icon", icon);
}

/// Chat `p`, the `k`-th listed: its title, or the field of its name while that is edited, over the
/// project it is of and how long ago it was or that it is at work; at the right what to do with it.
fn row(w: *Writer, in: view.Inputs, p: view.Past, k: usize) Writer.Error!void {
    assert(p.title.len < 1 << 16);
    const on = in.open_past == p.n;
    var buf: [48]u8 = undefined;
    var id_buf: [32]u8 = undefined;
    const id = view.print(&id_buf, D ++ ".row.{d}", .{k});
    try view.node(w, id, "panel", D ++ ".list", if (on) "chat-past-on" else "chat-past-row");
    if (in.naming == p.n) {
        try view.node(w, D ++ ".name", "text_input", id, "chat-past-name");
        try rec.attr(w, "value", p.title);
        try rec.attr(w, "label", "The chat's name");
        return rec.attr(w, "command", "agent.history");
    }
    if (p.title.len > TITLE) try rec.attr(w, "tooltip", p.title); // it may be cut
    try rec.attr(w, "command", view.print(&buf, "agent.history.{d}", .{p.n}));
    var words_buf: [40]u8 = undefined;
    const words = view.print(&words_buf, "{s}.words", .{id});
    try view.node(w, words, "panel", id, "chat-past-words");
    const style = if (on) "chat-past-title-on" else "chat-past-title";
    try view.label(w, view.print(&buf, "{s}.title", .{id}), words, style, p.title);
    var line_buf: [40]u8 = undefined;
    const line = view.print(&line_buf, "{s}.line", .{id});
    try view.node(w, line, "panel", words, "chat-past-line");
    const sub = view.print(&buf, "{s}.project", .{id});
    try view.label(w, sub, line, if (on) "chat-past-sub-on" else "chat-past-sub", in.project);
    try rec.attr(w, "icon", icons.ICON_FOLDER);
    const busy = on and in.busy;
    const when = view.print(&buf, "{s}.when", .{id});
    try view.label(w, when, line, "chat-past-when", if (busy) "" else p.when);
    if (busy) try rec.attr(w, "icon", icons.ICON_BUSY);
    const acts = view.print(&line_buf, "{s}.acts", .{id});
    try view.node(w, acts, "panel", id, "chat-past-acts");
    for ([_][3][]const u8{
        .{ "name", "Rename", icons.ICON_EDIT },
        .{ "drop", "Delete", icons.ICON_TRASH },
    }) |b| {
        const act = view.print(&buf, "{s}.{s}", .{ id, b[0] });
        try view.node(w, act, "button", acts, "chat-icon-sm");
        try rec.attr(w, "label", b[1]);
        try rec.attr(w, "icon", b[2]);
        try rec.attr(w, "tooltip", b[1]);
        try rec.attr(w, "command", view.print(&buf, "agent.history.{s}{d}", .{ b[0], p.ms }));
    }
}
