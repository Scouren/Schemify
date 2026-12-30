//! The person's agent programs in the pane: the screen shown in the conversation's place while the
//! one it uses is not installed or not signed in, and the list the model picker begins with. Pure:
//! the pane in, records out.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const agents = @import("../../entity/agent/agents.zig");
const rec = @import("../editor/contribution.zig").records;
const view = @import("chat.zig");
const icons = @import("icons.zig");

/// One agent program: whether it is on this machine, and whether the pane uses it. `terminal`: the
/// words that sign in to it there, when it opens no browser itself; `key`: how with an API key.
/// `models`: those it offers; `asks`: what it is asked for them says why there are none.
pub const Program = struct {
    name: []const u8,
    here: bool,
    used: bool,
    site: []const u8,
    terminal: []const u8 = "",
    key: union(enum) { browser, terminal: []const u8 } = .{ .terminal = "" },
    models: []const agents.Model = &.{},
    asks: enum { now, unsaid, unused } = .unsaid,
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
    try view.item(w, "agent.move", "Move or close this pane…", "view.pane_menu.agent");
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
        "It opens your browser. Schemify keeps no password or key."
    else
        "Install one of these and sign in to it. It works on this design with you.");
    if (in.login_said.len > 0) {
        try view.node(w, SELF ++ ".said", "prose", SELF, "chat-login-note");
        try rec.attr(w, "value", in.login_said);
    }
    const go = if (words.len > 0) "I have signed in" else "Sign in";
    if (need == .login) try choice(w, "in", go, "agent.model.login", "core.chat-login");
    if (need == .login) if (now) |p| try keyed(w, p);
    if (need == .login and in.login_back) {
        try choice(w, "back", "Back", "agent.model.back", "chat-suggest");
    }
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
    try view.says(w, in, SELF);
    try view.node(w, SELF ++ ".end", "panel", SELF, "spacer");
    assert(w.end > start);
}

/// The sign-in with an API key: the program's own page for it, or its words for a terminal.
fn keyed(w: *Writer, p: Program) Writer.Error!void {
    var buf: [160]u8 = undefined;
    switch (p.key) {
        .browser => try choice(w, "key", "Use an API key", "agent.model.key", "core.chat-key"),
        .terminal => |words| if (words.len > 0) {
            const text = view.print(&buf, "With an API key: run `{s}` in a terminal.", .{words});
            try view.node(w, SELF ++ ".key", "prose", SELF, "chat-login-note");
            try rec.attr(w, "value", text);
        },
    }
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

/// The programs in the model picker, each with the list of its models beside it.
pub fn items(w: *Writer, in: view.Inputs) Writer.Error!void {
    var buf: [40]u8 = undefined;
    for (in.programs, 0..) |p, k| {
        const id = view.print(&buf, "agent.program.a{d}", .{k});
        try view.node(w, id, if (p.here) "menu" else "item", "agent.model", "chat-item");
        try rec.attr(w, "label", p.name);
        try rec.attr(w, "checked", if (p.used) "1" else "0");
        if (p.here) {
            try models(w, in, p, k);
            continue;
        }
        try rec.attr(w, "accel", "not installed");
        try rec.attr(w, "tooltip", p.site);
        try rec.attr(w, "command", view.print(&buf, "agent.model.a{d}", .{k}));
    }
    if (in.programs.len == 0) return;
    if (used(in) != null) {
        try view.node(w, "agent.program.account", "item", "agent.model", "chat-item");
        try rec.attr(w, "label", "Another account, or an API key…");
        try rec.attr(w, "command", "agent.model.account");
        try rec.attr(w, "checked", "0"); // its words stand under the programs' names
    }
    try view.node(w, "agent.program.sep", "separator", "agent.model", "chat-sep");
}

/// Models a program's list shows; the others are found by name (`/model`).
const SHOWN_MAX = 14;

/// The models of program `p`, the `k`-th: its own choice first.
fn models(w: *Writer, in: view.Inputs, p: Program, k: usize) Writer.Error!void {
    assert(p.models.len < 1 << 16);
    const picked = in.pane.model();
    var own: []const u8 = "The model it is set to use";
    for (p.models) |m| if (std.mem.eql(u8, m.id, "default") and m.note.len > 0) {
        own = m.note;
    };
    try model(w, k, 0, "Default", own, p.used and picked.len == 0);
    var shown: usize = 0;
    for (p.models, 1..) |m, n| {
        if (std.mem.eql(u8, m.id, "default")) continue; // the row above
        const on = p.used and std.mem.eql(u8, m.id, picked);
        if (shown == SHOWN_MAX and !on) continue;
        shown += @intFromBool(!on);
        try model(w, k, n, m.name, m.note, on);
    }
    var buf: [40]u8 = undefined;
    var said: [64]u8 = undefined;
    const id = view.print(&buf, "agent.program.a{d}.more", .{k});
    var parent: [40]u8 = undefined;
    const list = view.print(&parent, "agent.program.a{d}", .{k});
    if (p.models.len > SHOWN_MAX + 1) {
        try view.node(w, id, "item", list, "chat-item");
        const text = view.print(&said, "All {d}: type /model", .{p.models.len});
        try rec.attr(w, "label", text);
        if (p.used) try rec.attr(w, "command", "agent.pick.model");
        if (!p.used) try rec.attr(w, "disabled", "1");
    } else if (p.models.len == 0) {
        try view.node(w, id, "item", list, "chat-item");
        try rec.attr(w, "label", switch (p.asks) {
            .now => "Asking for its models…",
            .unsaid => "It did not say its models",
            .unused => "Its models show once you use it",
        });
        try rec.attr(w, "disabled", "1");
        try rec.attr(w, "checked", "0"); // under the row above
    }
}

/// Row `n` of program `k`'s models.
fn model(
    w: *Writer,
    k: usize,
    n: usize,
    name: []const u8,
    note: []const u8,
    on: bool,
) Writer.Error!void {
    var buf: [48]u8 = undefined;
    var parent: [40]u8 = undefined;
    const list = view.print(&parent, "agent.program.a{d}", .{k});
    const id = view.print(&buf, "agent.program.a{d}.m{d}", .{ k, n });
    try view.node(w, id, "item", list, "chat-item");
    try rec.attr(w, "label", name);
    if (note.len > 0) try rec.attr(w, "tooltip", note);
    try rec.attr(w, "command", view.print(&buf, "agent.model.p{d}m{d}", .{ k, n }));
    try rec.attr(w, "checked", if (on) "1" else "0");
}
