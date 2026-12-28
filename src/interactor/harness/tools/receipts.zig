//! Durable receipts of launched work (the skeleton's journal rule: "effects are journaled before
//! admission, receipts reconciled before retry"): each long job and each child writes
//! `start t<id> <tool> <args>` to the project's receipts file before its effect begins, and
//! `settle t<id> <state>` once its row settles. After a crash the next harness over the project
//! finds every start with no settle and reconciles it (`reconcile`): a failed task row saying the
//! work was interrupted and where its output may be. Launched work is never lost silently and never
//! retried blind; the model or the person decides to run it again.
//!
//! The file is appended line by line (no fsync: an app crash keeps written lines; power
//! loss may drop the last ones) and rewritten empty once reconciled.
// ponytail: one file a project, rewritten whole on reconcile; a framed journal
// when receipts need more than start and settle.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const Harness = call_mod.Harness;

/// Project-relative.
pub const FILE = ".schemify/tools/tasks/receipts.log";
/// Bytes of receipts read when reconciling.
const READ_MAX: usize = 1 << 20;
/// Interrupted jobs one reconcile reports (the rest are counted).
const REPORTED_MAX = 16;

/// Writes the intent to start task `id` (`tool` with JSON `args`); before the effect.
pub fn started(h: *Harness, id: u32, tool: []const u8, args: []const u8) Allocator.Error!void {
    return writeStart(h, 't', id, tool, args);
}

/// Writes that task `id` settled as `state` (done, failed, cancelled, refused, stopped).
pub fn settled(h: *Harness, id: u32, state: []const u8) Allocator.Error!void {
    return writeSettle(h, 't', id, state);
}

/// Whether a call of row `t` leaves a durable call record: the effects that reach outside the
/// design. A long row is a job and keeps its own task receipt; `tools.call` runs its target through
/// `call` again, which records that.
pub fn recorded(t: *const toolcenter.Tool) bool {
    if (t.long or std.mem.eql(u8, t.name, "tools.call")) return false;
    return switch (t.effect) {
        .install, .leaves, .exec => true,
        else => false,
    };
}

/// Writes the intent of call `id` (`c<id>`, apart from the jobs' `t<id>`) before its effect.
pub fn callStarted(h: *Harness, id: u32, tool: []const u8, args: []const u8) Allocator.Error!void {
    return writeStart(h, 'c', id, tool, args);
}

/// Writes that call `id` returned (`done` or `failed`).
pub fn callSettled(h: *Harness, id: u32, state: []const u8) Allocator.Error!void {
    return writeSettle(h, 'c', id, state);
}

/// The `start` line of id `<prefix><id>`: a job's `t` or a call's `c`.
fn writeStart(
    h: *Harness,
    prefix: u8,
    id: u32,
    tool: []const u8,
    args: []const u8,
) Allocator.Error!void {
    assert(tool.len > 0);
    var buf: std.heap.ArenaAllocator = .init(h.gpa);
    defer buf.deinit();
    const a = buf.allocator();
    const one = try std.mem.replaceOwned(u8, a, args, "\n", " ");
    const line = try std.fmt.allocPrint(a, "start {c}{d} {s} {s}\n", .{ prefix, id, tool, one });
    try write(h, a, line);
}

/// The `settle` line of id `<prefix><id>`.
fn writeSettle(h: *Harness, prefix: u8, id: u32, state: []const u8) Allocator.Error!void {
    assert(state.len > 0);
    var buf: std.heap.ArenaAllocator = .init(h.gpa);
    defer buf.deinit();
    const a = buf.allocator();
    try write(h, a, try std.fmt.allocPrint(a, "settle {c}{d} {s}\n", .{ prefix, id, state }));
}

fn write(h: *Harness, a: Allocator, line: []const u8) Allocator.Error!void {
    const ctx = h.ports.ctx orelse return;
    const path = try std.fs.path.join(a, &.{ h.ports.root, FILE });
    // A receipt that does not write leaves the work unrecorded, never undone: the row
    // still runs and settles; the next reconcile just cannot see it.
    _ = try platform.fs.append(ctx.io, a, path, line);
}

/// Once per harness: every started job of an earlier process with no settle becomes a
/// failed task row naming what it was; the file is then emptied.
pub fn reconcile(h: *Harness) Allocator.Error!void {
    if (h.reconciled) return;
    const ctx = h.ports.ctx orelse return;
    assert(h.ports.root.len > 0);
    h.reconciled = true;
    var buf: std.heap.ArenaAllocator = .init(h.gpa);
    defer buf.deinit();
    const a = buf.allocator();
    const path = try std.fs.path.join(a, &.{ h.ports.root, FILE });
    const text = switch (try platform.fs.read(ctx.io, a, path)) {
        .ok => |b| b[0..@min(b.len, READ_MAX)],
        .err => return,
    };
    var open: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    // Bounded by the file's lines (READ_MAX bytes).
    while (it.next()) |line| {
        var w = std.mem.tokenizeScalar(u8, line, ' ');
        const verb = w.next() orelse continue;
        const id = w.next() orelse continue;
        // A line a crash cut short names no tool: nothing to report.
        if (std.mem.eql(u8, verb, "start") and w.next() != null) try open.append(a, line);
        if (!std.mem.eql(u8, verb, "settle")) continue;
        for (open.items, 0..) |o, i| if (std.mem.eql(u8, idOf(o), id)) {
            _ = open.swapRemove(i);
            break;
        };
    }
    for (open.items[0..@min(open.items.len, REPORTED_MAX)]) |line| {
        const tool = toolOf(line);
        const row = try h.tasks.start(h.gpa, staticName(tool)) orelse break;
        const at = @min(line.len, std.mem.indexOf(u8, line, tool).? + tool.len + 1);
        const why = try std.fmt.allocPrint(a, "interrupted: the app stopped while {s} ({s} " ++
            "before the restart) ran; nothing was retried. Its saved output, if any, is under " ++
            ".schemify (results.read for a run); run it again if it is still needed. " ++
            "It was: {s}", .{ tool, idOf(line), line[at..] });
        try h.tasks.finish(h.gpa, row, .failed, why);
    }
    _ = try platform.fs.writeAtomic(ctx.io, a, path, "");
    assert(h.reconciled);
}

fn idOf(line: []const u8) []const u8 {
    var w = std.mem.tokenizeScalar(u8, line, ' ');
    _ = w.next();
    return w.next() orelse "";
}

fn toolOf(line: []const u8) []const u8 {
    var w = std.mem.tokenizeScalar(u8, line, ' ');
    _ = w.next();
    _ = w.next();
    return w.next() orelse "?";
}

/// The task table keeps a static tool name: the row's, else a generic word.
fn staticName(tool: []const u8) []const u8 {
    if (toolcenter.table.lookup(tool)) |t| return t.name;
    return "task";
}
