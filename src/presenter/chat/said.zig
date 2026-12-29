//! A message of the person's: a bubble at the right as wide as its words, at most four fifths of
//! the log, with nothing in it but them. Under it, seen while the message has the pointer or the
//! keyboard, when it was said, Copy, and Undo to this point (`back.zig`). Pure: the row in, records
//! out.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const harness = @import("../../entity/harness/harness.zig");
const chat = @import("../../entity/chat/port.zig");
const rec = @import("../editor/contribution.zig").records;
const back = @import("back.zig");
const icons = @import("icons.zig");
const rows = @import("rows.zig");
const view = @import("chat.zig");

/// Lines of a message shown before "Show more", and characters a line of it holds.
// ponytail: counted for the pane at its own width (420 px); a wider one shows fewer lines than it
// could. The view's measured lines fix that.
const LINES_MAX = 9;
const COLS = 44;

/// Message `i` under `agent.log`.
pub fn row(
    w: *Writer,
    in: view.Inputs,
    r: *const harness.transcript.Transcript,
    i: u32,
) Writer.Error!void {
    assert(r.kindOf(i) == .user);
    var id_buf: [32]u8 = undefined;
    const id = view.print(&id_buf, "agent.r{d}", .{i});
    var buf: [64]u8 = undefined;
    try view.node(w, id, "panel", "agent.log", "chat-said");
    if (i > 0) {
        try view.node(w, view.print(&buf, "{s}.top", .{id}), "panel", id, "chat-said-top");
    }
    var line_buf: [40]u8 = undefined;
    const line = view.print(&line_buf, "{s}.row", .{id});
    try view.node(w, line, "panel", id, "chat-said-row");
    try view.node(w, view.print(&buf, "{s}.gap", .{id}), "panel", line, "spacer");
    var box_buf: [40]u8 = undefined;
    const box = view.print(&box_buf, "{s}.box", .{id});
    try view.node(w, box, "panel", line, "chat-user");
    const text = r.textOf(i);
    const most = shown(text);
    const cut = most < text.len and i < chat.pane.OPEN_MAX;
    const open = !cut or in.open.isSet(i);
    // As they typed it, a pasted netlist's lines too: no Markdown (`view/gui/prose_node.zig`).
    try view.node(w, view.print(&buf, "{s}.said", .{id}), "prose", box, "chat-user-text");
    try rec.attr(w, "value", if (open) text else text[0..most]);
    if (cut) {
        try view.node(w, view.print(&buf, "{s}.more", .{id}), "button", box, "chat-said-more");
        try rec.attr(w, "label", if (open) "Show less" else "Show more");
        try rec.attr(w, "command", view.print(&buf, "agent.toggle.{d}", .{i}));
    }
    try actions(w, in, r, i, id);
    try back.confirm(w, in, i, id);
}

/// The row under the bubble.
fn actions(
    w: *Writer,
    in: view.Inputs,
    r: *const harness.transcript.Transcript,
    i: u32,
    id: []const u8,
) Writer.Error!void {
    var acts_buf: [40]u8 = undefined;
    var buf: [64]u8 = undefined;
    const acts = view.print(&acts_buf, "{s}.acts", .{id});
    try view.node(w, acts, "panel", id, "chat-acts");
    try view.node(w, view.print(&buf, "{s}.space", .{id}), "panel", acts, "spacer");
    const at = r.rows.items(.start_ms)[i];
    assert(in.now_ms >= 0);
    if (at > 0 and in.now_ms > 0) {
        const time = view.print(&buf, "{s}.time", .{id});
        try view.node(w, time, "label", acts, "chat-time");
        var said: [16]u8 = undefined;
        // A value: a minute that passes composes no tree.
        try rows.value(w, time, "label", rows.ago(&said, @intCast(in.now_ms), @intCast(at)));
    }
    try rows.copy(w, acts, i);
    const undo = view.print(&buf, "agent.edit.{d}", .{i});
    try view.node(w, undo, "button", acts, "chat-icon-sm");
    try rec.attr(w, "label", "Undo to this point");
    try rec.attr(w, "icon", icons.ICON_UNDO);
    try rec.attr(w, "tooltip", "Undo to this point");
    try rec.attr(w, "command", undo);
}

/// Whether message `text` has more than is shown before "Show more".
pub fn folds(text: []const u8) bool {
    return shown(text) < text.len;
}

/// How much of `text` fits `LINES_MAX` lines: all of it, or up to a character, at a blank when the
/// last line has one.
fn shown(text: []const u8) usize {
    var lines: usize = 1;
    var cols: usize = 0;
    var gap: ?usize = null;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    var at: usize = 0;
    while (it.nextCodepointSlice()) |c| : (at = it.i) {
        const ends = c[0] == '\n';
        if (ends or cols == COLS) {
            if (lines == LINES_MAX) return if (ends) at else gap orelse at;
            lines += 1;
            cols = 0;
            gap = null;
        }
        if (ends) continue;
        cols += 1;
        assert(cols <= COLS);
        if (c[0] == ' ') gap = at;
    }
    return text.len;
}

test "a message's first nine lines: whole characters, at a blank, and short ones whole" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 0), shown(""));
    try t.expectEqual(@as(usize, 11), shown("size the M5"));
    const nine = "1\n2\n3\n4\n5\n6\n7\n8\n9";
    try t.expectEqual(nine.len, shown(nine));
    try t.expectEqual(nine.len, shown(nine ++ "\nc\nd"));
    const full: [COLS * LINES_MAX][2]u8 = @splat("é".*);
    const long: []const u8 = std.mem.sliceAsBytes(&full);
    try t.expectEqual(long.len, shown(long));
    const more: [COLS * LINES_MAX + 9][2]u8 = @splat("é".*);
    try t.expectEqual(long.len, shown(std.mem.sliceAsBytes(&more)));
    const said: [100][5]u8 = @splat("word ".*);
    const words: []const u8 = std.mem.sliceAsBytes(&said);
    const n = shown(words);
    try t.expect(n < COLS * LINES_MAX and n > COLS * LINES_MAX - 8);
    try t.expectEqual(@as(u8, ' '), words[n]);
}
