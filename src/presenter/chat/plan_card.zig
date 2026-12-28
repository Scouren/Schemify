//! The plan the agent staged in Plan mode, as its card: the text in a
//! field the person edits, and Proceed, Open, Reject, Proceed in a new chat, Keep planning. One
//! longer than a field holds is shown and not edited here: Open has the whole file. Pure.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const chat = @import("../../entity/chat/port.zig");
const rec = @import("../editor/contribution.zig").records;
const view = @import("chat.zig");
const FIELD_MAX = @import("../../entity/ui/ui.zig").FIELD_MAX;

/// Whether file card `c` is the staged plan, which is shown as one.
pub fn shows(in: view.Inputs, c: chat.pane.Card) bool {
    assert(in.pane.cards.items.len <= chat.pane.CARDS_MAX);
    const p = in.pane.plan orelse return false;
    const f = c.file orelse return false;
    assert(c.path.len > 0);
    return c.state == .open and p.id > 0 and f.id == p.id;
}

/// The plan's text and answers, in the panel `id` of its card `c`.
pub fn card(w: *Writer, in: view.Inputs, c: chat.pane.Card, id: []const u8) Writer.Error!void {
    assert(shows(in, c));
    assert(id.len > 0);
    const p = in.pane.plan.?;
    const f = c.file.?;
    const edits = p.text.len <= FIELD_MAX;
    if (edits) {
        try view.node(w, "agent.plan.text", "text_area", id, "chat-input");
        try rec.attr(w, "input", "agent.prompt");
    } else try view.node(w, "agent.plan.text", "prose", id, "chat-card-body");
    try rec.attr(w, "value", p.text);
    var row_buf: [48]u8 = undefined;
    const row = view.print(&row_buf, "{s}.buttons", .{id});
    try view.node(w, row, "panel", id, "chat-card-buttons");
    var buf: [80]u8 = undefined;
    if (!in.busy) { // it may still change
        const go = view.print(&buf, "core.agent.approve.p{d}", .{p.id});
        try view.button(w, row, go, "Proceed", go, true);
    }
    const open = view.print(&buf, "agent.toggle.f{d}", .{f.id});
    try small(w, row, open, "Open", open);
    try view.node(w, view.print(&buf, "{s}.spacer", .{row}), "panel", row, "spacer");
    const no = view.print(&buf, "core.agent.deny.f{d}_{x:0>16}", .{ f.id, f.hash });
    try view.button(w, row, no, "Reject", no, false);
    if (in.busy) return;
    // A row of their own: the pane may be too narrow for all five.
    var last_buf: [48]u8 = undefined;
    const last = view.print(&last_buf, "{s}.build", .{id});
    try view.node(w, last, "panel", id, "chat-card-buttons");
    const fresh = view.print(&buf, "core.agent.approve.q{d}", .{p.id});
    try view.button(w, last, fresh, "Proceed in a new chat", fresh, false);
    try small(w, last, "agent.plan.on", "Keep planning", "agent.mode.plan");
}

fn small(w: *Writer, row: []const u8, id: []const u8, text: []const u8, cmd: []const u8) !void {
    assert(!std.mem.startsWith(u8, id, "core."));
    assert(text.len > 0);
    assert(cmd.len > 0);
    try view.node(w, id, "button", row, "chat-stop");
    try rec.attr(w, "label", text);
    try rec.attr(w, "command", cmd);
}

test "the plan's card: edited and built when idle, and no other file's card" {
    const t = std.testing;
    var pane: chat.Pane = .{ .plan = .{ .id = 4, .path = "plans/a.md", .text = "1. \"x\"" } };
    var c: chat.pane.Card =
        .{ .after = 0, .ops = 0, .path = @constCast("p"), .label = @constCast("l") };
    c.file = .{ .id = 4, .hash = 1, .base = 0, .added = 1, .removed = 0, .body = &.{} };
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try t.expect(shows(.{ .pane = &pane, .gate = .open }, c));
    try card(&out.writer, .{ .pane = &pane, .gate = .open }, c, "agent.c0");
    for ([_][]const u8{
        "node agent.plan.text text_area", "input \"agent.prompt\"", "core.agent.approve.p4",
        "core.agent.approve.q4",          "agent.mode.plan",        "core.agent.deny.f4_",
    }) |x| if (std.mem.indexOf(u8, out.written(), x) == null) {
        std.debug.print("no {s} in {s}\n", .{ x, out.written() });
        return error.TestUnexpectedResult;
    };
    out.clearRetainingCapacity();
    const busy: view.Inputs = .{ .pane = &pane, .gate = .open, .busy = true };
    try card(&out.writer, busy, c, "agent.c0");
    try t.expect(std.mem.indexOf(u8, out.written(), "core.agent.approve") == null);
    const long: [FIELD_MAX + 1]u8 = @splat('x');
    pane.plan.?.text = &long;
    out.clearRetainingCapacity();
    try card(&out.writer, .{ .pane = &pane, .gate = .open }, c, "agent.c0");
    try t.expect(std.mem.indexOf(u8, out.written(), "text_area") == null);
    c.file.?.id = 5;
    try t.expect(!shows(.{ .pane = &pane, .gate = .open }, c));
}
