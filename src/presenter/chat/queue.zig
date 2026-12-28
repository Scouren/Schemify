//! What the person said while a turn runs, in a card over the composer: a
//! row for each message that waits, with Send now (at the turn's next step), Edit and Delete. Pure:
//! the pane in, records out.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const chat = @import("../../entity/chat/port.zig");
const rec = @import("../editor/contribution.zig").records;
const icons = @import("icons.zig");
const view = @import("chat.zig");

/// Messages drawn at once: the composer keeps its room.
const SHOWN_MAX = 6;
/// Bytes of a message's first line a row shows.
const TEXT_MAX = 80;
const CARD = "agent.queue";

/// The card of the shown conversation's queue, while something waits.
pub fn list(w: *Writer, in: view.Inputs) Writer.Error!void {
    assert(in.gate != .off);
    const waits = in.pane.queued;
    if (waits.len == 0) return;
    const start = w.end;
    const open = !in.pane.shut.contains(.queue);
    const head = CARD ++ ".head";
    try view.node(w, CARD, "panel", "agent.dock", "chat-queue");
    try view.node(w, head, "panel", CARD, "chat-queue-head");
    try rec.attr(w, "tooltip", if (open) "Fold the queue" else "Show what waits");
    try rec.attr(w, "command", "agent.toggle.queue");
    var buf: [48]u8 = undefined;
    try view.label(w, CARD ++ ".title", head, "chat-queue-title", "Queued Messages");
    try view.label(w, CARD ++ ".count", head, "chat-badge", view.print(&buf, "{d}", .{waits.len}));
    const when = "Sends after agent finishes working";
    try view.label(w, CARD ++ ".says", head, "chat-queue-says", when);
    try view.node(w, CARD ++ ".arrow", "label", head, "chat-chev");
    try rec.attr(w, "icon", if (open) icons.ICON_OPEN else icons.ICON_SHUT);
    if (!open) return;
    for (waits[0..@min(waits.len, SHOWN_MAX)]) |q| try message(w, q);
    if (waits.len > SHOWN_MAX) {
        const more = view.print(&buf, "and {d} more wait", .{waits.len - SHOWN_MAX});
        try view.label(w, CARD ++ ".more", CARD, "chat-step-metric", more);
    }
    assert(w.end > start);
}

/// A message that waits: its first line, then Send now, Edit (back into the box) and Delete. One
/// that is on its way says so instead of offering it.
fn message(w: *Writer, q: chat.pane.Queued) Writer.Error!void {
    assert(q.id > 0);
    assert(q.text.len > 0);
    var row_buf: [32]u8 = undefined;
    var buf: [48]u8 = undefined;
    const row = view.print(&row_buf, CARD ++ ".q{d}", .{q.id});
    try view.node(w, row, "panel", CARD, "chat-queue-row");
    const text = view.print(&buf, "{s}.text", .{row});
    try view.label(w, text, row, "chat-queue-text", firstLine(q.text));
    try rec.attr(w, "tooltip", q.text[0..whole(q.text, 1024)]);
    if (q.now) {
        const when = view.print(&buf, "{s}.when", .{row});
        try view.label(w, when, row, "chat-step-metric", "Next step");
    }
    for ([_][4][]const u8{
        .{ "now", "Send now", "agent.edit.n", icons.ICON_SEND },
        .{ "edit", "Edit", "agent.edit.q", icons.ICON_EDIT },
        .{ "drop", "Delete", "agent.drop.q", icons.ICON_TRASH },
    }) |b| {
        if (q.now and std.mem.eql(u8, b[0], "now")) continue;
        const id = view.print(&buf, "{s}.{s}", .{ row, b[0] });
        try view.node(w, id, "button", row, "chat-icon-sm");
        try rec.attr(w, "label", b[1]);
        try rec.attr(w, "icon", b[3]);
        try rec.attr(w, "tooltip", b[1]);
        try rec.attr(w, "command", view.print(&buf, "{s}{d}", .{ b[2], q.id }));
    }
}

/// The message's first line, at most `TEXT_MAX` bytes.
fn firstLine(text: []const u8) []const u8 {
    const line = std.mem.sliceTo(text, '\n');
    const n = whole(line, TEXT_MAX);
    assert(n <= TEXT_MAX);
    return line[0..n];
}

/// At most `max` bytes of `s`, as whole characters.
fn whole(s: []const u8, max: usize) usize {
    var n = @min(s.len, max);
    while (n > 0 and n < s.len and s[n] & 0xc0 == 0x80) n -= 1;
    return n;
}

test "a row for each message that waits, shut a count, and nothing while none does" {
    const t = std.testing;
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var pane: chat.Pane = .{};
    try list(&out.writer, .{ .pane = &pane, .gate = .open, .busy = true });
    try t.expectEqualStrings("", out.written());
    const long: [100]u8 = @splat('x');
    pane.queued = &.{
        .{ .id = 3, .text = "use M5\nand M6", .now = false },
        .{ .id = 4, .text = "é" ++ long, .now = true },
    };
    try list(&out.writer, .{ .pane = &pane, .gate = .open, .busy = true });
    const text = out.written();
    for ([_][]const u8{
        "label \"use M5\"",          "command \"agent.edit.q3\"", "command \"agent.edit.n3\"",
        "command \"agent.drop.q3\"", "command \"agent.drop.q4\"", "label \"Next step\"",
    }) |x| try t.expect(std.mem.indexOf(u8, text, x) != null);
    try t.expect(std.mem.indexOf(u8, text, "agent.edit.n4") == null);
    try t.expect(std.mem.indexOf(u8, text, "label \"é" ++ long[0..78] ++ "\"") != null);
    try t.expect(std.unicode.utf8ValidateSlice(text));
    try t.expect(std.mem.indexOf(u8, text, "style chat-badge\n  label \"2\"\n") != null);
    var last: usize = 0;
    const row = "q3.text label|q3.now button|q3.edit button|q3.drop button";
    var parts = std.mem.splitScalar(u8, row, '|');
    while (parts.next()) |x| {
        const at = std.mem.indexOf(u8, text, x) orelse return error.NoNode;
        try t.expect(at > last);
        last = at;
    }
    pane.shut.insert(.queue);
    out.clearRetainingCapacity();
    try list(&out.writer, .{ .pane = &pane, .gate = .open, .busy = true });
    try t.expect(std.mem.indexOf(u8, out.written(), "agent.queue.q") == null);
    try t.expect(std.mem.indexOf(u8, out.written(), "command \"agent.toggle.queue\"") != null);
    try t.expect(std.mem.indexOf(u8, out.written(), "style chat-badge\n  label \"2\"\n") != null);
}
