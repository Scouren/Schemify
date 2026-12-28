//! A long package tool: the call goes to the plugin host's door (`Ports.plugin.start`), the job
//! answers `{task, state: running}` at once and each frame asks the door for the result (`poll`)
//! until it came. The result is the package's data (untrusted, scrubbed by the harness like any
//! reply), so a settled row carries it as the task's text. The plugin process works while the frame
//! goes on; nothing blocks. A cancel settles the row at once and stops the plugin's work
//! (`Ports.plugin.stop`); the job stays until the plugin has answered or died, since it is busy
//! until then.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const ports = @import("ports.zig");
const jobs = @import("jobs.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Tool = toolcenter.Tool;

/// A tool call in flight at the door.
pub const Wait = struct {
    package: u32,
    ticket: u32,
    /// A core row's job (a layout check): its answer is kept and judged before it settles.
    after: ?@import("layout_check.zig").After = null,
};

/// Starts the job of row `t` with the JSON `args`: `{task, state: running}`, or why not.
pub fn start(
    h: *Harness,
    a: Allocator,
    t: *const Tool,
    door: ports.Plugin,
    package: u32,
    args: []const u8,
) Allocator.Error!Reply {
    assert(t.long);
    assert(door.start != null);
    assert(door.poll != null);
    const job = switch (try jobs.open(h, a, t.name, .plugin, std.hash.Wyhash.hash(0, t.name), 0)) {
        .job => |j| j,
        .refused => |r| return r,
    };
    const ticket = switch (try door.start.?(door.ctx, a, package, t.name, args)) {
        .ok => |x| x,
        .err => |e| return jobs.abandon(h, job, a, "{s}: {s}", .{ t.name, e }),
    };
    job.work = .{ .plugin = .{ .package = package, .ticket = ticket } };
    return jobs.begin(h, job, a, t.name, "{}");
}

/// One frame of the job; true once its row is settled and the plugin has answered.
pub fn step(h: *Harness, job: *jobs.Job) Allocator.Error!bool {
    assert(job.work == .plugin);
    assert(job.task != 0);
    const w = job.work.plugin;
    const cancelled = h.tasks.cancelRequested(job.task);
    if (cancelled) if (h.tasks.find(job.task)) |r| if (r.state == .running) {
        const why = "cancelled: its answer, if one still comes, is dropped";
        try h.tasks.finish(h.gpa, job.task, .cancelled, why);
    };
    const door = h.ports.plugin orelse {
        if (!cancelled) try h.tasks.finish(h.gpa, job.task, .failed, "the plugin host is gone");
        return true;
    };
    if (cancelled) if (door.stop) |stop| stop(door.ctx, w.package, w.ticket);
    const a = job.arena.allocator();
    const got = (try door.poll.?(door.ctx, a, w.package, w.ticket)) orelse return false;
    try @import("exec.zig").learnReads(h, a, door, w.package);
    if (cancelled) return true;
    switch (got) {
        .ok => |text| if (w.after) |af|
            try @import("layout_check.zig").finish(h, job, af, text)
        else
            try h.tasks.finish(h.gpa, job.task, .done, text),
        .err => |why| try h.tasks.finish(h.gpa, job.task, .failed, why),
    }
    return true;
}
