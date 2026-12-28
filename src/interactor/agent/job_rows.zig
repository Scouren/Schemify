//! The tool rows whose call started a job: such a row runs until its
//! task ends and takes the task's outcome, its end time and its answer. What the model was
//! answered (`{task, state: running}`) does not change. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const entity = @import("../../entity/harness/harness.zig");
const call_mod = @import("../harness/tools/call.zig");
const Conversation = @import("thread.zig").Thread;
const projection = @import("show.zig");
const errors = @import("../harness/tools/errors.zig");
const toolcenter = @import("../../entity/toolcenter/toolcenter.zig");

/// Detail bytes of a result shown under its step row.
const DETAIL_MAX = 4096;
const RESULT = "\n\nresult: ";
/// A job's answer longer than this is not shown: its scrub would hold the frame up.
const SCRUB_MAX = 256 << 10;
const TOO_LONG = "(result too long to show)";

/// The task a call started and that still runs: `next` is `Tasks.next` before the call. 0: none.
pub fn started(h: *call_mod.Harness, next: u32) u32 {
    assert(h.tasks.next >= next);
    if (h.tasks.next == next) return 0;
    const t = h.tasks.find(h.tasks.next - 1) orelse return 0;
    return if (t.state == .running) t.id else 0;
}

/// Row `row` runs until `task` ends.
pub fn follow(c: *Conversation, row: u32, task: u32) Allocator.Error!void {
    assert(task != 0);
    assert(row < c.rows.len());
    try c.job_rows.append(c.gpa, row);
    c.rows.rows.items(.task)[row] = task;
}

/// Settles the rows whose task ended. Costs nothing while no job runs.
pub fn settle(c: *Conversation) Allocator.Error!void {
    var i: usize = 0;
    // Each pass drops a row of the list or steps past it.
    while (i < c.job_rows.items.len) {
        const row = c.job_rows.items[i];
        const t = c.h.tasks.find(c.rows.rows.items(.task)[row]);
        if (t) |x| if (x.state == .running) {
            i += 1;
            continue;
        };
        _ = c.job_rows.swapRemove(i);
        // A row of the table gone before it was read has no outcome to show.
        const state: entity.tasks.State = if (t) |x| x.state else .failed;
        c.rows.rows.items(.cancelled)[row] = state == .cancelled;
        try end(c, row, state == .done, if (t) |x| x.out else "interrupted");
    }
}

/// Ends step row `row`: its outcome, when, and `content` as the result it shows.
pub fn end(c: *Conversation, row: u32, ok: bool, content: []const u8) Allocator.Error!void {
    try show(c, row, content);
    if (!ok) try failed(c, row, content);
    try c.rows.patch(c.gpa, row, if (ok) .ok else .failed, null, null);
    c.rows.rows.items(.end_ms)[row] = wallMs(c);
}

/// What failed row `row` shows beside its line: what it was about and the kind of error, which
/// the door decided for a call and the text says for a job.
fn failed(c: *Conversation, row: u32, content: []const u8) Allocator.Error!void {
    assert(c.rows.kindOf(row) == .step);
    const id = c.rows.rows.items(.task)[row];
    const tool = if (c.h.tasks.find(id)) |x| x.tool else "";
    const t = call_mod.rowOf(c.h, tool);
    const said = errors.classify(if (t) |*x| x else null, content);
    const class = if (id != 0) said else c.h.class;
    var buf: [toolcenter.row.SUM_MAX + 64]u8 = undefined;
    const was = c.rows.showOf(row).target;
    const about = if (was.len <= toolcenter.row.SUM_MAX) was else "";
    // tidy: allow(swallowed-error) a target and the longest class name fit
    const text = std.fmt.bufPrint(&buf, "{s}\n{s}\n", .{ about, name(class) }) catch unreachable;
    try c.rows.setShow(c.gpa, row, text);
}

/// Error class `c` as the person reads it.
fn name(c: errors.Class) []const u8 {
    return switch (c) {
        .ok => "failed",
        .bad_args => "wrong arguments",
        .not_found => "not found",
        .stale => "out of date",
        .environment => "not set up here",
        .timeout => "timed out",
        .provider => "the plugin failed",
        .internal => "a fault of the app",
        else => @tagName(c), // a word already: denied, refused, busy
    };
}

/// Puts `answer`, cut at `DETAIL_MAX` and scrubbed, where row `row` shows its result.
pub fn show(c: *Conversation, row: u32, answer: []const u8) Allocator.Error!void {
    assert(c.rows.kindOf(row) == .step);
    var a: std.heap.ArenaAllocator = .init(c.gpa);
    defer a.deinit();
    // A task's answer comes from its job, not through the door that scrubs kit text out.
    // Whole or not at all: cut JSON is not scrubbed inside its strings.
    const job = c.rows.rows.items(.task)[row] != 0;
    const big = job and answer.len > SCRUB_MAX;
    const kits = if (job and !big) c.h.kits else null;
    const content = if (big) TOO_LONG else if (kits) |k|
        try k.scrubJson(a.allocator(), answer)
    else
        answer;
    var n = @min(content.len, DETAIL_MAX);
    while (n < content.len and n > 0 and content[n] & 0xc0 == 0x80) n -= 1; // at a character
    const said = content[0..n];
    const old = c.rows.detailOf(row);
    const args = old[0 .. std.mem.indexOf(u8, old, RESULT) orelse old.len];
    var detail: std.ArrayList(u8) = .empty;
    try detail.print(a.allocator(), "{s}" ++ RESULT ++ "{s}", .{ args, said });
    if (n < content.len) try detail.print(a.allocator(), "\n… {d} more bytes", .{content.len - n});
    try c.rows.patch(c.gpa, row, null, null, detail.items);
    try projection.row(c, a.allocator(), row, content);
}

/// The wall clock, Unix ms: what a row's times are kept in.
pub fn wallMs(c: *const Conversation) i64 {
    return std.Io.Timestamp.now(c.ctx.io, .real).toMilliseconds();
}
