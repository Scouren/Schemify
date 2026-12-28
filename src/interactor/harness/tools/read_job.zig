//! A read of the whole project, done over frames: as much of it as a
//! frame has room for runs at the call, and a project that is done by then is answered at once. The
//! rest is a job of the door (`jobs.zig`), a slice a frame, whose call the loop holds as it holds a
//! run's (`agent/lines.zig`), so the model has the answer in the same step. A slice is counted in
//! bytes of design text, not in time: the same project is answered the same way on any machine.
//! The plugin functions a design calls are the frame's, so this is no thread's work.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const jobs = @import("jobs.zig");
const reads_find = @import("reads_find.zig");
const reads_misc = @import("reads_misc.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;

/// Bytes one frame searches: 3 to 5 ms in a release.
pub fn sliceOf(r: Read) usize {
    return switch (r) {
        .find => 32 << 10,
        .files => 512 << 10, // text is only looked through: no cell is parsed
    };
}

/// A search that is not done yet.
pub const Read = union(enum) {
    find: *reads_find.Walk,
    files: *reads_misc.Files,

    fn slice(r: Read, h: *Harness, most: usize) Allocator.Error!bool {
        return switch (r) {
            inline else => |w| w.slice(h, most),
        };
    }

    fn out(r: Read) []const u8 {
        return switch (r) {
            inline else => |w| w.out.items,
        };
    }

    /// Frees it.
    pub fn end(r: Read, gpa: Allocator) void {
        switch (r) {
            inline else => |w| w.end(gpa),
        }
    }
};

/// The answer of search `r` (taken), or the task that has it in a few frames. With no job slot
/// free it is all done now.
pub fn start(h: *Harness, a: Allocator, args: toolcenter.Args, r: Read) Allocator.Error!Reply {
    const name = args.tool.name;
    if (!try r.slice(h, sliceOf(r))) {
        // One object a call: two searches go side by side.
        const job = switch (try jobs.open(h, a, name, .read, h.tasks.next, 0)) {
            .job => |j| j,
            .refused => null,
        };
        if (job) |j| {
            j.work = .{ .read = r };
            return jobs.begin(h, j, a, name, "{}");
        }
        const done = try r.slice(h, std.math.maxInt(usize));
        assert(done);
    }
    defer r.end(h.gpa);
    return .{ .done = try a.dupe(u8, r.out()) };
}

/// One frame of the job; true once its row is settled.
pub fn step(h: *Harness, job: *jobs.Job) Allocator.Error!bool {
    assert(job.work == .read);
    assert(job.task != 0);
    const r = job.work.read;
    if (h.tasks.cancelRequested(job.task)) {
        try h.tasks.finish(h.gpa, job.task, .cancelled, "cancelled");
        return true;
    }
    if (!try r.slice(h, sliceOf(r))) return false;
    try h.tasks.finish(h.gpa, job.task, .done, r.out());
    return true;
}
