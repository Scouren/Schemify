//! The turns of the log: a person's message and all that came of it. A settled one with work is
//! its answer: the calls and remarks before it are behind one line, "Worked for 5m", which a click
//! opens. Notes, and the cards that wait for the person, are never behind it. Pure: rows in,
//! records out.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const harness = @import("../../entity/harness/harness.zig");
const chat = @import("../../entity/chat/port.zig");
const rec = @import("../editor/contribution.zig").records;
const view = @import("chat.zig");
const calls = @import("calls.zig");
const cards = @import("cards.zig");
const icons = @import("icons.zig");
const rows = @import("rows.zig");
const todo = @import("todo.zig");

const Transcript = harness.transcript.Transcript;

/// One turn: rows `from..end`, `from` the person's message (or row 0, what came before any).
// tidy: allow-fn(bool-heavy-struct) one value of a walk, never a table
pub const Turn = struct {
    from: u32,
    end: u32,
    said: bool,
    /// It does not run.
    settled: bool,
    /// It made a call.
    work: bool = false,
    /// Where its answer begins, the first text behind its last call (`end`: it has none), and the
    /// answer's last text.
    tail: u32,
    last: ?u32 = null,

    /// The turn row `i` of `r` is in; `busy`: the newest one runs.
    pub fn of(r: *const Transcript, busy: bool, i: u32) Turn {
        assert(i < r.len());
        const kinds = r.rows.items(.kind);
        var from = i;
        while (from > 0 and kinds[from] != .user) from -= 1;
        var end = from + 1;
        while (end < kinds.len and kinds[end] != .user) end += 1;
        var t: Turn = .{
            .from = from,
            .end = end,
            .said = kinds[from] == .user,
            .settled = !busy or end < kinds.len,
            .tail = end,
        };
        for (kinds[from..end], from..) |k, at| switch (k) {
            .step => {
                t.work = true;
                t.tail = end;
                t.last = null;
            },
            .text => {
                t.tail = @min(t.tail, @as(u32, @intCast(at)));
                t.last = @intCast(at);
            },
            .user, .note, .ask => {},
        };
        assert(t.last == null or t.tail <= t.last.?);
        return t;
    }

    /// Whether its work is behind its line.
    pub fn folds(t: Turn) bool {
        return t.said and t.settled and t.work and t.from < chat.pane.OPEN_MAX;
    }

    /// Whether the line hides row `i` of kind `k` while it is shut.
    fn hides(t: Turn, k: harness.transcript.Kind, i: u32) bool {
        return t.folds() and i > t.from and i < t.tail and k != .note;
    }
};

/// Where the rows begin that a delta may change: the running turn's, else none.
pub fn live(r: *const Transcript, busy: bool) u32 {
    if (!busy or r.len() == 0) return r.len();
    return Turn.of(r, true, r.len() - 1).from;
}

/// The turn (its first row) whose line hides row `i` while it is shut; null: none does.
pub fn hiddenIn(r: *const Transcript, busy: bool, i: u32) ?u32 {
    const t: Turn = .of(r, busy, i);
    return if (t.hides(r.kindOf(i), i)) t.from else null;
}

/// Turn `t`, which folds: the message, its line, the plan and the work while they are open, the
/// notes, the answer.
pub fn draw(w: *Writer, in: view.Inputs, r: *const Transcript, t: Turn) Writer.Error!void {
    assert(t.folds());
    assert(t.end <= r.len());
    var at: calls.Walk = .{};
    try rows.row(w, in, r, t.from, &at);
    const plan = todo.newest(r, t.from, t.end);
    try head(w, in, r, t, plan);
    if (plan) |args| if (in.open.isSet(chat.pane.PLAN + t.from)) {
        try todo.card(w, args, t.from, false);
    };
    const open = in.open.isSet(chat.pane.WORK + t.from);
    for (t.from + 1..t.end) |k| {
        const i: u32 = @intCast(k);
        if (open or !t.hides(r.kindOf(i), i)) try rows.row(w, in, r, i, &at);
    }
}

/// "Worked for 5m", what failed behind it, its chevron, and how far the plan came.
fn head(w: *Writer, in: view.Inputs, r: *const Transcript, t: Turn, plan: ?[]const u8) !void {
    var id_buf: [32]u8 = undefined;
    const id = view.print(&id_buf, "agent.w{d}", .{t.from});
    var buf: [48]u8 = undefined;
    const open = in.open.isSet(chat.pane.WORK + t.from);
    try view.node(w, id, "panel", "agent.log", "chat-turn");
    const bit = chat.pane.WORK + t.from;
    try rec.attr(w, "command", view.print(&buf, "agent.toggle.{d}", .{bit}));
    var said: [32]u8 = undefined;
    const time = view.print(&buf, "{s}.time", .{id});
    try view.label(w, time, id, "chat-turn-text", worked(&said, spent(r, t)));
    var failed: u32 = 0;
    const s = r.rows.slice();
    const from, const end = .{ t.from, t.end };
    const states, const cancels = .{ s.items(.state)[from..end], s.items(.cancelled)[from..end] };
    for (s.items(.kind)[from..end], states, cancels) |k, state, cancelled| {
        failed += @intFromBool(k == .step and state == .failed and !cancelled);
    }
    if (failed > 0) {
        const n = view.print(&said, "· {d} failed", .{failed});
        try view.label(w, view.print(&buf, "{s}.failed", .{id}), id, "chat-step-bad", n);
    }
    try view.node(w, view.print(&buf, "{s}.arrow", .{id}), "label", id, "chat-chev");
    try rec.attr(w, "icon", if (open) icons.ICON_OPEN else icons.ICON_SHUT);
    if (plan) |args| try todo.chip(w, args, id, t.from, in.open.isSet(chat.pane.PLAN + t.from));
    assert(w.buffer[w.end - 1] == '\n');
}

/// How long turn `t` took, ms: from the message (a subagent's first may not say when: from its
/// first call) to its answer, or to the end of its last call; null when that is not known.
fn spent(r: *const Transcript, t: Turn) ?i64 {
    const s = r.rows.slice();
    const starts = s.items(.start_ms)[t.from..t.end];
    const start = for (starts) |x| {
        if (x > 0) break x;
    } else return null;
    var end: i64 = if (t.last) |l| s.items(.start_ms)[l] else 0;
    if (end == 0) for (s.items(.end_ms)[t.from..t.end]) |x| {
        end = @max(end, x);
    };
    assert(start > 0);
    return if (end < start) null else end - start;
}

/// "Worked for 12s", "… 5m", "… 1h 5m"; "Worked" when it is not known.
fn worked(buf: *[32]u8, ms: ?i64) []const u8 {
    const s: u64 = @intCast(@max(@divFloor(@min(ms orelse return "Worked", 1 << 40), 1000), 1));
    if (s < 60) return view.print(buf, "Worked for {d}s", .{s});
    const min = s / 60;
    if (min < 60) return view.print(buf, "Worked for {d}m", .{min});
    if (min % 60 == 0) return view.print(buf, "Worked for {d}h", .{min / 60});
    return view.print(buf, "Worked for {d}h {d}m", .{ min / 60, min % 60 });
}

/// What ends settled turn `t`: its cards (of one that folds all, else those behind its last row),
/// what still runs when it is the newest, Copy, and how long ago it was answered.
pub fn foot(w: *Writer, in: view.Inputs, r: *const Transcript, t: Turn) Writer.Error!void {
    assert(t.settled);
    assert(t.end > t.from);
    const newest = t.end == r.len();
    const to: u32 = if (newest) std.math.maxInt(u32) else t.end;
    try cards.between(w, in, if (t.folds()) t.from else t.end - 1, to);
    if (newest) try view.running(w, in, "agent.log");
    const i = t.last orelse return;
    var id_buf: [32]u8 = undefined;
    const bar = view.print(&id_buf, "agent.r{d}.bar", .{i});
    try view.node(w, bar, "panel", "agent.log", "chat-answer-bar");
    try rows.copy(w, bar, i);
    var buf: [40]u8 = undefined;
    const time = view.print(&buf, "agent.r{d}.time", .{i});
    try view.node(w, time, "label", bar, "chat-time");
    const at = r.rows.items(.start_ms)[i];
    if (at <= 0 or in.now_ms <= 0) return rec.attr(w, "label", view.NOTICE);
    var ago_buf: [16]u8 = undefined;
    const ago = rows.ago(&ago_buf, @intCast(in.now_ms), @intCast(at));
    const past = if (std.mem.eql(u8, ago, "now")) "" else " ago";
    var said: [64]u8 = undefined;
    // A value: a minute that passes composes no tree.
    const text = view.print(&said, "{s}{s} · " ++ view.NOTICE, .{ ago, past });
    try rows.value(w, time, "label", text);
}

test "how long a turn worked, as its line says it" {
    const t = std.testing;
    var buf: [32]u8 = undefined;
    for ([_]struct { ?i64, []const u8 }{
        .{ null, "Worked" },                .{ 0, "Worked for 1s" },
        .{ 12_900, "Worked for 12s" },      .{ 60_000, "Worked for 1m" },
        .{ 5 * 60_000, "Worked for 5m" },   .{ 3_600_000, "Worked for 1h" },
        .{ 3_900_000, "Worked for 1h 5m" }, .{ std.math.maxInt(i64), "Worked for 305419h 53m" },
    }) |x| try t.expectEqualStrings(x[1], worked(&buf, x[0]));
}

test "a turn's answer is all the text behind its last call" {
    const t = std.testing;
    const gpa = t.allocator;
    var r: Transcript = .{};
    defer r.deinit(gpa);
    for ([_]harness.transcript.Kind{
        .note, .user, .text, .step, .text, .note, .text, .user, .step, .note,
    }) |k| _ = try r.push(gpa, k, .ok, "x", "");
    const first: Turn = .of(&r, false, 0);
    try t.expect(!first.said and first.end == 1 and !first.folds());
    const one: Turn = .of(&r, true, 4);
    try t.expect(one.from == 1 and one.end == 7 and one.settled and one.folds());
    try t.expect(one.tail == 4 and one.last.? == 6);
    try t.expectEqual(@as(?u32, 1), hiddenIn(&r, true, 2));
    for ([_]u32{ 0, 1, 4, 5, 6 }) |i| try t.expectEqual(@as(?u32, null), hiddenIn(&r, true, i));
    const two: Turn = .of(&r, true, 8);
    try t.expect(!two.settled and !two.folds() and two.last == null);
    try t.expectEqual(@as(u32, 7), live(&r, true));
    try t.expectEqual(@as(?u32, null), hiddenIn(&r, true, 8)); // it runs
    try t.expectEqual(@as(?u32, 7), hiddenIn(&r, false, 8));
    try t.expectEqual(@as(?u32, null), hiddenIn(&r, false, 9)); // a note never is
    try t.expectEqual(r.len(), live(&r, false));
}
