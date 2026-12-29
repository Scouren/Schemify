//! One transcript row as UI records: the assistant's prose, notes, and an answered ask (the
//! question and what became of it), and what a tool call is: its tool, its words, what it is about.
//! The person's message is `said.zig`'s, the tool calls' rows `calls.zig`'s, the cards
//! `cards.zig`'s. Pure: rows in, records out.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const harness = @import("../../entity/harness/harness.zig");
const chat = @import("../../entity/chat/port.zig");
const rec = @import("../editor/contribution.zig").records;
const toolcenter = @import("../../entity/toolcenter/toolcenter.zig");
const view = @import("chat.zig");
const calls = @import("calls.zig");
const icons = @import("icons.zig");

const Transcript = harness.transcript.Transcript;

/// What a call does, running and done: its row's words (`ui verb` in `tools.records`), a
/// plugin's tool or a command the plain ones.
pub fn verb(tool: []const u8) [2][]const u8 {
    assert(tool.len < 1 << 16);
    const t = toolcenter.table.find(tool) orelse return toolcenter.row.PLAIN_VERBS;
    assert(t.verbs[0].len > 0);
    return t.verbs;
}

/// A call as its row shows it: the tool (a deferred tool is called through `tools.call`: the
/// one it names), its arguments as JSON and its result (null while there is none).
pub const Called = struct { tool: []const u8, args: []const u8, result: ?[]const u8 };

/// The call of step row `i`.
pub fn called(r: *const Transcript, i: u32) Called {
    assert(r.kindOf(i) == .step);
    const args = r.argsOf(i);
    var out: Called = .{ .tool = r.textOf(i), .args = args, .result = r.resultOf(i) };
    const open = "{\"name\":\"";
    const mid = "\",\"args\":";
    if (!std.mem.eql(u8, out.tool, "tools.call") or !std.mem.startsWith(u8, args, open)) return out;
    const at = std.mem.indexOf(u8, args, mid) orelse return out;
    if (at < open.len or args[args.len - 1] != '}') return out;
    out.tool = args[open.len..at];
    out.args = args[at + mid.len .. args.len - 1];
    return out;
}

/// What a call is about: the argument its row names (`ui target`), else the first of those that
/// usually name a thing; "" when none does.
// ponytail: finds the key anywhere in the compact JSON, so a nested `path` counts; it is a
// label, the opened call shows every argument.
pub fn target(tool: ?*const toolcenter.Tool, args: []const u8) []const u8 {
    const keys = [_][]const u8{
        "thread", "path", "cell",    "bench", "block", "device", "task",
        "lib",    "gate", "command", "query", "name",  "url",
    };
    const own = if (tool) |t| t.ui.target else "";
    if (own.len > 0) if (argument(args, own)) |v| return v;
    for (keys) |k| if (argument(args, k)) |v| return v;
    return "";
}

/// The text argument `key`, up to its first escape; null when there is none.
fn argument(args: []const u8, key: []const u8) ?[]const u8 {
    assert(key.len > 0);
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, args, from, key)) |at| {
        from = at + key.len;
        const before = at > 0 and args[at - 1] == '"';
        if (!before or !std.mem.startsWith(u8, args[from..], "\":\"")) continue;
        const v = args[from + 3 ..];
        return v[0 .. std.mem.indexOfAny(u8, v, "\"\\") orelse continue];
    }
    return null;
}

/// Bytes of a call's target drawn.
const TARGET_MAX = 160;

/// `s`, cut, without its hidden characters: while a call runs its target is the model's text as
/// it came.
pub fn visible(buf: *[TARGET_MAX]u8, s: []const u8) []const u8 {
    const plain = for (s) |c| {
        if (c < ' ' or c >= 0x7f) break false;
    } else true;
    if (plain) return s[0..@min(s.len, buf.len)];
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch break;
        if (i + len > s.len or n + len > buf.len) break;
        const c = std.unicode.utf8Decode(s[i..][0..len]) catch break;
        if (c != '\n' and c != '\t' and !harness.transcript.hidden(c)) {
            @memcpy(buf[n..][0..len], s[i..][0..len]);
            n += len;
        }
        i += len;
    }
    assert(n <= buf.len);
    return buf[0..n];
}

/// The oldest ask row of `r` that waits; null when none does.
pub fn waiting(r: *const Transcript) ?u32 {
    for (r.rows.items(.kind), r.rows.items(.state), 0..) |k, s, i| {
        if (k == .ask and s == .running) return @intCast(i);
    }
    return null;
}

/// A note row: what went wrong in red, a longer text to read as an answer's, and what the app says
/// of itself dim.
fn note(w: *Writer, r: *const Transcript, i: u32, id: []const u8) !void {
    assert(r.kindOf(i) == .note);
    const text = r.textOf(i);
    const style: []const u8 = if (r.rows.items(.state)[i] == .failed)
        "chat-note-bad"
    else if (std.mem.indexOfScalar(u8, text, '\n') != null) "chat-text" else "chat-note";
    try view.node(w, id, "prose", "agent.log", style);
    try rec.attr(w, "value", text);
}

/// What a turn that waits for the person is doing.
pub const WAITS = "Waiting for your answer";

/// What a running turn is doing, for the log's last line.
pub fn doing(r: *const Transcript) []const u8 {
    var i = r.len();
    while (i > 0) : (i -= 1) {
        const running = r.rows.items(.state)[i - 1] == .running;
        switch (r.kindOf(i - 1)) {
            .ask => if (running) return WAITS,
            .step => if (running) {
                const tool = called(r, i - 1).tool;
                return if (runs(tool)) "Running…" else "Working…";
            },
            .text => if (running) return "Writing…",
            .user, .note => return "Thinking…",
        }
    }
    return "Thinking…";
}

/// Whether `tool` starts something that runs (a simulation, a check, a script, a plugin).
fn runs(tool: []const u8) bool {
    const t = toolcenter.table.find(tool) orelse return true;
    return t.runs == .job or t.effect == .exec;
}

/// Row `i` of `r` under `agent.log`; `at` is the walk over the rows, in order.
pub fn row(
    w: *Writer,
    in: view.Inputs,
    r: *const Transcript,
    i: u32,
    at: *calls.Walk,
) Writer.Error!void {
    assert(in.gate != .off);
    assert(i < r.len());
    if (r.kindOf(i) == .step) return calls.step(w, in, r, i, at);
    at.* = .{};
    var id_buf: [32]u8 = undefined;
    const id = view.print(&id_buf, "agent.r{d}", .{i});
    const text = r.textOf(i);
    const state = r.rows.items(.state)[i];
    switch (r.kindOf(i)) {
        .user => try @import("said.zig").row(w, in, r, i),
        .text => {
            if (text.len == 0) return;
            try view.node(w, id, "prose", "agent.log", "chat-text");
            try rec.attr(w, "command", "agent.pick"); // a click on a link: its address
            // A streaming text is a value (`set`), so a delta composes no tree.
            if (state == .running) return value(w, id, "value", text);
            try rec.attr(w, "value", text);
        },
        .note => try note(w, r, i, id),
        .step => unreachable, // `calls.zig`
        .ask => try asked(w, in, r, i, id),
    }
}

/// Ask row `i`, once it is answered: what became of it and what it was for, in a line that opens to
/// the whole call. While it waits the question is the pinned card's alone (`ask.zig`).
fn asked(
    w: *Writer,
    in: view.Inputs,
    r: *const Transcript,
    i: u32,
    id: []const u8,
) Writer.Error!void {
    assert(r.kindOf(i) == .ask);
    const x = r.askedOf(i);
    const said: []const u8 = switch (r.rows.items(.state)[i]) {
        .ok => if (std.mem.eql(u8, x.how, view.AUTO))
            "Allowed automatically"
        else if (std.mem.eql(u8, x.how, view.KEPT)) "Allowed for this chat" else "Allowed",
        .failed => "Denied",
        .running => if (in.busy) return else "Not answered",
    };
    var buf: [48]u8 = undefined;
    if (x.tool.len == 0 or i >= chat.pane.OPEN_MAX) { // of an older file: its question
        const text = r.textOf(i);
        try view.node(w, id, "label", "agent.log", "chat-thought-line");
        try w.print("  label \"{s}: ", .{said});
        try rec.escape(w, std.mem.sliceTo(text, '\n'));
        try w.writeAll("\"\n");
        return rec.attr(w, "tooltip", text);
    }
    const open = in.open.isSet(i);
    try view.node(w, id, "panel", "agent.log", "chat-step");
    try rec.attr(w, "command", view.print(&buf, "agent.toggle.{d}", .{i}));
    try view.label(w, view.print(&buf, "{s}.verb", .{id}), id, "chat-step-verb", said);
    try view.label(w, view.print(&buf, "{s}.tool", .{id}), id, "chat-step-verb", x.tool);
    const json = x.what.len > 0 and x.what[0] == '{';
    const about = if (json) target(null, x.what) else std.mem.sliceTo(x.what, '\n');
    try view.label(w, view.print(&buf, "{s}.name", .{id}), id, "chat-step-name", about);
    if (x.what.len == 0) return;
    try view.node(w, view.print(&buf, "{s}.arrow", .{id}), "label", id, "chat-chev");
    try rec.attr(w, "icon", if (open) icons.ICON_OPEN else icons.ICON_SHUT);
    if (!open) return;
    var box_buf: [48]u8 = undefined;
    const box = view.print(&box_buf, "{s}.detail", .{id});
    try view.node(w, box, "panel", "agent.log", "chat-detail");
    try code(w, view.print(&buf, "{s}.whole", .{id}), box, x.what);
}

/// How long before `now` (ms) `then` was, as a list or a message says it, in `buf`.
pub fn ago(buf: *[16]u8, now: u64, then: u64) []const u8 {
    const min = (now -| then) / 60_000;
    if (min < 1) return "now";
    if (min < 60) return view.print(buf, "{d}m", .{min});
    if (min < 24 * 60) return view.print(buf, "{d}h", .{min / 60});
    const days = min / (24 * 60);
    assert(days > 0); // a u64 of ms is at most 13 digits of weeks and a letter
    return if (days < 7) view.print(buf, "{d}d", .{days}) else view.print(buf, "{d}w", .{days / 7});
}

/// Row `i`'s Copy button in `parent`: its whole text, as it was written.
pub fn copy(w: *Writer, parent: []const u8, i: u32) Writer.Error!void {
    var buf: [40]u8 = undefined;
    const id = view.print(&buf, "agent.copy.{d}", .{i});
    try view.node(w, id, "button", parent, "chat-icon-sm");
    try rec.attr(w, "label", "Copy");
    try rec.attr(w, "icon", icons.ICON_COPY);
    try rec.attr(w, "tooltip", "Copy this message");
    try rec.attr(w, "command", id);
}

/// Sets `prop` of node `id`, declared before, as a value of it (`set`): when only such values
/// changed the editor patches the composed tree in place.
pub fn value(w: *Writer, id: []const u8, prop: []const u8, text: []const u8) Writer.Error!void {
    assert(id.len > 0);
    assert(w.end == 0 or w.buffer[w.end - 1] == '\n');
    try w.print("set {s} {s} ", .{ id, prop });
    try rec.quote(w, text);
    try w.writeByte('\n');
}

/// Bytes of an input or a result drawn; the rest is said, not drawn.
const CODE_MAX = 4096 + 64; // a result's own cut (`lines.DETAIL_MAX`) and its note fit

/// A code block of `text`, JSON laid out one member a line.
pub fn code(w: *Writer, id: []const u8, parent: []const u8, text: []const u8) Writer.Error!void {
    try view.node(w, id, "prose", parent, "chat-detail-code");
    try w.writeAll("  value \"~~~\\n");
    const all = std.mem.trim(u8, text, " \n");
    var n = @min(all.len, CODE_MAX);
    while (n < all.len and n > 0 and all[n] & 0xc0 == 0x80) n -= 1; // at a character
    const body = all[0..n];
    try laid(w, body);
    if (n < all.len) try w.print("\\n… {d} more bytes", .{all.len - n});
    try w.writeAll("\\n~~~\"\n");
}

/// `text` inside a `~~~` fence: JSON laid out one member a line, else its lines.
pub fn laid(w: *Writer, text: []const u8) Writer.Error!void {
    const json = text.len > 0 and (text[0] == '{' or text[0] == '[');
    return if (json) pretty(w, text) else fenced(w, text);
}

/// `text` inside a `~~~` fence: a line that would end it is moved off the line's start.
pub fn fenced(w: *Writer, text: []const u8) Writer.Error!void {
    var it = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (it.next()) |l| {
        if (!first) try w.writeAll("\\n");
        first = false;
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, l, " \t"), "~~~")) try w.writeAll("· ");
        try rec.escape(w, l);
    }
}

/// Compact JSON `text` laid out, two spaces a level, strings' newlines as lines. Cut or
/// malformed JSON is laid out as far as it goes.
fn pretty(w: *Writer, text: []const u8) Writer.Error!void {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '"' => {
            var end = i + 1;
            while (end < text.len and text[end] != '"') end += if (text[end] == '\\') 2 else 1;
            end = @min(end + 1, text.len);
            var s = text[i..end];
            while (std.mem.indexOf(u8, s, "\\n")) |nl| {
                try rec.escape(w, s[0..nl]);
                try newLine(w, depth + 1);
                s = s[nl + 2 ..];
            }
            try rec.escape(w, s);
            i = end - 1;
        },
        '{', '[' => |c| {
            try w.writeByte(c);
            const empty = i + 1 < text.len and (text[i + 1] == '}' or text[i + 1] == ']');
            if (empty) continue;
            depth += 1;
            try newLine(w, depth);
        },
        '}', ']' => |c| {
            const empty = i > 0 and (text[i - 1] == '{' or text[i - 1] == '[');
            if (!empty) {
                depth -|= 1;
                try newLine(w, depth);
            }
            try w.writeByte(c);
        },
        ',' => {
            try w.writeByte(',');
            try newLine(w, depth);
        },
        ':' => try w.writeAll(": "),
        else => try rec.escape(w, text[i .. i + 1]),
    };
}

fn newLine(w: *Writer, depth: usize) Writer.Error!void {
    try w.writeAll("\\n");
    for (0..@min(depth, 16)) |_| try w.writeAll("  ");
}

test "how long ago, as a list says it" {
    const t = std.testing;
    var buf: [16]u8 = undefined;
    const min = 60_000;
    for ([_]struct { u64, u64, []const u8 }{
        .{ 0, 99, "now" },           .{ min - 1, 0, "now" },   .{ 5 * min, 0, "5m" },
        .{ 180 * min + 5, 0, "3h" }, .{ 1440 * min, 0, "1d" }, .{ 10_080 * min, 0, "1w" },
    }) |x| try t.expectEqualStrings(x[2], ago(&buf, x[0], x[1]));
}
