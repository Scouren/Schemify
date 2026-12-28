//! What the original design was never run through (`original_not_run` of a settled run): the first
//! run after a design changed says which of the bench's corners and Monte Carlo records no run of
//! the design before it was at, so a baseline that was asked for and skipped is seen, by the agent
//! and by the person. Data, said once a bench and session: nothing is refused. The runs are this
//! session's (its tasks), the designs their records' digests.
// ponytail: a design changed and accepted before its first run leaves no digest to compare with:
// nothing is said. Keep the digest of the first read when that is not enough.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const run_entity = @import("../../../entity/run/run.zig");
const call_mod = @import("call.zig");
const jobs = @import("jobs.zig");
const recompute = @import("recompute/recompute.zig");
const reply = @import("reply.zig");
const run_record = @import("run_record.zig");
const runs = @import("recompute/runs.zig");
const Harness = call_mod.Harness;
const Out = std.ArrayList(u8);

/// `,"original_not_run"` of settled run `s`, when it is the first of a changed design and the
/// design before it has a gap; a staged design that nothing was run before has every gap.
pub fn settled(
    h: *const Harness,
    rc: *const recompute.Rc,
    s: *const jobs.Sim,
    out: *Out,
) Allocator.Error!void {
    const a = rc.a;
    const plan = &s.run.plan;
    assert(s.id > 0);
    var first: ?[16]u8 = null;
    var sampled = false;
    var ran: std.ArrayList([]const u8) = .empty;
    for (try runs.runDirs(rc, s.rel)) |dir| {
        const abs = try std.fs.path.join(a, &.{ rc.h.ports.root, dir });
        const r = try run_record.read(rc.io, a, abs) orelse continue;
        // A staged design's original is the saved one, whichever session ran it.
        const saved = s.request.view == .staged and r.view == .saved and
            !try runs.isStale(rc, s.rel, dir);
        if (r.id >= s.id or !(saved or try ofSession(h, a, r.id))) continue;
        if (std.mem.eql(u8, &r.digest, &s.request.digest)) return; // not the first of its design
        if (first) |d| if (!std.mem.eql(u8, &d, &r.digest)) return; // said at the first change
        first = r.digest;
        const table = try runs.reported(rc, dir) orelse continue;
        try ran.ensureUnusedCapacity(a, table.len());
        for (0..table.len()) |k| {
            const j: u32 = @intCast(k);
            if (table.sample.items[j] != run_entity.limits.NO_SAMPLE) sampled = true;
            if (table.cornerOf(j) orelse plan.default_corner) |c| ran.appendAssumeCapacity(c);
        }
    }
    if (first == null) {
        if (s.request.view != .staged) return;
        // A cell that is not on disk is a new design: it has no original.
        for (s.opened.extra) |x| if (!platform.fs.exists(rc.io, x.path)) return;
    }
    var gaps: Out = .empty;
    for (plan.corners) |c| {
        for (ran.items) |x| {
            if (std.mem.eql(u8, x, c.name)) break;
        } else try gaps.print(a, ", corner {s}", .{c.name});
    }
    if (!sampled) for (plan.montecarlos) |m| try gaps.print(a, ", montecarlo {s}", .{m.name});
    if (first == null and gaps.items.len == 0) try gaps.appendSlice(a, ", any run");
    if (gaps.items.len == 0) return;
    const line = try std.mem.concat(a, u8, &.{ "before this change: ", gaps.items[2..] });
    try reply.field(a, out, "original_not_run", line);
}

/// Whether run `id` was started by a task of this session.
fn ofSession(h: *const Harness, a: Allocator, id: u32) Allocator.Error!bool {
    const head = try std.fmt.allocPrint(a, "{{\"run\":\"r{d}\",", .{id});
    for (h.tasks.rows.items) |*r| {
        if (r.state == .done and std.mem.startsWith(u8, r.out, head)) return true;
    }
    return false;
}
