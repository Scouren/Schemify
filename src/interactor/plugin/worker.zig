//! Worker events (`Plugins.setWorker`): a plugin's instance, its event and a copy of the snapshots
//! in -> a thread that runs the event and leaves the outcome and output for the next `deliver`. One
//! thread touches an instance at a time: the caller does not use the instance or its context while
//! the job runs (`busy`). ponytail: one OS thread per worker event; a long-lived thread per plugin
//! fed by a bounded queue if a profile shows hundreds of worker events per frame.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../abi/abi.zig");
const engine = @import("engine.zig");
const imports = @import("imports.zig");
const runtime = @import("runtime.zig");

/// Whether the rejections an event causes go back to its plugin as `Event.rejected`.
pub const Echo = enum { rejections, silent };

/// One event running on its own thread.
pub const Job = struct {
    gpa: Allocator,
    thread: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
    instance: engine.Instance,
    ctx: *imports.Context,
    fuel: u64,
    event: []u8,
    echo: Echo,
    snapshots: abi.Snapshots,
    result: runtime.RunError!void = {},
    output: std.ArrayList(u8) = .empty,

    /// Whether the thread finished (its result may be taken in).
    pub fn finished(job: *const Job) bool {
        assert(job.fuel > 0);
        return job.done.load(.acquire);
    }

    /// Waits for the thread.
    pub fn join(job: *Job) void {
        assert(job.event.len > 0);
        job.thread.join();
        assert(job.done.load(.acquire));
    }

    /// Frees the job (after `join`).
    pub fn destroy(job: *Job) void {
        assert(job.done.load(.acquire));
        assert(!job.ctx.live);
        const gpa = job.gpa;
        gpa.free(job.event);
        job.snapshots.deinit(gpa);
        job.output.deinit(gpa);
        gpa.destroy(job);
    }
};

/// What a job runs: one event of one plugin.
pub const Spec = struct {
    instance: engine.Instance,
    ctx: *imports.Context,
    fuel: u64,
    event: []const u8,
    echo: Echo,
};

/// Starts `spec.event` on a new thread over `instance`, which reads its own copy of `snapshots`
/// and may fill `room` through its imports. Asserts the context is idle.
pub fn spawn(
    gpa: Allocator,
    spec: Spec,
    snapshots: *const abi.Snapshots,
    room: imports.Room,
) (Allocator.Error || std.Thread.SpawnError)!*Job {
    const ctx = spec.ctx;
    assert(spec.fuel > 0);
    assert(!ctx.live);
    assert(ctx.staged.isEmpty());
    const job = try gpa.create(Job);
    errdefer gpa.destroy(job);
    const copy = try gpa.dupe(u8, spec.event);
    errdefer gpa.free(copy);
    var snap = try snapshots.clone(gpa);
    errdefer snap.deinit(gpa);
    job.* = .{
        .gpa = gpa,
        .instance = spec.instance,
        .ctx = ctx,
        .fuel = spec.fuel,
        .event = copy,
        .echo = spec.echo,
        .snapshots = snap,
    };
    ctx.snapshots = &job.snapshots;
    ctx.live = true;
    ctx.room = room;
    errdefer {
        ctx.live = false;
        ctx.snapshots = null;
    }
    job.thread = try std.Thread.spawn(.{}, run, .{job});
    return job;
}

fn run(job: *Job) void {
    assert(job.ctx.live);
    job.result = runtime.runEvent(job.gpa, job.instance, job.ctx, job.event, job.fuel, &job.output);
    job.ctx.live = false;
    job.ctx.snapshots = null;
    job.done.store(true, .release);
}
