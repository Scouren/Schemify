//! The composer: the card of the `@` and `/` menu over it, the box with the person's words, and its
//! bar: Add context, the model and how hard it thinks, what the agent may do, and the round buttons
//! that send or queue, and while a turn runs stop it. The keys the box takes press nodes of the ⋮
//! menu (`head.zig`, `view/gui/field.zig`). Pure: the pane in, records out.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const programs = @import("programs.zig");
const agents = @import("../../entity/agent/agents.zig");
const chat = @import("../../entity/chat/port.zig");
const rec = @import("../editor/contribution.zig").records;
const view = @import("chat.zig");
const danger = @import("danger.zig");
const icons = @import("icons.zig");

/// The box's placeholder.
const ASKS = "Ask anything, @ to mention, / for actions";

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
    try bar(w, in);
    assert(w.buffer[w.end - 1] == '\n');
}

/// Rows of the `@` and `/` menu seen at once; more of them scroll.
const ROWS = 10;

/// The `@` and `/` menu in a card of its own above the box, the highlighted row in sight. The view
/// runs the nodes of its keys (`keys`) for Up, Down, Enter or Tab and Escape while it is there
/// (`field.zig` `chatKeys`).
fn menu(w: *Writer, in: view.Inputs) Writer.Error!void {
    if (in.menu.len == 0) return;
    assert(in.menu_at < in.menu.len);
    const style = if (in.menu.len > ROWS) "chat-menu-long" else "chat-menu";
    try view.node(w, "agent.menu", "scroll", "agent.dock", style);
    var id: [32]u8 = undefined;
    try rec.attr(w, "value", view.print(&id, "agent.menu.m{d}", .{in.menu_at}));
    for (in.menu, 0..) |c, k| {
        const look = if (k == in.menu_at) "chat-menu-on" else "chat-menu-row";
        try view.node(w, view.print(&id, "agent.menu.m{d}", .{k}), "item", "agent.menu", look);
        try rec.attr(w, "label", c.label);
        if (c.note.len > 0) try rec.attr(w, "accel", c.note);
        try rec.attr(w, "tooltip", c.label);
        try rec.attr(w, "command", view.print(&id, "agent.pick.m{d}", .{k}));
    }
    if (in.menu_more == 0) return;
    var buf: [48]u8 = undefined;
    const more = view.print(&buf, "{d} more: type a part of the name", .{in.menu_more});
    try view.label(w, "agent.menu.more", "agent.menu", "chat-step-metric", more);
}

/// The nodes the composer's keys press, as rows of the ⋮ menu: the menu's while it is up, what
/// Escape shuts or stops, and Send at once while a turn runs.
pub fn keys(w: *Writer, in: view.Inputs) Writer.Error!void {
    assert(in.gate == .open);
    if (in.menu.len > 0) {
        try view.item(w, "agent.menu.prev", "Previous suggestion (↑)", "agent.pick.prev");
        try view.item(w, "agent.menu.next", "Next suggestion (↓)", "agent.pick.next");
        try view.item(w, "agent.menu.pick", "Take the suggestion (Enter)", "agent.pick.pick");
        try view.item(w, "agent.menu.close", "Close the suggestions (Esc)", "agent.pick.close");
    }
    if (in.pane.back != null) {
        try view.item(w, "agent.stop", "Close the undo question (Esc)", "agent.edit.cancel");
    } else if (in.busy) try view.item(w, "agent.stop", "Stop (Esc)", "agent.cancel");
    if (in.busy) try view.item(w, chat.NOW_NODE, "Send at once (Alt+Enter)", "agent.send");
    for (in.pane.queued) |q| if (!q.now) { // what Alt+Enter sends of an empty box
        var buf: [32]u8 = undefined;
        const go = view.print(&buf, "agent.edit.n{d}", .{q.id});
        return view.item(w, "agent.send.queued", "Send the first queued message at once", go);
    };
}

/// The box's bar: Add context, the model, then at the right what the agent may do and the buttons.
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
    try usage(w, in);
    try view.node(w, "agent.bar.spacer", "panel", "agent.bar", "spacer");
    try mode(w, in);
    try buttons(w, in);
    assert(w.end > start);
}

/// Percent used from which what is left is said as a warning, and as nearly nothing.
const WARN = 75;
const BAD = 90;

/// How much is left of the plan: of its limit that is nearest, and in its list every one. Nothing
/// for an API key.
fn usage(w: *Writer, in: view.Inputs) Writer.Error!void {
    if (in.usage.len == 0) return;
    var most = in.usage[0];
    for (in.usage[1..]) |x| if (x.used > most.used) {
        most = x;
    };
    assert(most.used <= 100);
    const style = if (most.used >= BAD) "chat-pill-bad" else if (most.used >= WARN)
        "chat-pill-warn"
    else
        "chat-pill";
    var buf: [32]u8 = undefined;
    try view.node(w, "agent.usage", "dropdown", "agent.bar", style);
    try rec.attr(w, "label", view.print(&buf, "{d}% left", .{100 - most.used}));
    try rec.attr(w, "tooltip", "What is left of your plan");
    for (in.usage, 0..) |x, k| {
        var said: [64]u8 = undefined;
        const id = view.print(&buf, "agent.usage.l{d}", .{k});
        try view.node(w, id, "item", "agent.usage", "chat-item"); // words: it has no command
        try rec.attr(w, "label", x.name);
        try rec.attr(w, "accel", limit(&said, x, @divFloor(in.now_ms, 1000)));
    }
}

/// One limit: `89% used, new in 6 h`.
fn limit(buf: []u8, x: agents.Limit, now_s: i64) []const u8 {
    const min = @divFloor(x.until - now_s, 60);
    if (x.until == 0 or min <= 0 or now_s <= 0) return view.print(buf, "{d}% used", .{x.used});
    const n, const unit = if (min >= 48 * 60)
        .{ @divFloor(min, 1440), "days" }
    else if (min >= 60) .{ @divFloor(min, 60), "h" } else .{ min, "min" };
    return view.print(buf, "{d}% used, new in {d} {s}", .{ x.used, n, unit });
}

/// Send, or while a turn runs Stop, and once there are words Queue.
fn buttons(w: *Writer, in: view.Inputs) Writer.Error!void {
    const has = std.mem.trim(u8, in.pane.draft.items, " \t\r\n").len > 0;
    if (in.busy) {
        const halt = "Stop (Esc or Ctrl+D)";
        try round(w, "agent.halt", "chat-stopping", halt, icons.ICON_STOP, "agent.cancel");
        if (!has) return;
    }
    const name = if (in.busy)
        "Send when the agent is done (Enter) · at once (Alt+Enter)"
    else
        "Send (Enter) · Shift+Enter begins a new line";
    const style = if (has) "chat-send" else "chat-send-off";
    // Nothing to send: it has no command, so it takes no click.
    try round(w, "agent.send", style, name, icons.ICON_SEND, if (has) "agent.send" else "");
}

fn round(
    w: *Writer,
    id: []const u8,
    style: []const u8,
    name: []const u8,
    icon: []const u8,
    command: []const u8,
) Writer.Error!void {
    try view.node(w, id, "button", "agent.bar", style);
    try rec.attr(w, "label", name);
    try rec.attr(w, "icon", icon);
    try rec.attr(w, "tooltip", name);
    if (command.len > 0) try rec.attr(w, "command", command);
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

/// The model picker, one pill: the program's name or the model picked, and how hard it thinks in
/// a dimmer word. It lists the programs, each with its models beside it, and then the efforts.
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
    if (in.efforts.len > 1) try efforts(w, in);
}

/// How hard the model thinks, a list of its own behind the model's. A model that does not take it
/// says so.
fn efforts(w: *Writer, in: view.Inputs) Writer.Error!void {
    assert(in.gate == .open);
    try view.node(w, "agent.effort", "menu", "agent.model", "chat-item");
    try rec.attr(w, "label", "Thinking effort");
    const now: usize = if (in.thinks) in.pane.effort else 0;
    try rec.attr(w, "accel", effortName(in.efforts[@min(now, in.efforts.len - 1)]));
    try rec.attr(w, "checked", "0"); // its words stand under the programs' names
    for (in.efforts, 0..) |n, k| {
        var buf: [48]u8 = undefined;
        const id = view.print(&buf, "agent.effort.e{d}", .{k});
        try view.node(w, id, "item", "agent.effort", "chat-item");
        try rec.attr(w, "label", effortName(n));
        try rec.attr(w, "command", view.print(&buf, "agent.model.e{d}", .{k}));
        try rec.attr(w, "checked", if (k == now) "1" else "0");
        const tip = if (in.thinks)
            "Harder is slower and costs more"
        else
            "This model sets its own thinking";
        try rec.attr(w, "tooltip", tip);
        if (!in.thinks and k > 0) try rec.attr(w, "disabled", "1");
    }
}
