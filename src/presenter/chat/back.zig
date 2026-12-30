//! Going back to a message of the person's: the confirm that Undo to
//! this point opens under it. Undo takes the chat back, and the agent's design changes since, when
//! there are any, unless the person unticks them; what it never takes back is named. Undo and the
//! choice of the design alone are `core.` nodes, answered only by a click on them. Pure: the pane
//! in, records out.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const chat = @import("../../entity/chat/port.zig");
const rec = @import("../editor/contribution.zig").records;
const icons = @import("icons.zig");
const view = @import("chat.zig");

const NOTE = "Not taken back: ";
const SAYS = "Your message goes back to the box and everything after it is removed.";
/// The tick and what it is of.
const TICK = "agent.back.design";

/// The confirm of message `i` in panel `id`, while it is open. A message read back from a past
/// conversation has no checkpoint: only the chat goes back.
pub fn confirm(w: *Writer, in: view.Inputs, i: u32, id: []const u8) Writer.Error!void {
    if (in.pane.back != i) return;
    assert(in.gate != .off);
    assert(in.pane.past <= chat.pane.OPEN_MAX + 1);
    const has = i >= in.pane.past and in.pane.back_has;
    var buf: [56]u8 = undefined;
    var box_buf: [48]u8 = undefined;
    const box = view.print(&box_buf, "{s}.back", .{id});
    try view.node(w, box, "panel", id, "chat-confirm");
    const title = view.print(&buf, "{s}.title", .{box});
    try view.label(w, title, box, "chat-confirm-title", "Undo to this point?");
    try view.node(w, view.print(&buf, "{s}.says", .{box}), "prose", box, "chat-confirm-text");
    try rec.attr(w, "value", SAYS);
    if (has) try tick(w, box, in.pane.back_design);
    if (in.pane.stays().len > 0) {
        var said: [NOTE.len + chat.pane.BACK_MAX]u8 = undefined;
        const text = view.print(&said, NOTE ++ "{s}", .{in.pane.stays()});
        try view.node(w, view.print(&buf, "{s}.note", .{box}), "prose", box, "chat-confirm-text");
        try rec.attr(w, "value", text);
    }
    var core: [48]u8 = undefined;
    // The design alone, the chat kept: not while a turn runs, which would change it again.
    if (has and !in.busy) {
        const only = view.print(&core, "core.agent.restore.{d}", .{i});
        // On a line of its own: the three buttons are wider than a narrow pane.
        try view.node(w, only, "button", box, "core.chat-quiet");
        try rec.attr(w, "label", "Only the design, keep the chat");
        try rec.attr(w, "tooltip", "Revert the agent's changes since this message; yours stay");
        try rec.attr(w, "command", only);
    }
    var bar_buf: [56]u8 = undefined;
    const bar = view.print(&bar_buf, "{s}.buttons", .{box});
    try view.node(w, bar, "panel", box, "chat-confirm-row");
    try view.node(w, view.print(&buf, "{s}.space", .{box}), "panel", bar, "spacer");
    try view.node(w, view.print(&buf, "{s}.cancel", .{box}), "button", bar, "chat-stop");
    try rec.attr(w, "label", "Cancel");
    try rec.attr(w, "command", "agent.edit.cancel");
    const what = if (has and in.pane.back_design) "b" else "c";
    const yes = view.print(&core, "core.agent.restore.{s}{d}", .{ what, i });
    try view.button(w, bar, yes, "Undo", yes, true);
}

/// "Also undo the design changes", ticked or not; a click on its words flips it too.
fn tick(w: *Writer, box: []const u8, on: bool) Writer.Error!void {
    assert(std.mem.startsWith(u8, box, "agent.r"));
    const line = "agent.back.line";
    try view.node(w, line, "panel", box, "chat-confirm-row");
    try rec.attr(w, "command", "agent.edit.design");
    try view.node(w, TICK, "checkbox", line, if (on) "chat-check-on" else "chat-check");
    try rec.attr(w, "label", "Also undo the design changes");
    try rec.attr(w, "icon", icons.ICON_OK);
    try rec.attr(w, "checked", if (on) "1" else "0");
    try rec.attr(w, "command", "agent.edit.design");
    const text = "Also undo the design changes";
    try view.label(w, "agent.back.text", line, "chat-confirm-choice", text);
}

test "the confirm: what it takes back by the tick, what it never does, and the design alone" {
    const t = std.testing;
    var pane: chat.Pane = .{};
    defer pane.deinit(t.allocator);
    const stays = "sim.run ×2";
    @memcpy(pane.back_buf[0..stays.len], stays);
    pane.back_len = stays.len;
    const Case = struct {
        back: ?u32 = 3,
        past: u32 = 0,
        changed: bool = true,
        design: bool = true,
        busy: bool = false,
        has: []const []const u8 = &.{},
        not: []const []const u8 = &.{},
    };
    const both = "node core.agent.restore.b3 button\n";
    const alone = "node core.agent.restore.c3 button\n";
    const design = "node core.agent.restore.3 button\n";
    for ([_]Case{
        .{ .back = null, .not = &.{"node"} },
        .{ .back = 2, .not = &.{"node"} },
        .{
            .has = &.{
                "Undo to this point?", NOTE ++ stays, both, design, "agent.edit.cancel",
                "checked \"1\"",
            },
            .not = &.{alone},
        },
        .{ .design = false, .has = &.{ alone, design, "checked \"0\"" }, .not = &.{both} },
        // A turn that runs is stopped by going back; the design alone is not offered meanwhile.
        .{ .busy = true, .has = &.{both}, .not = &.{design} },
        // Read back from a file: no checkpoint, so no design to take back.
        .{ .past = 4, .has = &.{alone}, .not = &.{ both, design, "agent.back.design" } },
        // The agent changed nothing since: there is nothing of the design to take back.
        .{ .changed = false, .has = &.{alone}, .not = &.{ both, design, "agent.back.design" } },
    }) |k| {
        pane.back = k.back;
        pane.past = k.past;
        pane.back_design = k.design;
        pane.back_has = k.changed;
        var out: std.Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        try confirm(&out.writer, .{ .pane = &pane, .gate = .open, .busy = k.busy }, 3, "agent.r3");
        for (k.has) |x| try t.expect(std.mem.indexOf(u8, out.written(), x) != null);
        for (k.not) |x| try t.expect(std.mem.indexOf(u8, out.written(), x) == null);
    }
}
