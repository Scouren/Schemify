//! The composer: the card of the `@` and `/` menu over it, the box with the person's words, and its
//! bar: Add context, the model and how hard it thinks, what the agent may do, and one round button
//! that sends, queues or stops. The keys the box takes press nodes of the ⋮ menu (`head.zig`,
//! `view/gui/field.zig`). Pure: the pane in, records out.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const programs = @import("programs.zig");
const chat = @import("../../entity/chat/port.zig");
const rec = @import("../editor/contribution.zig").records;
const view = @import("chat.zig");
const danger = @import("danger.zig");
const icons = @import("icons.zig");

/// The box's placeholder.
const ASKS = "Ask anything, @ to mention, / for actions";
// The model providers' terms ask that people be told beside the answers that this is AI and must
// be checked: here, and in the empty conversation (`chat.zig` `HELLO_SUB`).
const TIP = "AI can be wrong: check its work.\nEnter sends · Shift+Enter a new line · " ++
    "Alt+Enter sends at once";

/// The menu's card while it is up, then the box with its bar.
pub fn draw(w: *Writer, in: view.Inputs) Writer.Error!void {
    assert(in.gate == .open);
    try menu(w, in);
    try view.node(w, "agent.box", "panel", "agent.dock", "chat-box");
    var id: [32]u8 = undefined;
    const name = view.print(&id, "agent.input.{d}", .{in.pane.sent});
    try view.node(w, name, "text_area", "agent.box", "chat-input");
    try rec.attr(w, "value", in.pane.draft.items);
    try rec.attr(w, "label", ASKS);
    try rec.attr(w, "command", "agent.send");
    try rec.attr(w, "input", "agent.draft");
    try rec.attr(w, "tooltip", TIP);
    try bar(w, in);
    assert(w.buffer[w.end - 1] == '\n');
}

/// The `@` and `/` menu in a card of its own above the box. The view runs the nodes of its keys
/// (`keys`) for Up, Down, Enter or Tab and Escape while it is there (`field.zig` `chatKeys`).
fn menu(w: *Writer, in: view.Inputs) Writer.Error!void {
    if (in.menu.len == 0) return;
    assert(in.menu_at < in.menu.len);
    try view.node(w, "agent.menu", "panel", "agent.dock", "chat-queue");
    var id: [32]u8 = undefined;
    for (in.menu, 0..) |c, k| {
        const style = if (k == in.menu_at) "chat-menu-on" else "chat-menu-row";
        try view.node(w, view.print(&id, "agent.menu.m{d}", .{k}), "item", "agent.menu", style);
        try rec.attr(w, "label", c.label);
        if (c.note.len > 0) try rec.attr(w, "accel", c.note);
        try rec.attr(w, "tooltip", c.label);
        try rec.attr(w, "command", view.print(&id, "agent.pick.m{d}", .{k}));
    }
}

/// The nodes the composer's keys press, as rows of the ⋮ menu: the menu's while it is up, and
/// Cancel and Send immediately while a turn runs.
pub fn keys(w: *Writer, in: view.Inputs) Writer.Error!void {
    assert(in.gate == .open);
    if (in.menu.len > 0) {
        try view.item(w, "agent.menu.prev", "Previous suggestion (↑)", "agent.pick.prev");
        try view.item(w, "agent.menu.next", "Next suggestion (↓)", "agent.pick.next");
        try view.item(w, "agent.menu.pick", "Take the suggestion (Enter)", "agent.pick.pick");
        try view.item(w, "agent.menu.close", "Close the suggestions (Esc)", "agent.pick.close");
    }
    if (!in.busy) return;
    try view.item(w, "agent.stop", "Cancel (Esc)", "agent.cancel");
    try view.item(w, chat.NOW_NODE, "Send immediately (Alt+Enter)", "agent.send");
}

/// The box's bar: Add context, the model, then at the right what the agent may do and the button.
fn bar(w: *Writer, in: view.Inputs) Writer.Error!void {
    assert(in.gate == .open);
    const start = w.end;
    try view.node(w, "agent.bar", "panel", "agent.box", "chat-bar");
    try view.node(w, "agent.add", "dropdown", "agent.bar", "chat-icon");
    try rec.attr(w, "label", "Add context");
    try rec.attr(w, "icon", icons.ICON_PLUS);
    try rec.attr(w, "tooltip", "Add context");
    for ([_][3][]const u8{
        .{ "agent.add.files", "Files and folders", "agent.edit.at" },
        .{ "agent.add.actions", "Actions", "agent.edit.slash" },
    }) |x| {
        try view.node(w, x[0], "item", "agent.add", "chat-item");
        try rec.attr(w, "label", x[1]);
        try rec.attr(w, "command", x[2]);
    }
    try models(w, in);
    try view.node(w, "agent.bar.spacer", "panel", "agent.bar", "spacer");
    try mode(w, in);
    try button(w, in);
    assert(w.end > start);
}

/// Send, Queue or Stop: the one round button. Stop only while the box is empty.
fn button(w: *Writer, in: view.Inputs) Writer.Error!void {
    const has = std.mem.trim(u8, in.pane.draft.items, " \t\r\n").len > 0;
    const stops = in.busy and !has;
    const id = if (stops) "agent.halt" else "agent.send";
    const style = if (stops) "chat-stopping" else if (has) "chat-send" else "chat-send-off";
    try view.node(w, id, "button", "agent.bar", style);
    const name = if (stops)
        "Cancel (Esc or Ctrl+D)"
    else if (in.busy)
        "Queue message (Enter) · Send immediately (Alt+Enter)"
    else
        "Send (Enter)";
    try rec.attr(w, "label", name);
    try rec.attr(w, "icon", if (stops) icons.ICON_STOP else icons.ICON_SEND);
    try rec.attr(w, "tooltip", name);
    // Nothing to send: it has no command, so it takes no click.
    if (stops or has) try rec.attr(w, "command", if (stops) "agent.cancel" else "agent.send");
}

/// What the agent may do, and Dangerously Allow with it (`danger.zig`).
fn mode(w: *Writer, in: view.Inputs) Writer.Error!void {
    assert(in.gate == .open);
    const on = in.pane.allow == .on;
    const Mode = struct { name: []const u8, word: []const u8, icon: []const u8, says: []const u8 };
    const MODES = [_]Mode{
        .{
            .name = "agent",
            .word = "Agent",
            .icon = icons.ICON_SHIELD,
            .says = "Edits wait for your Accept",
        },
        .{ .name = "ask", .word = "Ask", .icon = icons.ICON_EYE, .says = "Reads only" },
        .{
            .name = "plan",
            .word = "Plan",
            .icon = icons.ICON_PLAN,
            .says = "Reads, runs, writes a plan",
        },
    };
    const now = for (MODES) |m| {
        if (std.mem.eql(u8, m.name, @tagName(in.pane.mode))) break m;
    } else unreachable; // a row for every mode
    const style = if (on) "chat-pill-bad" else "chat-pill";
    try view.node(w, "agent.mode", "dropdown", "agent.bar", style);
    try rec.attr(w, "label", if (on) danger.NAME else now.word);
    try rec.attr(w, "icon", if (on) icons.ICON_SHIELD_ALERT else now.icon);
    try rec.attr(w, "tooltip", "Agent stages edits and runs benches; Ask only reads; Plan " ++
        "reads, runs and writes a plan you build");
    for (MODES) |m| {
        var buf: [32]u8 = undefined;
        const id = view.print(&buf, "agent.mode.{s}", .{m.name});
        try view.node(w, id, "item", "agent.mode", "chat-item");
        try rec.attr(w, "label", m.word);
        try rec.attr(w, "accel", m.says);
        try rec.attr(w, "command", id);
        const here = !on and std.mem.eql(u8, m.name, now.name);
        try rec.attr(w, "checked", if (here) "1" else "0");
    }
    try danger.item(w, in);
}

/// What the person reads for a level of `Agent.efforts`.
fn effortName(word: []const u8) []const u8 {
    const NAMES = [_][2][]const u8{
        .{ "", "Auto" },     .{ "minimal", "Minimal" }, .{ "low", "Low" },
        .{ "high", "High" }, .{ "medium", "Medium" },   .{ "xhigh", "Extra high" },
        .{ "max", "Max" },
    };
    for (NAMES) |n| if (std.mem.eql(u8, n[0], word)) return n[1];
    return word;
}

/// Models the picker lists; the others are found by name (`/model`), for a menu does not scroll.
const SHOWN_MAX = 14;

/// The model picker, one pill: the program's name or the model picked, and how hard it thinks in
/// a dimmer word. It lists the programs, the program's own choice, each model it offers, and then
/// the efforts.
fn models(w: *Writer, in: view.Inputs) Writer.Error!void {
    assert(in.models.len < 1 << 16);
    const picked = in.pane.model();
    const name = for (in.models) |m| {
        if (std.mem.eql(u8, m.id, picked)) break m.name;
    } else if (picked.len > 0) picked else for (in.programs) |p| {
        if (p.used) break p.name;
    } else "Model";
    try view.node(w, "agent.model", "dropdown", "agent.bar", "chat-pill-model");
    try rec.attr(w, "label", name);
    const hard = in.thinks and in.pane.effort > 0 and in.pane.effort < in.efforts.len;
    try rec.attr(w, "accel", if (hard) effortName(in.efforts[in.pane.effort]) else "");
    try rec.attr(w, "tooltip", "The agent, its model, and how hard it thinks");
    try programs.items(w, in);
    var buf: [48]u8 = undefined;
    try view.node(w, "agent.model.m0", "item", "agent.model", "chat-item");
    try rec.attr(w, "label", "Its own choice");
    try rec.attr(w, "command", "agent.model.0");
    try rec.attr(w, "checked", if (picked.len == 0) "1" else "0");
    var shown: usize = 0;
    for (in.models, 1..) |m, k| {
        if (std.mem.eql(u8, m.id, "default")) continue; // the row above
        const on = std.mem.eql(u8, m.id, picked);
        if (shown == SHOWN_MAX and !on) continue;
        shown += @intFromBool(!on);
        const id = view.print(&buf, "agent.model.m{d}", .{k});
        try view.node(w, id, "item", "agent.model", "chat-item");
        try rec.attr(w, "label", m.name);
        if (m.note.len > 0) try rec.attr(w, "tooltip", m.note);
        try rec.attr(w, "command", view.print(&buf, "agent.model.{d}", .{k}));
        try rec.attr(w, "checked", if (on) "1" else "0");
    }
    if (in.models.len > SHOWN_MAX + 1) {
        try view.node(w, "agent.model.more", "item", "agent.model", "chat-item");
        var said: [48]u8 = undefined;
        const text = view.print(&said, "All {d}: type /model", .{in.models.len});
        try rec.attr(w, "label", text);
        try rec.attr(w, "command", "agent.pick.model");
    }
    if (in.efforts.len < 2) return;
    try view.node(w, "agent.model.sep", "separator", "agent.model", "chat-sep");
    try efforts(w, in);
}

/// How hard the model thinks, a list of its own behind the model's. A model that does not take it
/// says so.
fn efforts(w: *Writer, in: view.Inputs) Writer.Error!void {
    assert(in.gate == .open);
    try view.node(w, "agent.effort", "menu", "agent.model", "chat-item");
    try rec.attr(w, "label", "Thinking effort");
    for (in.efforts, 0..) |n, k| {
        var buf: [48]u8 = undefined;
        const id = view.print(&buf, "agent.effort.e{d}", .{k});
        try view.node(w, id, "item", "agent.effort", "chat-item");
        try rec.attr(w, "label", effortName(n));
        try rec.attr(w, "command", view.print(&buf, "agent.model.e{d}", .{k}));
        const now: usize = if (in.thinks) in.pane.effort else 0;
        try rec.attr(w, "checked", if (k == now) "1" else "0");
        const tip = if (in.thinks)
            "Harder is slower and uses more of your plan"
        else
            "This model sets its own thinking";
        try rec.attr(w, "tooltip", tip);
        if (!in.thinks and k > 0) try rec.attr(w, "disabled", "1");
    }
}
