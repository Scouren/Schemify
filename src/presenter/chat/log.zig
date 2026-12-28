//! The log's turns as UI records, written again only from the first row that changed: `Log` keeps
//! what was written last. The running turn's rows stand on their own, so a delta of it costs its
//! row; a settled turn is written whole (`turn.zig`: it folds, and what follows it is its foot).
//! The records are those of a log written whole (the test's oracle).
//! A failed allocation of the kept copy is the writer's failure.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const harness = @import("../../entity/harness/harness.zig");
const view = @import("chat.zig");
const rows_mod = @import("rows.zig");
const cards = @import("cards.zig");
const Walk = @import("calls.zig").Walk;
const turn = @import("turn.zig");

const Transcript = harness.transcript.Transcript;

/// The log's rows as they were written last: a present writes again only from the first row
/// that changed, so a streamed delta costs its row, not the transcript.
pub const Log = struct {
    gpa: Allocator,
    text: std.ArrayList(u8) = .empty,
    /// Where each row's records begin in `text`; `ends[n]`: the end.
    ends: [harness.transcript.ROWS_MAX + 2]u32 = undefined,
    n: u32 = 0,
    rows: ?*const Transcript = null,
    epoch: u32 = 0,
    key: u64 = 0,
    /// The wall clock's minute: a message says how many ago it was.
    minute: i64 = 0,
    busy: bool = false,
    /// Where the running turn began (`n`: none ran), and what else did: the newest turn's foot
    /// says so.
    live: u32 = 0,
    going: u32 = 0,

    /// Frees the kept records.
    pub fn deinit(l: *Log) void {
        l.text.deinit(l.gpa);
        l.* = undefined;
    }

    /// The rows of `r` whose records in `text` still hold.
    fn kept(l: *const Log, in: view.Inputs, r: *const Transcript) u32 {
        const same = l.rows == r and l.key == in.key and l.busy == in.busy and
            l.minute == @divFloor(in.now_ms, 60_000) and l.going == view.going(in);
        if (!same or r.epoch < l.epoch or r.len() < l.n) return 0;
        var i = @min(r.changedSince(l.epoch), l.n, r.len());
        // A running call's time moves with the clock, not with its row.
        const State = harness.transcript.State;
        if (std.mem.indexOfScalar(State, r.rows.items(.state), .running)) |k| i = @min(i, k);
        const live = turn.live(r, in.busy);
        if (live != l.live or i <= live) {
            // Settled, or settled by what came: from the start of the turn before the change.
            i = @min(i, l.live, live);
            return if (i == 0) 0 else turn.Turn.of(r, in.busy, i - 1).from;
        }
        // Calls are drawn by their whole run.
        i -= 1;
        while (i > live and r.kindOf(i) == .step) i -= 1;
        assert(i <= l.n);
        return i;
    }
};

/// Whether something in the log counts time (a running call, a retry): the pane is presented
/// again each second.
pub fn ticking(r: *const Transcript) bool {
    const s = r.rows.slice();
    for (s.items(.state), s.items(.kind), s.items(.start_ms)) |state, kind, start| {
        if (state != .running) continue;
        if (kind == .note or (kind == .step and start > 0)) return true;
    }
    return false;
}

/// The rows of the log from the first that changed, and the cards between them. Those behind the
/// last row of a running turn are the caller's.
pub fn rows(w: *Writer, in: view.Inputs, r: *const Transcript) Writer.Error!void {
    const n = r.len();
    assert(n < @typeInfo(@FieldType(Log, "ends")).array.len);
    const from = if (in.log) |l| l.kept(in, r) else 0;
    if (in.log) |l| if (from > 0) try w.writeAll(l.text.items[0..l.ends[from]]);
    const start = w.end;
    const base = if (in.log) |l| (if (from > 0) l.ends[from] else 0) else 0;
    var at: Walk = .{};
    var i = from;
    while (i < n) {
        const t: turn.Turn = .of(r, in.busy, i);
        // What stands before a turn's first row is the turn's before it.
        if (i == 0) try cards.before(w, in, 0);
        if (t.folds()) {
            assert(i == t.from);
            if (in.log) |l| @memset(l.ends[i..t.end], @intCast(base + w.end - start));
            try turn.draw(w, in, r, t);
        } else for (i..t.end) |k| {
            const j: u32 = @intCast(k);
            if (in.log) |l| l.ends[j] = @intCast(base + w.end - start);
            if (j > t.from) try cards.before(w, in, j);
            try rows_mod.row(w, in, r, j, &at);
        }
        if (t.settled) try turn.foot(w, in, r, t);
        i = t.end;
    }
    const l = in.log orelse return;
    // What was written stands whole in the writer's buffer (`records` writes to memory).
    l.text.shrinkRetainingCapacity(base);
    l.text.appendSlice(l.gpa, w.buffer[start..w.end]) catch return error.WriteFailed;
    l.ends[n] = @intCast(l.text.items.len);
    l.n = n;
    l.rows = r;
    l.epoch = r.epoch;
    l.key = in.key;
    l.minute = @divFloor(in.now_ms, 60_000);
    l.busy = in.busy;
    l.live = turn.live(r, in.busy);
    l.going = view.going(in);
}
