//! The conversations' drawer over the left of the pane: a new one, the plugins and skills, the
//! project's conversations, newest first, and the settings. The header's first icon opens it to
//! browse, the second with a search field that has the keyboard (`interactor/chat/picker.zig`).
//! Pure: the conversations in, records out.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const rec = @import("../editor/contribution.zig").records;
const icons = @import("icons.zig");
const view = @import("chat.zig");

const D = "dialog.chats";

/// The drawer, while it is open.
pub fn draw(w: *Writer, in: view.Inputs) Writer.Error!void {
    if (!in.picking) return;
    assert(in.gate == .open);
    assert(in.past.len <= in.chats_all);
    try w.writeAll("node " ++ D ++ " dialog\n  label \"Conversations\"\n" ++
        "  style chat-history-drawer\n");
    try view.node(w, D ++ ".head", "panel", D, "chat-history-head");
    try view.icon(w, D ++ ".close", D ++ ".head", "Close", icons.ICON_BAD, "dialog.close");
    try view.node(w, D ++ ".gap", "panel", D, "chat-drawer-gap");
    if (in.seeking) try view.activity.search(w, D, D, "Search conversations", in.find);
    try view.node(w, D ++ ".new", "button", D, "chat-history-action");
    try rec.attr(w, "label", "New Conversation");
    try rec.attr(w, "icon", icons.ICON_PLUS);
    try rec.attr(w, "command", "agent.new");
    try nav(w, "tools", icons.ICON_TOOLBOX, "Customizations", "view.store.plugin");
    try view.node(w, D ++ ".heading", "panel", D, "chat-nav-top");
    try view.label(w, D ++ ".heading.text", D ++ ".heading", "chat-nav-note", "Conversations");
    try view.node(w, D ++ ".box", "scroll", D, "chat-history-list");
    try view.node(w, D ++ ".list", "panel", D ++ ".box", "chat-history-rows");
    for (in.past, 0..) |p, k| try row(w, in, p, k);
    if (in.past.len == 0) {
        const none = if (in.chats_all == 0) "No chats in this project yet" else "No chat matches";
        try view.label(w, D ++ ".none", D ++ ".list", "palette-empty", none);
    }
    try nav(w, "settings", icons.ICON_GEAR, "Settings", "view.settings");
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

/// Conversation `p`, the `k`-th listed: its title, with how long ago it was or that it is at work,
/// over the project it is of.
fn row(w: *Writer, in: view.Inputs, p: view.Past, k: usize) Writer.Error!void {
    assert(p.title.len < 1 << 16);
    const on = in.open_past == p.n;
    var buf: [48]u8 = undefined;
    var id_buf: [32]u8 = undefined;
    const id = view.print(&id_buf, D ++ ".row.{d}", .{k});
    try view.node(w, id, "panel", D ++ ".list", if (on) "chat-past-on" else "chat-past-row");
    try rec.attr(w, "tooltip", p.title);
    try rec.attr(w, "command", view.print(&buf, "agent.history.{d}", .{p.n}));
    var line_buf: [40]u8 = undefined;
    const line = view.print(&line_buf, "{s}.line", .{id});
    try view.node(w, line, "panel", id, "chat-past-line");
    const style = if (on) "chat-past-title-on" else "chat-past-title";
    try view.label(w, view.print(&buf, "{s}.title", .{id}), line, style, p.title);
    const busy = on and in.busy;
    const when = view.print(&buf, "{s}.when", .{id});
    try view.label(w, when, line, "chat-past-when", if (busy) "" else p.when);
    if (busy) try rec.attr(w, "icon", icons.ICON_BUSY);
    const sub = view.print(&buf, "{s}.project", .{id});
    try view.label(w, sub, id, if (on) "chat-past-sub-on" else "chat-past-sub", in.project);
    try rec.attr(w, "icon", icons.ICON_FOLDER);
}
