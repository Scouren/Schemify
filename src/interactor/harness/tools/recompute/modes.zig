//! The mode recomputes over a bench's newest run (hierarchy, G1f): the parent-model against
//! children-diagram gap per output, and the `chk_` assertions with their mode coverage, from the
//! re-measured raw files (`runs`).
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const run_entity = @import("../../../../entity/run/run.zig");
const recompute = @import("recompute.zig");
const runs = @import("runs.zig");
const reply = @import("../reply.zig");
const Rc = recompute.Rc;
const Why = recompute.Why;
const Obj = reply.Obj;
const Arr = reply.Arr;
const Outcome = recompute.Outcome;
const Jobs = run_entity.Jobs;

/// The parent-model / children-diagram gap the hierarchy gate allows.
const EQUIV_RTOL: f64 = 0.05;
/// A `chk_` node is a pass while it stays at or above this (the checker's logic 1 is 1 V).
const CHK_HIGH: f64 = 0.5;

/// `recompute.equivalence`: per bench, the largest relative gap of every output between the
/// configs of jobs that are otherwise the same (corner, sample, assignments): within 5 %.
pub fn equivalence(rc: *const Rc) !Outcome {
    const a = rc.a;
    var why: Why = .{};
    var rows: Arr = .{ .a = a };
    for (rc.benches) |b| {
        const run = try runs.runOrWhy(rc, b, &why) orelse continue;
        try run.audit(rc, b, &why);
        var groups: std.StringArrayHashMapUnmanaged(std.ArrayList(u32)) = .empty;
        for (0..run.jobs.len()) |k| {
            const j: u32 = @intCast(k);
            if (!run.ok(j)) continue;
            const g = try groups.getOrPut(a, try std.fmt.allocPrint(a, "{s}|{d}", .{
                try key(a, &run.jobs, j), run.sample(j),
            }));
            if (!g.found_existing) g.value_ptr.* = .empty;
            try g.value_ptr.append(a, j);
        }
        var configs: std.StringHashMapUnmanaged(void) = .empty;
        for (0..run.jobs.len()) |k| try configs.put(
            a,
            run.jobs.configOf(@intCast(k)) orelse "\x00",
            {},
        );
        if (configs.count() < 2) {
            try why.open(
                a,
                "{s}: one config only: run the parent's model and its children's diagram",
                .{b},
            );
            continue;
        }
        for (run.plan.outputs, 0..) |out, o| {
            var gap: ?f64 = null;
            var lacking: ?u32 = null;
            for (groups.values()) |js| {
                var lo = std.math.inf(f64);
                var hi = -std.math.inf(f64);
                var with: std.StringHashMapUnmanaged(void) = .empty;
                for (js.items) |j| if (run.now.valueOf(j, @intCast(o))) |x| {
                    lo = @min(lo, x);
                    hi = @max(hi, x);
                    try with.put(a, run.jobs.configOf(j) orelse "\x00", {});
                };
                if (with.count() < configs.count()) lacking = js.items[0];
                if (with.count() < 2) continue;
                assert(lo <= hi);
                gap = @max(gap orelse 0, (hi - lo) / @max(@max(@abs(hi), @abs(lo)), 1e-30));
            }
            // A value some config does not give is no comparison, never a gap of 0.
            const no_value = "{s}: {s} has no value in some config at corner {s}: run every " ++
                "config, and fix the output where it gives none";
            if (lacking) |j| try why.open(a, no_value, .{
                b, out.name, run.jobs.cornerOf(j) orelse "default",
            });
            const differs = "{s}: {s} differs by {d:.1} % between the configs (5 % allowed)";
            if (gap) |g| if (g > EQUIV_RTOL) try why.fail(a, differs, .{ b, out.name, g * 100 });
            const none = gap == null and lacking == null;
            if (none) try why.open(a, "{s}: {s}: no finished job", .{ b, out.name });
            var ob = try Obj.begin(a);
            try ob.str("bench", b);
            try ob.str("output", out.name);
            try ob.num("gap", gap);
            try rows.push(try ob.end());
        }
    }
    if (rows.n == 0 and why.lines.items.len == 0) try why.open(
        a,
        "no bench of the block has a saved run",
        .{},
    );
    // Never a silent pass: no rows means a reason was given.
    assert(rows.n > 0 or why.lines.items.len > 0);
    var o = try Obj.begin(a);
    try o.raw("outputs", try rows.end());
    return rc.outcome("recompute.equivalence", &why, try o.end());
}

/// `recompute.assertions`: every `chk_` vector of every job's raw file stays at logic 1, and
/// every mode the bench defines ran (each corner × sweep point of the bench, done).
pub fn assertions(rc: *const Rc) !Outcome {
    const a = rc.a;
    var why: Why = .{};
    var checks: u32 = 0;
    var failed: u32 = 0;
    var modes_n: u32 = 0;
    for (rc.benches) |b| {
        const run = try runs.runOrWhy(rc, b, &why) orelse continue;
        try run.audit(rc, b, &why);
        for (0..run.jobs.len()) |k| {
            const j: u32 = @intCast(k);
            if (!run.ok(j)) continue;
            const plots = try runs.rawOf(rc, run.dir, j) orelse continue;
            for (plots) |*p| for (p.vars[1..], 1..) |v, vi| {
                if (std.ascii.findIgnoreCase(v.name, "chk_") == null) continue;
                checks += 1;
                var low = std.math.inf(f64);
                for (p.col(vi)) |x| low = @min(low, x);
                if (low < CHK_HIGH) {
                    failed += 1;
                    try why.fail(a, "{s}: job {d}: {s} fell to {d:.3}", .{ b, j, v.name, low });
                }
            };
        }
        var corners: std.ArrayList([]const u8) = .empty;
        for (run.plan.corners) |c| try corners.append(a, c.name);
        var sweeps: std.ArrayList([]const u8) = .empty;
        for (run.plan.sweeps) |s| try sweeps.append(a, s.name);
        var want = Jobs.init(a);
        var perr: run_entity.PlanError = .{};
        const sel: run_entity.Select = .{ .corners = corners.items, .sweeps = sweeps.items };
        run_entity.jobs.expand(a, a, &run.plan, sel, &want, &perr) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Plan => {
                try why.fail(a, "{s}: its corners and sweeps do not expand", .{b});
                continue;
            },
        };
        var ran: std.StringHashMapUnmanaged(void) = .empty;
        for (0..run.jobs.len()) |k| {
            const j: u32 = @intCast(k);
            if (run.ok(j)) try ran.put(a, try key(a, &run.jobs, j), {});
        }
        for (0..want.len()) |k| {
            modes_n += 1;
            const m = try key(a, &want, @intCast(k));
            if (!ran.contains(m)) try why.fail(a, "{s}: mode never exercised: {s}", .{ b, m });
        }
    }
    if (checks == 0) try why.fail(
        a,
        "no chk_ assertion in any raw file of the block's benches",
        .{},
    );
    assert(failed <= checks);
    var o = try Obj.begin(a);
    try o.num("checks", @floatFromInt(checks));
    try o.num("failed", @floatFromInt(failed));
    try o.num("modes", @floatFromInt(modes_n));
    return rc.outcome("recompute.assertions", &why, try o.end());
}

/// A job's mode: its corner and its assignments, sorted.
fn key(a: Allocator, jobs: *const Jobs, j: u32) ![]const u8 {
    var sets: std.ArrayList([]const u8) = .empty;
    const r = jobs.assignRange(j);
    for (r[0]..r[1]) |i| {
        const x = jobs.assignment(@intCast(i));
        try sets.append(a, try std.fmt.allocPrint(a, "{s}={s}", .{ x.name, x.value }));
    }
    std.mem.sort([]const u8, sets.items, {}, struct {
        fn lt(_: void, p: []const u8, q: []const u8) bool {
            return std.mem.order(u8, p, q) == .lt;
        }
    }.lt);
    return std.fmt.allocPrint(a, "corner={s} {s}", .{
        jobs.cornerOf(j) orelse "default",
        try std.mem.join(a, " ", sets.items),
    });
}
