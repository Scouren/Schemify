//! Find in the shown conversation (U3): the bar under the head while it is open, with the words
//! looked for, which match is shown and how many there are; the log goes to that match, by its
//! row's node (the log's `value`) and which of the row's it is (the bar's; `view/gui/tall.zig`).
//! Pure: records out; `count` and `at` are the scan.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const harness = @import("../../entity/harness/harness.zig");
const rec = @import("../editor/contribution.zig").records;
const icons = @import("icons.zig");
const view = @import("chat.zig");
const todo = @import("todo.zig");

const Transcript = harness.transcript.Transcript;

/// What is looked for, the match shown (1-based; 0: none), how many there are, its row's node in
/// the log, and which of that row's matches it is.
pub const Look = struct {
    words: []const u8,
    at: u32 = 0,
    all: u32 = 0,
    node: []const u8 = "",
    nth: u32 = 0,
};

/// One match: its row, and which of that row's it is, from 0.
pub const Hit = struct { row: u32, nth: u32 };

/// The find bar, while it is open.
pub fn bar(w: *Writer, in: view.Inputs) Writer.Error!void {
    assert(in.gate == .open);
    const l = in.look orelse return;
    assert(l.at <= l.all);
    const row = "agent.find";
    try view.node(w, row, "panel", "agent.pane", "chat-find-bar");
    var nth: [12]u8 = undefined;
    try rec.attr(w, "value", view.print(&nth, "{d}", .{l.nth}));
    try view.node(w, "agent.find.text", "text_input", row, "chat-find");
    try rec.attr(w, "value", l.words);
    try rec.attr(w, "label", "Find in this chat");
    try rec.attr(w, "input", "agent.pick"); // its keys press the buttons (`view/gui/field.zig`)
    var buf: [32]u8 = undefined;
    const said = if (l.words.len == 0)
        ""
    else if (l.all == 0)
        "none"
    else
        view.print(&buf, "{d} of {d}", .{ l.at, l.all });
    try view.label(w, "agent.find.count", row, "chat-step-metric", said);
    for ([_][4][]const u8{
        .{ "agent.find.prev", "Previous (Enter)", icons.ICON_CARET_UP, "agent.toggle.find_prev" },
        .{ "agent.find.next", "Next (Shift+Enter)", icons.ICON_CARET, "agent.toggle.find_next" },
        .{ "agent.find.close", "Close (Esc)", icons.ICON_BAD, "agent.toggle.find" },
    }) |b| {
        try view.node(w, b[0], "button", row, "chat-icon-sm");
        try rec.attr(w, "label", b[1]);
        try rec.attr(w, "icon", b[2]);
        try rec.attr(w, "tooltip", b[1]);
        try rec.attr(w, "command", b[3]);
    }
}

/// The log's row to go to.
pub fn show(w: *Writer, l: Look) Writer.Error!void {
    assert(l.node.len == 0 or l.at > 0);
    if (l.node.len > 0) try rec.attr(w, "value", l.node);
}

/// The matches of `words` in `r` (any case; ASCII).
pub fn count(r: *const Transcript, words: []const u8) u32 {
    var n: u32 = 0;
    for (0..r.len()) |i| n += inRow(r, @intCast(i), words);
    return n;
}

/// The match `back` of them before the newest; null past the oldest.
pub fn at(r: *const Transcript, words: []const u8, back: u32) ?Hit {
    var left = back;
    var i = r.len();
    while (i > 0) : (i -= 1) {
        const row: u32 = @intCast(i - 1);
        const n = inRow(r, row, words);
        if (left < n) return .{ .row = row, .nth = n - 1 - left };
        left -= n;
    }
    return null;
}

/// How often `words` are in what was said in row `i`; a call's tool, target and summary, or an
/// ask's words, are one match.
// ponytail: counted in the text as it was written, so words in a link's address count and are not
// seen; the count of the drawn blocks (`view/gui/prose.zig`) fixes that.
fn inRow(r: *const Transcript, i: u32, words: []const u8) u32 {
    if (words.len == 0 or todo.wrote(r, i)) return 0; // that one has no line to go to
    const kind = r.kindOf(i);
    const text = r.textOf(i);
    if (kind == .user or kind == .text) {
        var n: u32 = 0;
        var from: usize = 0;
        while (std.ascii.findIgnoreCasePos(text, from, words)) |k| : (from = k + words.len) n += 1;
        return n;
    }
    const show_of = r.showOf(i);
    const what = if (kind == .ask) r.askedOf(i).what else "";
    for ([_][]const u8{ text, show_of.target, show_of.sum, what }) |hay| {
        if (std.ascii.findIgnoreCase(hay, words) != null) return 1;
    }
    return 0;
}
