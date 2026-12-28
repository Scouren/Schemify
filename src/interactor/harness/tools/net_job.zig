//! The job of a web call (`web.fetch`): the call answers `{task, state: running}` at once, a worker
//! thread does the blocking transfer (curl), and each frame `step` looks at the worker's flag; the
//! settled row carries the reply JSON (done) or the refusal text (failed). A cancel waits for the
//! worker (bounded by the transfer's own timeouts) and drops its answer: a transfer cannot be
//! stopped midway.
//!
//! Memory: the request strings are copies in the job's arena; the worker keeps its own arena
//! (thread-safe page allocator) and writes only `out`, read after `done`.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const jobs = @import("jobs.zig");
const net = @import("net.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Tool = toolcenter.Tool;

/// What a call asks the worker to do.
pub const Req = union(enum) {
    fetch: struct { url: []const u8, offset: i64 },
};

/// A web call in flight: its request, its worker and the worker's answer.
pub const Wait = struct {
    req: Req,
    ctx: *const platform.Context,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    out: net.Res = .{ .err = "" },
    // tidy: allow(global-allocator-in-library) the worker's own arena: thread-safe, freed whole
    worker: std.heap.ArenaAllocator = .init(std.heap.page_allocator),

    /// Waits for the worker (once) and frees its arena.
    pub fn join(w: *Wait) void {
        if (w.thread) |th| th.join();
        w.thread = null;
        w.worker.deinit();
        w.worker = .init(std.heap.page_allocator);
    }
};

/// Starts the job of row `t` for `req` (strings borrowed): `{task, state: running}`, or why not.
pub fn start(h: *Harness, a: Allocator, t: *const Tool, req: Req) Allocator.Error!Reply {
    assert(h.ports.ctx != null);
    const job = switch (try jobs.open(h, a, t.name, .net, h.tasks.next, 0)) {
        .job => |j| j,
        .refused => |r| return r,
    };
    const own = job.arena.allocator();
    job.work = .{ .net = .{ .req = try copy(own, req), .ctx = h.ports.ctx.? } };
    const w = &job.work.net;
    w.thread = std.Thread.spawn(.{}, work, .{w}) catch |e| {
        return jobs.abandon(h, job, a, "{s}: cannot start a worker ({t})", .{ t.name, e });
    };
    return jobs.begin(h, job, a, t.name, "{}");
}

/// One frame of the job; true once its row is settled.
pub fn step(h: *Harness, job: *jobs.Job) Allocator.Error!bool {
    assert(job.work == .net);
    assert(job.task != 0);
    const w = &job.work.net;
    if (!w.done.load(.acquire)) return false;
    const out = w.out;
    if (h.tasks.cancelRequested(job.task)) {
        try h.tasks.finish(h.gpa, job.task, .cancelled, "cancelled: the web answer was dropped");
    } else switch (out) {
        .ok => |text| try h.tasks.finish(h.gpa, job.task, .done, text),
        .err => |why| try h.tasks.finish(h.gpa, job.task, .failed, why),
    }
    return true; // `jobs.free` joins the worker and frees its arena
}

/// The worker: one blocking transfer, then the flag.
fn work(w: *Wait) void {
    const a = w.worker.allocator();
    w.out = switch (w.req) {
        .fetch => |f| net.fetchText(w.ctx, a, f.url, f.offset),
    } catch .{ .err = "out of memory" };
    w.done.store(true, .release);
}

fn copy(a: Allocator, r: Req) Allocator.Error!Req {
    return switch (r) {
        .fetch => |f| .{ .fetch = .{ .url = try a.dupe(u8, f.url), .offset = f.offset } },
    };
}
