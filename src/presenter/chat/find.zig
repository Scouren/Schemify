//! Find in the shown conversation (U3): the bar under the head while it is open, with the words
//! looked for, which match is shown and how many there are; the log goes to that row's node
//! (`view/gui/tall.zig` reads the log's `value`). Pure: records out; `matches` is the scan.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const harness = @import("../../entity/harness/harness.zig");
const rec = @import("../editor/contribution.zig").records;
const icons = @import("icons.zig");
const view = @import("chat.zig");
const todo = @import("todo.zig");

const Transcript = harness.transcript.Transcript;

/// What is looked for, the match shown (1-based; 0: none), how many there are, and its row's
/// node in the log.
pub const Look = struct { words: []const u8, at: u32 = 0, all: u32 = 0, node: []const u8 = "" };

/// The find bar, while it is open.
pub fn bar(w: *Writer, in: view.Inputs) Writer.Error!void {
    assert(in.gate == .open);
    const l = in.look orelse return;
    assert(l.at <= l.all);
    const row = "agent.find";
    try view.node(w, row, "panel", "agent.pane", "chat-find-bar");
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

/// The rows of `r` whose words hold `words` (any case; ASCII), oldest first, at most `out.len`:
/// what was said, and a call's tool, target and summary.
pub fn matches(r: *const Transcript, words: []const u8, out: []u32) []u32 {
    assert(out.len > 0);
    if (words.len == 0) return out[0..0];
    var n: usize = 0;
    for (0..r.len()) |k| {
        const i: u32 = @intCast(k);
        if (todo.wrote(r, i)) continue; // it has no line to go to
        const show_of = r.showOf(i);
        const what = if (r.kindOf(i) == .ask) r.askedOf(i).what else "";
        const hay = [_][]const u8{ r.textOf(i), show_of.target, show_of.sum, what };
        for (hay) |h| {
            if (std.ascii.findIgnoreCase(h, words) == null) continue;
            out[n] = i;
            n += 1;
            break;
        }
        if (n == out.len) break;
    }
    return out[0..n];
}
