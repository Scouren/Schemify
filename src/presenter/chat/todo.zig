//! The agent's plan: the items of a turn's newest `todo.write` call, read from its row's arguments
//! (compact JSON the harness wrote), as the chip "1/5 steps" of the turn's line and the card it
//! opens; in the running turn the card is the log's last thing. Pure.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const harness = @import("../../entity/harness/harness.zig");
const chat = @import("../../entity/chat/port.zig");
const rec = @import("../editor/contribution.zig").records;
const view = @import("chat.zig");
const icons = @import("icons.zig");
const rows = @import("rows.zig");

const Transcript = harness.transcript.Transcript;

/// Items drawn at once: from the first one not done.
const SHOWN_MAX = 8;
const HEAD = "{\"items\":[";

/// One item: `raw` is the JSON string's body, its mark (`x`, `>` or a blank) taken off.
const Item = struct { mark: u8, raw: []const u8 };

/// Reads the items of a `todo.write` call's arguments, in order; stops at what is malformed.
const Items = struct {
    rest: []const u8,

    fn init(args: []const u8) Items {
        return .{ .rest = if (std.mem.startsWith(u8, args, HEAD)) args[HEAD.len..] else "" };
    }

    fn next(it: *Items) ?Item {
        if (it.rest.len == 0 or it.rest[0] != '"') return null;
        var end: usize = 1;
        while (end < it.rest.len and it.rest[end] != '"') end += if (it.rest[end] == '\\') 2 else 1;
        if (end >= it.rest.len) return null;
        const text = it.rest[1..end];
        it.rest = std.mem.trimStart(u8, it.rest[end + 1 ..], ",");
        assert(end > 0);
        if (text.len < 4 or text[0] != '[' or text[2] != ']') return .{ .mark = ' ', .raw = text };
        return .{ .mark = text[1], .raw = std.mem.trimStart(u8, text[3..], " ") };
    }
};

/// How many items there are, and how many are done.
const Count = struct { done: u32 = 0, all: u32 = 0 };

fn count(args: []const u8) Count {
    var n: Count = .{};
    var it: Items = .init(args);
    while (it.next()) |x| : (n.all += 1) n.done += @intFromBool(isDone(x));
    assert(n.done <= n.all);
    return n;
}

fn isDone(x: Item) bool {
    return x.mark == 'x' or x.mark == 'X';
}

/// "1/5 steps" with how much of a ring that is, in the line `row` of the turn that begins at row
/// `turn`; a click opens the plan's card (`open`: it is).
pub fn chip(w: *Writer, args: []const u8, row: []const u8, turn: u32, open: bool) !void {
    const n = count(args);
    assert(turn < chat.pane.OPEN_MAX);
    if (n.all == 0) return;
    var id_buf: [32]u8 = undefined;
    const id = view.print(&id_buf, "agent.p{d}", .{turn});
    try view.node(w, id, "panel", row, "chat-chip-steps");
    var buf: [48]u8 = undefined;
    const bit = chat.pane.PLAN + turn;
    try rec.attr(w, "command", view.print(&buf, "agent.toggle.{d}", .{bit}));
    try rec.attr(w, "tooltip", if (open) "Fold the plan" else "Show the plan");
    try view.node(w, view.print(&buf, "{s}.ring", .{id}), "label", id, "chat-ring");
    // To the nearest eighth, but some once a step is done and whole only once all are.
    const near = (n.done * 16 + n.all) / (2 * n.all);
    const some = std.math.clamp(near, 1, 7);
    const part = if (n.done == 0) 0 else if (n.done == n.all) 8 else some;
    try rec.attr(w, "icon", icons.ICON_RING[part]);
    var said: [40]u8 = undefined;
    const text = view.print(&said, "{d}/{d} steps", .{ n.done, n.all });
    const words = view.print(&buf, "{s}.text", .{id});
    try view.label(w, words, id, if (open) "chat-turn-on" else "chat-turn-text", text);
}

/// The plan's card in the log, of the turn that begins at row `turn`; `runs`: it is the running
/// one, where the current item is at work, not paused.
// tidy: allow-fn(bool-parameters) one fact of the turn
pub fn card(w: *Writer, args: []const u8, turn: u32, runs: bool) Writer.Error!void {
    const all = count(args).all;
    if (all == 0) return;
    var first: u32 = 0; // not done
    var it: Items = .init(args);
    while (it.next()) |x| : (first += 1) if (!isDone(x)) break;
    const from = @min(first, all -| SHOWN_MAX);
    assert(from < all);
    var id_buf: [32]u8 = undefined;
    const id = view.print(&id_buf, "agent.p{d}.list", .{turn});
    try view.node(w, id, "panel", "agent.log", "chat-plan");
    it = .init(args);
    for (0..from) |_| _ = it.next();
    var buf: [64]u8 = undefined;
    for (from..@min(all, from + SHOWN_MAX)) |k| {
        const x = it.next() orelse break;
        var row_buf: [48]u8 = undefined;
        const row = view.print(&row_buf, "{s}.i{d}", .{ id, k });
        try view.node(w, row, "panel", id, "chat-plan-row");
        const icon = switch (x.mark) {
            'x', 'X' => icons.ICON_CHECK_CIRCLE,
            '>' => if (runs) icons.ICON_BUSY else icons.ICON_PAUSE,
            else => icons.ICON_CIRCLE,
        };
        const style = if (isDone(x)) "chat-plan-done" else "chat-plan-on";
        const mark = if (isDone(x)) "chat-ring" else "chat-chev";
        try view.node(w, view.print(&buf, "{s}.mark", .{row}), "label", row, mark);
        try rec.attr(w, "icon", icon);
        try say(w, view.print(&buf, "{s}.text", .{row}), row, style, x.raw);
    }
    if (all <= SHOWN_MAX) return;
    var said: [32]u8 = undefined;
    const more = view.print(&said, "and {d} more", .{all - SHOWN_MAX});
    try view.label(w, view.print(&buf, "{s}.more", .{id}), id, "chat-plan-done", more);
}

/// A label saying JSON string body `raw`: its escapes undone, a newline as a blank.
fn say(w: *Writer, id: []const u8, parent: []const u8, style: []const u8, raw: []const u8) !void {
    try view.node(w, id, "label", parent, style);
    try w.writeAll("  label \"");
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] != '\\' or i + 1 == raw.len) {
            try rec.escape(w, raw[i..][0..1]);
            continue;
        }
        i += 1;
        switch (raw[i]) {
            'n', 't', 'r', 'b', 'f' => try w.writeByte(' '),
            // A `\u` the writer uses only for control characters.
            'u' => {
                try w.writeByte(' ');
                i = @min(i + 4, raw.len - 1);
            },
            else => try rec.escape(w, raw[i..][0..1]),
        }
    }
    try w.writeAll("\"\n");
    assert(w.buffer[w.end - 1] == '\n');
}

/// Whether call `i` of `r` wrote a plan: it is the card, not a line among the calls.
pub fn wrote(r: *const Transcript, i: u32) bool {
    if (r.kindOf(i) != .step or r.rows.items(.state)[i] == .failed) return false;
    if (!std.mem.startsWith(u8, r.textOf(i), "to")) return false; // `todo.write`, `tools.call`
    return std.mem.eql(u8, rows.called(r, i).tool, "todo.write");
}

/// The arguments of the newest plan among rows `from..end` of `r`; null when there is none.
pub fn newest(r: *const Transcript, from: u32, end: u32) ?[]const u8 {
    assert(from <= end);
    assert(end <= r.len());
    var i = end;
    while (i > from) : (i -= 1) if (wrote(r, i - 1)) return rows.called(r, i - 1).args;
    return null;
}

test "items read in order, escapes and malformed lists included" {
    const t = std.testing;
    var it: Items = .init("{\"items\":[\"[x] a \\\"q\\\"\",\"[>] b\",\"[ ] c\",\"plain\"]}");
    const first = it.next().?;
    try t.expectEqual(@as(u8, 'x'), first.mark);
    try t.expectEqualStrings("a \\\"q\\\"", first.raw);
    try t.expectEqual(@as(u8, '>'), it.next().?.mark);
    try t.expectEqualStrings("c", it.next().?.raw);
    try t.expectEqualStrings("plain", it.next().?.raw);
    try t.expect(it.next() == null);
    for ([_][]const u8{ "", "{}", HEAD, HEAD ++ "\"", HEAD ++ "\"a\\", HEAD ++ "1]}" }) |bad| {
        var b: Items = .init(bad);
        try t.expect(b.next() == null);
    }
}
