//! The run spine: a bench and a selection → a `Run` (plan, jobs, results, runner) → prepared and
//! submitted jobs → polled results → the saved run directory with its `bench` sidecar. The CLI
//! submits every job and waits; the editor submits a few per frame (`submitNext`) and polls. The
//! web simulates nothing: its runner is `ResultsOnly`, which fails any job with `DESKTOP_ONLY`.
//!
//! The caller opens every cell the selected configs reach first (spines `elaborateAll`); a
//! cell still closed blocks the run with `cells not open: rows [..]`. Owned by `gpa`; the
//! plan's text lives in the caller's run-lifetime arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../platform/platform.zig");
const run_entity = @import("../../entity/run/run.zig");
const tools = @import("tools.zig");
const prepare = @import("prepare.zig");
const runner = @import("runner.zig");
const kept = @import("kept.zig");
const Source = @import("sources.zig").Source;

const Jobs = run_entity.Jobs;
const Results = run_entity.Results;
const Plan = run_entity.Plan;
const Res = platform.Res;

/// The sidecar beside a run's `results` naming its bench.
pub const BENCH = "bench";

/// The runner a run holds.
pub const Runner = runner.Runner;

/// What `Run.start` takes: the design, the selection (null: no jobs, for an optimizer
/// that pushes its own), the runner's configuration (`dir` set from the digest and `root`).
pub const Start = struct {
    design: prepare.Design,
    select: ?run_entity.Select,
    cfg: tools.Config,
    root: []const u8,
    /// The run is a keeper's (`kept.zig`); null: this process's.
    keep: ?kept.Keep = null,
};

/// One run in flight or finished. Invariant: `next <= jobs.len()`.
pub const Run = struct {
    plan: Plan,
    jobs: Jobs,
    results: Results,
    runner: Runner,
    digest: run_entity.results.Digest,
    /// The next job not yet prepared and submitted.
    next: u32 = 0,
    /// Jobs the last calls finished (cleared by the caller).
    finished: std.ArrayList(u32) = .empty,
    /// Cards every job gets with its analyses (the editor's OP and cross-probe `.save`
    /// lines); "" none.
    extra: []const u8 = "",
    /// Its jobs are all known at the start (an optimizer's are not).
    whole: bool = true,

    /// Reads the plan, expands the selection, gates and hashes the design for the chosen
    /// simulator and creates the results and the runner; jobs are not prepared yet. The
    /// refusal text: `bench: PlanError { … }`, `cells not open: rows [..]`, `run blocked: …`.
    pub fn start(ctx: *const platform.Context, a: Allocator, s: Start) !Res(Run) {
        const gpa = ctx.gpa;
        const in = s.design;
        const bench = in.project.doc(in.top).?;
        var perr: run_entity.PlanError = .{};
        const plan = run_entity.plan.read(a, bench, &perr) catch |e| switch (e) {
            error.Plan => return .{ .err = try planText(a, perr) },
            else => |x| return x,
        };
        var jobs = Jobs.init(gpa);
        errdefer jobs.deinit(gpa);
        if (s.select) |sel| run_entity.jobs.expand(gpa, a, &plan, sel, &jobs, &perr) catch |e|
            switch (e) {
                error.Plan => {
                    jobs.deinit(gpa);
                    return .{ .err = try planText(a, perr) };
                },
                else => |x| return x,
            };
        const dialect = prepare.emitDialect(s.cfg.sim);
        const digest = switch (try prepare.design(gpa, a, in, &jobs, dialect)) {
            .ok => |d| d,
            .blocked => |b| {
                jobs.deinit(gpa);
                return .{ .err = switch (b) {
                    .needs_open => |rows| try std.fmt.allocPrint(
                        a,
                        "cells not open: rows {s}",
                        .{try prepare.rowsDebug(a, rows)},
                    ),
                    .violations => |v| try std.fmt.allocPrint(
                        a,
                        "run blocked: {s}",
                        .{try std.mem.join(a, "; ", v)},
                    ),
                } };
            },
        };
        var results = try Results.init(gpa, &plan, digest);
        errdefer results.deinit(gpa);
        const cfg = if (s.keep == null)
            try s.cfg.forRoot(a, s.root, &digest)
        else if (s.keep.?.only)
            s.cfg
        else
            try s.cfg.forRoot(a, s.root, &try kept.place(a, &digest, &s.cfg));
        assert(cfg.dir.len > 0);
        var r: Run = .{
            .whole = s.select != null,
            .plan = plan,
            .jobs = jobs,
            .results = results,
            .runner = Runner.init(ctx, cfg),
            .digest = digest,
        };
        assert(s.select != null or r.jobs.len() == 0);
        if (s.keep) |k| if (try r.take(a, k)) |why| {
            r.deinit(gpa);
            return .{ .err = why };
        };
        return .{ .ok = r };
    }

    /// Hands the run to a keeper, or takes up the one that has it: the jobs it was asked for are
    /// queued, and `poll` reads what became of them. Why not, or null.
    fn take(r: *Run, a: Allocator, k: kept.Keep) !?[]const u8 {
        const ctx = r.runner.ctx;
        const gpa = ctx.gpa;
        r.runner.kept = switch (try kept.begin(ctx, a, &r.runner.cfg, k, &r.digest, r.jobs.len())) {
            .ok => |c| c,
            .err => |why| return why,
        };
        const c = &r.runner.kept.?;
        var pos: u64 = 0;
        for (try kept.hear(kept.Ask, ctx.io, a, c.dir, kept.QUEUE, &pos)) |w| switch (w) {
            .job => |x| {
                if (x.job >= r.jobs.len() or r.jobs.state.items[x.job] != .pending) continue;
                try r.jobs.setState(gpa, x.job, .queued);
                c.open += 1;
            },
            .end => c.ended = true,
            .cancel, .stop => {}, // the journal says what became of them
        };
        return null;
    }

    /// Kills the runner's children and frees the tables.
    pub fn deinit(r: *Run, gpa: Allocator) void {
        assert(r.next <= r.jobs.len());
        r.runner.deinit();
        r.results.deinit(gpa);
        r.jobs.deinit(gpa);
        r.finished.deinit(gpa);
        r.* = undefined;
    }

    /// Prepares and submits at most `max` jobs from `next`; a job that cannot be netlisted
    /// fails and lands in `finished`. Returns how many jobs were handled.
    pub fn submitNext(r: *Run, gpa: Allocator, in: prepare.Design, max: u32) !u32 {
        assert(r.next <= r.jobs.len());
        const first = r.next;
        var next = r.next;
        defer r.next = next;
        var d = in;
        d.extra = r.extra;
        const sim = r.runner.cfg.sim;
        // Bounded by `max` and the job table.
        while (next < r.jobs.len() and next - first < max) {
            const j = next;
            next += 1;
            if (r.jobs.state.items[j] != .pending) continue; // cancelled before prepared
            var scratch: std.heap.ArenaAllocator = .init(gpa);
            defer scratch.deinit();
            const t: prepare.Tables = .{ .jobs = &r.jobs, .results = &r.results };
            const p = (try prepare.prepare(gpa, &scratch, d, t, j, sim)) orelse {
                try r.finished.append(gpa, j);
                continue;
            };
            defer gpa.free(p.deck);
            try r.runner.submit(&r.jobs, &r.results, j, p.deck, p.sources);
            // The runner could not write the job's directory.
            if (r.jobs.state.items[j] == .failed) try r.finished.append(gpa, j);
        }
        assert(next - first <= max);
        if (r.whole and next == r.jobs.len()) if (r.runner.kept) |*c| try c.end();
        return next - first;
    }

    /// The window goes: every job not handed over yet is, and a kept run goes on without it.
    pub fn leave(r: *Run, gpa: Allocator, in: prepare.Design) !void {
        const c = &(r.runner.kept orelse return);
        _ = try r.submitNext(gpa, in, r.jobs.len());
        try c.end();
    }

    /// Advances the runner without blocking, appending finished jobs to `finished`.
    pub fn poll(r: *Run) !void {
        assert(r.next <= r.jobs.len());
        const before = r.finished.items.len;
        try r.runner.poll(&r.plan, &r.jobs, &r.results, &r.finished);
        assert(r.finished.items.len >= before);
    }

    /// Whether every job is submitted and none is queued or running.
    pub fn idle(r: *const Run) bool {
        assert(r.next <= r.jobs.len());
        return r.next >= r.jobs.len() and !r.runner.busy();
    }

    /// Cancels every queued and running job and every job not yet submitted.
    pub fn cancel(r: *Run, gpa: Allocator) !void {
        assert(r.next <= r.jobs.len());
        try r.runner.cancelAll(&r.jobs);
        for (r.next..r.jobs.len()) |j| _ = try r.jobs.cancelPending(gpa, @intCast(j));
        r.next = r.jobs.len();
        if (r.runner.kept) |*c| try c.end();
        assert(r.next >= r.jobs.len());
    }

    /// Writes the results file and `bench` beside it (`{bench}\n`); the run directory.
    pub fn save(r: *const Run, io: std.Io, a: Allocator, bench: []const u8) !Res([]const u8) {
        assert(bench.len > 0);
        const path = switch (try r.runner.save(a, &r.jobs, &r.results)) {
            .ok => |p| p,
            .err => |e| return .{ .err = e },
        };
        const dir = std.fs.path.dirname(path).?;
        const side = try std.fs.path.join(a, &.{ dir, BENCH });
        const text = try std.fmt.allocPrint(a, "{s}\n", .{bench});
        if (try platform.fs.writeAtomic(io, a, side, text)) |e| return .{ .err = e };
        assert(dir.len > 0);
        return .{ .ok = dir };
    }
};

/// Rust `{:?}` of a `PlanError` behind `bench: `.
fn planText(a: Allocator, e: run_entity.PlanError) Allocator.Error![]const u8 {
    const t = try std.fmt.allocPrint(
        a,
        "bench: PlanError {{ record: {s}, detail: {s} }}",
        .{ try debugStr(a, e.record), try debugStr(a, e.detail) },
    );
    assert(t.len > e.record.len + e.detail.len);
    return t;
}

/// Rust `str` Debug: quoted, `"` `\` and the common control characters escaped.
fn debugStr(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '"');
    for (s) |c| switch (c) {
        '"' => try out.appendSlice(a, "\\\""),
        '\\' => try out.appendSlice(a, "\\\\"),
        '\n' => try out.appendSlice(a, "\\n"),
        '\t' => try out.appendSlice(a, "\\t"),
        '\r' => try out.appendSlice(a, "\\r"),
        else => try out.append(a, c),
    };
    try out.append(a, '"');
    assert(out.items[0] == '"');
    assert(out.items.len >= s.len + 2);
    return out.items;
}
