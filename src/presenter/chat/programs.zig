//! The person's agent programs in the pane: the screen shown in the conversation's place while the
//! one it uses is not installed or not signed in, and the list the model picker begins with. Pure:
//! the pane in, records out.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const rec = @import("../editor/contribution.zig").records;
const view = @import("chat.zig");
const icons = @import("icons.zig");

/// One agent program: whether it is on this machine, and whether the pane uses it. `terminal`: the
/// words that sign in to it there, when it opens no browser itself.
pub const Program = struct {
    name: []const u8,
    here: bool,
    used: bool,
    site: []const u8,
    terminal: []const u8 = "",
};

/// What the pane needs before anybody answers in it.
pub const Need = enum { program, login };

const SELF = "agent.login";

fn used(in: view.Inputs) ?Program {
    for (in.programs) |p| if (p.used) return p;
    return null;
}

/// The screen: what is missing, how to get it, and the other programs there are.
pub fn screen(w: *Writer, in: view.Inputs, need: Need) Writer.Error!void {
    const start = w.end;
    try view.node(w, "agent.head", "panel", "agent.pane", "chat-head");
    try view.label(w, "agent.title", "agent.head", "chat-title", "Agent");
    try view.node(w, "agent.spacer", "panel", "agent.head", "spacer");
    try view.node(w, "agent.more", "dropdown", "agent.head", "chat-icon");
    try rec.attr(w, "label", "More");
    try rec.attr(w, "icon", icons.ICON_MORE);
    try view.item(w, "agent.move", "Move or close the panel…", "view.pane_menu.agent");
    try view.node(w, SELF, "panel", "agent.pane", "chat-empty");
    try view.node(w, SELF ++ ".top", "panel", SELF, "spacer");
    try view.node(w, SELF ++ ".mark", "label", SELF, "chat-empty-mark");
    try rec.attr(w, "icon", if (need == .login) icons.ICON_LOCK else icons.ICON_SPARK);
    const now = used(in);
    const name = if (now) |p| p.name else "";
    const words = if (now) |p| p.terminal else "";
    var buf: [160]u8 = undefined;
    const title = if (need == .login)
        view.print(&buf, "Sign in to {s}", .{name})
    else
        "Bring your own agent";
    try view.label(w, SELF ++ ".title", SELF, "chat-empty-title", title);
    try view.label(w, SELF ++ ".why", SELF, "chat-empty-sub", if (need == .login and words.len > 0)
        view.print(&buf, "Run `{s}` in a terminal, then come back.", .{words})
    else if (need == .login)
        "It opens your browser. Schemify never sees your password or key."
    else
        "Install one of these and sign in to it. It works on this design with you.");
    const go = if (words.len > 0) "I have signed in" else "Sign in";
    if (need == .login) try choice(w, "in", go, "agent.model.login", "core.chat-login");
    for (in.programs, 0..) |p, k| {
        if (need == .login and p.used) continue;
        var id_buf: [24]u8 = undefined;
        var cmd: [24]u8 = undefined;
        const text = if (p.here)
            view.print(&buf, "Use {s}", .{p.name})
        else
            view.print(&buf, "{s}: not installed", .{p.name});
        const id = view.print(&id_buf, "a{d}", .{k});
        try choice(w, id, text, view.print(&cmd, "agent.model.a{d}", .{k}), "chat-suggest");
        if (!p.here) try rec.attr(w, "tooltip", p.site);
    }
    if (in.login_said.len > 0) {
        try view.node(w, SELF ++ ".said", "prose", SELF, "chat-login-note");
        try rec.attr(w, "value", in.login_said);
    }
    try view.node(w, SELF ++ ".end", "panel", SELF, "spacer");
    assert(w.end > start);
}

fn choice(
    w: *Writer,
    id: []const u8,
    text: []const u8,
    command: []const u8,
    style: []const u8,
) Writer.Error!void {
    assert(text.len > 0);
    var buf: [40]u8 = undefined;
    const node = if (std.mem.startsWith(u8, style, "core."))
        view.print(&buf, "core." ++ SELF ++ ".{s}", .{id})
    else
        view.print(&buf, SELF ++ ".{s}", .{id});
    try view.node(w, node, "button", SELF, style);
    try rec.attr(w, "label", text);
    try rec.attr(w, "command", command);
}

/// The programs as items of the model picker, when there is more than one to choose from.
pub fn items(w: *Writer, in: view.Inputs) Writer.Error!void {
    if (in.programs.len < 2) return;
    var buf: [40]u8 = undefined;
    for (in.programs, 0..) |p, k| {
        const id = view.print(&buf, "agent.program.a{d}", .{k});
        try view.node(w, id, "item", "agent.model", "chat-item");
        try rec.attr(w, "label", p.name);
        if (!p.here) try rec.attr(w, "accel", "not installed");
        try rec.attr(w, "command", view.print(&buf, "agent.model.a{d}", .{k}));
        try rec.attr(w, "checked", if (p.used) "1" else "0");
    }
    try view.node(w, "agent.program.sep", "separator", "agent.model", "chat-sep");
}
