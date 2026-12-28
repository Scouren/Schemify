//! The optimizer bound to a bench: an `optimize` record and the run tables in, one candidate's jobs
//! at a time out. Each `step` tells the finished candidate's goal outputs to the `Optimizer` and
//! pushes the next candidate as jobs: `ask → jobs → tell`, no callbacks. `maximin` and `mincost`
//! score through `centering`; `mincost` ends with a fresh-seed verify of the best point. Errors are
//! `PlanError` rows (`error.Plan`) with the texts.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const expr = @import("../expr/expr.zig");
const limits = @import("limits.zig");
const plan_mod = @import("plan.zig");
const jobs_mod = @import("jobs.zig");
const Results = @import("results.zig").Results;
const mc = @import("mc.zig");
const cen = @import("centering.zig");
const optimizer = @import("optimizer.zig");
const clopperPearsonLow = @import("yield.zig").clopperPearsonLow;

const Plan = plan_mod.Plan;
const PlanError = plan_mod.PlanError;
const Fail = plan_mod.Fail;
const Jobs = jobs_mod.Jobs;
const Optimizer = optimizer.Optimizer;
const Objective = optimizer.Objective;
const Score = cen.Score;

/// The fresh-seed verify of a `mincost` run's best point.
pub const Verify = union(enum) {
    /// Not a `mincost` run, or the search still runs.
    none,
    /// The best point's jobs `[start, end)` on fresh seeds, in flight.
    running: [2]u32,
    /// Samples that passed every spec everywhere, samples, the Clopper-Pearson bound.
    done: struct { pass: u32, total: u32, low: f64 },
};

/// What the operating-region check of one finished candidate found. `unchecked`: the bench asks
/// for no operating point, or nothing looked; `unmeasured`: it asks and a device has no data.
pub const Region = struct {
    state: State = .unchecked,
    /// `triode`: how far the worst device is below saturation, V.
    depth: f64 = 0,
    /// The run's own text of why (borrowed).
    why: []const u8 = "",

    pub const State = enum(u8) { unchecked, ok, triode, unmeasured };
};

/// One told candidate against the bench's specs and its region: `slack` is the smallest
/// normalized slack over every spec and job (-inf: one was not measured, +inf: no spec), `spec`
/// the spec it belongs to (`NO_SPEC`: none). `feasible`: every spec is met (`mincost`: the yield
/// bound is) and no device is in triode or unmeasured.
pub const Check = struct {
    slack: f64,
    spec: u16 = NO_SPEC,
    region: Region.State = .unchecked,
    feasible: bool,
    /// What the slack belongs to when it is none of the bench's specs (`Outside`); "" else.
    outside: []const u8 = "",
};
pub const NO_SPEC = std.math.maxInt(u16);

/// What a candidate must meet besides its bench's specs (other benches, an area): the smallest
/// normalized slack of it all, -inf when one was not measured, and whose it is (borrowed).
pub const Outside = struct { slack: f64 = std.math.inf(f64), name: []const u8 = "" };

/// How a caller wants the search; none for a record that a person wrote.
pub const Options = struct {
    /// The vars above 0 are sizes, searched in ratios (`Param.ofSize`).
    sizes: bool = false,
    /// The slack that is enough: the first feasible candidate with it ends the search (null: the
    /// budget does).
    enough: ?f64 = null,
};

/// What `step` works in: the run's `gpa`, scratch `a` (job texts, error text), the plan,
/// the jobs table it appends to and the error slot.
pub const Ctx = struct {
    gpa: Allocator,
    a: Allocator,
    plan: *const Plan,
    jobs: *Jobs,
    err: *PlanError,
};

/// Where one job of a candidate runs; null is the bench default (names borrowed).
const Point = struct { config: ?[]const u8, corner: ?[]const u8 };

/// An optimizer bound to record `name` of a plan and to a run's tables. Each candidate is
/// one job per (config, corner) of the record (config outer), times every Monte Carlo
/// sample for `mincost`. Borrows the plan's names; owned by `gpa`.
pub const OptRun = struct {
    /// Its history (`best`, `eval`) is the run's.
    opt: Optimizer,
    goal_outputs: []const u16,
    points: []const Point,
    /// The jobs `[start, end)` of the candidate in flight.
    pending: ?[2]u32 = null,
    /// First job of each evaluation's candidate (reserved for the budget).
    eval_jobs: std.ArrayList(u32) = .empty,
    score: Score,
    /// `mincost`: the Monte Carlo record every candidate runs (fixed seeds).
    samples: ?plan_mod.MonteCarlo,
    verify: Verify = .none,
    /// The region of the candidate in flight, set by the caller before the `step` that tells it
    /// (`finished`): a device in triode is a constraint of the search, whatever the algorithm.
    region: Region = .{},
    /// What else that candidate must meet, set as `region` is; `maximin` searches for it too.
    outside: Outside = .{},
    enough: ?f64 = null,
    /// Each evaluation's check, parallel to `eval_jobs`.
    checks: std.ArrayList(Check) = .empty,

    /// Builds the optimizer for record `name`: refused with the texts (no such record, unknown
    /// `algo`, `vary` without constant bounds, an unscorable `maximin`/`mincost`, more than
    /// `JOBS_MAX` jobs per candidate). Error texts go to `a`.
    // tidy: allow(too-many-parameters) a record, how to search it and where errors go
    pub fn init(
        gpa: Allocator,
        a: Allocator,
        plan: *const Plan,
        name: []const u8,
        how: Options,
        err: *PlanError,
    ) Fail!OptRun {
        assert(name.len > 0);
        const rec = for (plan.optimizes) |*o| {
            if (std.mem.eql(u8, o.name, name)) break o;
        } else return plan_mod.planErr(a, err, "select", name, try std.fmt.allocPrint(
            a,
            "the bench has no optimize `{s}`",
            .{name},
        ));
        assert(rec.goals.len == rec.weights.len);
        const B = struct {
            fn bad(x: Allocator, e: *PlanError, n: []const u8, why: []const u8) Fail {
                return plan_mod.planErr(x, e, "optimize", n, why);
            }
        };
        const algo = optimizer.Algorithm.parse(rec.algo) orelse {
            const why = try std.fmt.allocPrint(a, "unknown algo `{s}`", .{rec.algo});
            return B.bad(a, err, name, why);
        };
        const params = try a.alloc(optimizer.Param, rec.vary.len);
        for (params, rec.vary) |*p, v| p.* = switch (try plan_mod.varBounds(a, plan, v)) {
            .ok => |b| if (how.sizes and b.min > 0)
                .ofSize(v, b.min, b.max, b.init)
            else
                .{ .name = v, .min = b.min, .max = b.max, .init = b.init },
            .err => |e| return B.bad(a, err, name, try std.fmt.allocPrint(
                a,
                "vary {s}: {s}",
                .{ v, e },
            )),
        };
        const sr = scoreOfRecord(plan, rec);
        if (sr.why) |why| return B.bad(a, err, name, why);
        const objectives = try objectivesOf(a, plan, rec, sr.score);
        var opt = Optimizer.init(gpa, params, objectives, algo, rec.seed, rec.budget) catch |e|
            switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    const why = try optimizer.errText(a, e, params, .{ 0, 0 });
                    return B.bad(a, err, name, why);
                },
            };
        errdefer opt.deinit(gpa);
        const per = pointCount(rec) * if (sr.samples) |m| m.samples else 1;
        if (per > limits.JOBS_MAX) return B.bad(a, err, name, try std.fmt.allocPrint(
            a,
            "{d} jobs per candidate exceed {d}",
            .{ per, limits.JOBS_MAX },
        ));
        var r = try finishInit(gpa, rec, opt, sr);
        r.enough = how.enough;
        return r;
    }

    fn finishInit(
        gpa: Allocator,
        rec: *const plan_mod.Optimize,
        opt: Optimizer,
        sr: ScoreOf,
    ) Allocator.Error!OptRun {
        assert(sr.why == null);
        assert(opt.params.len == rec.vary.len);
        const goal_outputs = try gpa.alloc(u16, rec.goals.len);
        errdefer gpa.free(goal_outputs);
        for (goal_outputs, rec.goals) |*o, g| o.* = g.output;
        const points = try gpa.alloc(Point, pointCount(rec));
        errdefer gpa.free(points);
        var k: usize = 0;
        for (0..@max(rec.configs.len, 1)) |ci| for (0..@max(rec.corners.len, 1)) |ki| {
            points[k] = .{
                .config = if (rec.configs.len == 0) null else rec.configs[ci],
                .corner = if (rec.corners.len == 0) null else rec.corners[ki],
            };
            k += 1;
        };
        var r: OptRun = .{
            .opt = opt,
            .goal_outputs = goal_outputs,
            .points = points,
            .score = sr.score,
            .samples = sr.samples,
        };
        try r.eval_jobs.ensureTotalCapacityPrecise(gpa, rec.budget);
        errdefer r.eval_jobs.deinit(gpa);
        try r.checks.ensureTotalCapacityPrecise(gpa, rec.budget);
        assert(k == points.len);
        assert(points.len > 0);
        assert(r.score != .sum or r.goal_outputs.len == r.opt.objectives.len);
        return r;
    }

    /// Frees the optimizer and the run's columns.
    pub fn deinit(r: *OptRun, gpa: Allocator) void {
        assert(r.points.len > 0);
        assert(r.eval_jobs.items.len == r.opt.evaluationCount());
        r.opt.deinit(gpa);
        r.eval_jobs.deinit(gpa);
        r.checks.deinit(gpa);
        gpa.free(r.goal_outputs);
        gpa.free(r.points);
        r.* = undefined;
    }

    /// Jobs each candidate runs (configs × corners, × the samples for `mincost`).
    pub fn jobsPerCandidate(r: *const OptRun) u32 {
        assert(r.points.len > 0);
        const n = r.points.len * if (r.samples) |m| m.samples else 1;
        assert(n <= limits.JOBS_MAX);
        return @intCast(n);
    }

    /// True once the budget is spent, nothing is pending and a `mincost` verify finished.
    pub fn done(r: *const OptRun) bool {
        assert(r.eval_jobs.items.len == r.opt.evaluationCount());
        const verified = r.samples == null or r.verify == .done;
        const d = r.pending == null and r.opt.ask() == null and verified;
        assert(!d or r.verify != .running);
        return d;
    }

    /// The first job of evaluation `i`'s candidate (asserts `i` was told).
    pub fn evalJob(r: *const OptRun, i: u32) u32 {
        assert(i < r.opt.evaluationCount());
        const j = r.eval_jobs.items[i];
        assert(i == 0 or r.eval_jobs.items[i - 1] < j);
        return j;
    }

    /// The first job of the best evaluation so far (the earliest on ties).
    pub fn bestJob(r: *const OptRun) ?u32 {
        assert(r.eval_jobs.items.len == r.opt.evaluationCount());
        const b = r.opt.best() orelse return null;
        return r.eval_jobs.items[b.index];
    }

    /// Advances the loop: once every job of the pending candidate finished, tells the
    /// optimizer; then, with nothing pending and budget left, pushes the next candidate's
    /// jobs and returns them for the caller to prepare and dispatch. Null: still waiting,
    /// or done. `error.Plan` when the jobs table cannot hold another candidate.
    pub fn step(r: *OptRun, c: Ctx, results: *const Results) Fail!?[2]u32 {
        const a = c.a;
        const plan = c.plan;
        const jobs = c.jobs;
        if (r.pending) |p| {
            assert(p[1] <= jobs.len());
            assert(p[1] - p[0] == r.jobsPerCandidate());
            if (!allFinished(jobs, p)) return null;
            const m = try r.measure(a, plan, jobs, results, p);
            const score: ?f64 = if (r.region.state == .triode)
                cen.INFEASIBLE * (2 + r.region.depth)
            else if (m) |x| x.score else null;
            const told = if (m) |x| (if (score) |s|
                r.opt.tellScored(x.objectives, s)
            else
                r.opt.tell(x.objectives)) else r.opt.tellFailed();
            _ = told catch |e| std.debug.panic("one tell per asked candidate: {t}", .{e});
            r.eval_jobs.appendAssumeCapacity(p[0]);
            r.checks.appendAssumeCapacity(try r.checkOf(a, plan, jobs, results, p, m));
            r.pending = null;
            r.region = .{};
            r.outside = .{};
            const last = r.checks.last().?;
            if (r.enough) |slack| if (last.feasible and last.slack >= slack) {
                r.opt.budget = r.opt.evaluationCount();
            };
        }
        switch (r.verify) {
            .running => |v| {
                if (allFinished(jobs, v)) {
                    const pt = try cen.samplePasses(a, jobs, results, v);
                    const low = clopperPearsonLow(pt[0], @max(pt[1], pt[0]), r.score.mincost[1]);
                    r.verify = .{ .done = .{ .pass = pt[0], .total = pt[1], .low = low } };
                }
                return null;
            },
            else => {},
        }
        const x = r.opt.ask() orelse return r.pushVerify(c);
        if (@as(u64, jobs.len()) + r.points.len > limits.JOBS_MAX)
            return plan_mod.planErr(a, c.err, "select", "jobs", "more than 1048576 jobs");
        const seed: ?u64 = if (r.samples) |m| m.seed else null;
        const p = try r.pushPoint(c, x, seed);
        r.pending = p;
        assert(r.eval_jobs.items.len == r.opt.evaluationCount());
        return p;
    }

    /// The candidate whose jobs all finished and the next `step` tells; null while it runs.
    pub fn finished(r: *const OptRun, jobs: *const Jobs) ?[2]u32 {
        const p = r.pending orelse return null;
        assert(p[1] <= jobs.len());
        return if (allFinished(jobs, p)) p else null;
    }

    /// The evaluation with the lowest score of those that are feasible (the earliest on ties).
    pub fn bestFeasible(r: *const OptRun) ?u32 {
        assert(r.checks.items.len == r.opt.evaluationCount());
        var best: ?u32 = null;
        var low: f64 = optimizer.UNEVALUATED;
        for (r.checks.items, 0..) |c, k| {
            const i: u32 = @intCast(k);
            const score = r.opt.eval(i).?.score;
            if (!c.feasible or score >= low) continue;
            best, low = .{ i, score };
        }
        return best;
    }

    /// `Check` of the candidate of jobs `p`, measured as `m` (null: failed).
    // tidy: allow(too-many-parameters) `measure`'s, and what it found
    fn checkOf(
        r: *const OptRun,
        a: Allocator,
        plan: *const Plan,
        jobs: *const Jobs,
        results: *const Results,
        p: [2]u32,
        m: ?Measured,
    ) !Check {
        assert(p[1] - p[0] == r.jobsPerCandidate());
        const inf = std.math.inf(f64);
        var c: Check = .{ .slack = inf, .region = r.region.state, .feasible = false };
        for (p[0]..p[1]) |ju| for (0..plan.specs.len) |sx| {
            const j: u32 = @intCast(ju);
            const s: u16 = @intCast(sx);
            const got = if (jobs.state.items[j] == .done)
                try cen.slack(a, plan, results, j, s)
            else
                null;
            const x = got orelse -inf;
            if (c.spec != NO_SPEC and x >= c.slack) continue;
            c.slack, c.spec = .{ x, s };
        };
        if (r.outside.slack < c.slack) {
            c.slack, c.spec, c.outside = .{ r.outside.slack, NO_SPEC, r.outside.name };
        }
        const met = switch (r.score) {
            .mincost => |y| if (m) |x| x.objectives[1] >= y[0] else false,
            .sum, .maximin => c.slack >= 0,
        };
        const region = c.region == .ok or c.region == .unchecked;
        c.feasible = m != null and met and region;
        return c;
    }

    /// Measured objectives (in `a`) and the mode's score (null: the weighted sum).
    const Measured = struct { objectives: []const f64, score: ?f64 };

    /// The candidate's measurement over its jobs `p`; null when a job failed or lacks a
    /// value.
    fn measure(
        r: *const OptRun,
        a: Allocator,
        plan: *const Plan,
        jobs: *const Jobs,
        results: *const Results,
        p: [2]u32,
    ) !?Measured {
        assert(p[1] - p[0] == r.jobsPerCandidate());
        assert(p[1] <= jobs.len());
        switch (r.score) {
            .sum => {
                const w = try r.worst(a, jobs, results, p) orelse return null;
                return .{ .objectives = w, .score = null };
            },
            .maximin => {
                const w = try a.alloc(f64, plan.specs.len);
                if (!try cen.worstSlacks(a, plan, jobs, results, p, w)) return null;
                var t: f64 = r.outside.slack;
                if (!(t > -std.math.inf(f64))) return null; // not measured there
                for (w) |x| t = @min(t, x);
                return .{ .objectives = w, .score = -t };
            },
            .mincost => |mc_args| {
                var cost: f64 = -std.math.inf(f64);
                for (p[0]..p[1]) |j| if (results.valueOf(@intCast(j), r.goal_outputs[0])) |v| {
                    cost = rustMax(cost, v);
                };
                if (!std.math.isFinite(cost)) return null;
                const pt = try cen.samplePasses(a, jobs, results, p);
                const low = clopperPearsonLow(pt[0], pt[1], mc_args[1]);
                const score = cen.mincostScore(cost, low, mc_args[0]);
                const objs = try a.dupe(f64, &.{ cost, low });
                return .{ .objectives = objs, .score = score };
            },
        }
    }

    /// Per goal, the value of the job in `p` worst for it (the first strictly larger error
    /// wins); null when a job is not done or lacks a goal output.
    fn worst(
        r: *const OptRun,
        a: Allocator,
        jobs: *const Jobs,
        results: *const Results,
        p: [2]u32,
    ) !?[]const f64 {
        assert(p[1] - p[0] == r.points.len);
        const out = try a.alloc(f64, r.goal_outputs.len);
        for (r.goal_outputs, r.opt.objectives[0..r.goal_outputs.len], out) |o, ob, *w| {
            var worst_err: ?f64 = null;
            for (p[0]..p[1]) |ju| {
                const j: u32 = @intCast(ju);
                if (jobs.state.items[j] != .done) return null;
                const v = results.valueOf(j, o) orelse return null;
                const e = ob.goal.err(v);
                if (worst_err == null or e > worst_err.?) {
                    worst_err = e;
                    w.* = v;
                }
            }
            assert(worst_err != null);
        }
        return out;
    }

    /// Pushes the jobs of the candidate at `x` and returns their range.
    fn pushPoint(r: *const OptRun, c: Ctx, x: []const f64, seed: ?u64) Fail![2]u32 {
        assert(x.len == r.opt.params.len);
        const a = c.a;
        const jobs = c.jobs;
        const assigns = try a.alloc(plan_mod.Assignment, x.len);
        for (assigns, x, r.opt.params) |*s, v, p| {
            var b: [expr.num_text.num_text_max]u8 = undefined;
            const text = expr.num_text.formatNum(&b, p.value(v));
            s.* = .{ .name = p.name, .value = try a.dupe(u8, text) };
        }
        const start = jobs.len();
        try r.pushCandidate(c, assigns, seed);
        assert(jobs.len() - start == r.jobsPerCandidate());
        return .{ start, jobs.len() };
    }

    /// One job per point, times every `mincost` sample at Monte Carlo seed `seed`.
    fn pushCandidate(
        r: *const OptRun,
        c: Ctx,
        assigns: []const plan_mod.Assignment,
        seed: ?u64,
    ) Fail!void {
        const gpa = c.gpa;
        const a = c.a;
        const plan = c.plan;
        const jobs = c.jobs;
        const err = c.err;
        const before = jobs.len();
        const m0 = r.samples orelse {
            for (r.points) |pt| _ = try jobs.push(gpa, .{
                .config = pt.config,
                .corner = pt.corner,
                .assigns = assigns,
            }, err);
            assert(jobs.len() - before == r.points.len);
            return;
        };
        var m = m0;
        m.seed = seed.?;
        var drawn: std.ArrayList(plan_mod.Assignment) = .empty;
        var list: std.ArrayList(plan_mod.Assignment) = .empty;
        for (r.points) |pt| for (0..m.samples) |su| {
            const s: u32 = @intCast(su);
            drawn.clearRetainingCapacity();
            try mc.sample(a, plan, pt.corner orelse plan.default_corner, &m, s, &drawn);
            list.clearRetainingCapacity();
            try list.appendSlice(a, assigns);
            try list.appendSlice(a, drawn.items);
            _ = try jobs.pushRow(gpa, .{
                .config = pt.config,
                .corner = pt.corner,
                .sample = s,
                .seed = mc.simSeed(m.seed, s),
                .assigns = list.items,
            }, err);
        };
        assert(jobs.len() - before == r.jobsPerCandidate());
    }

    /// Once a `mincost` search is spent: pushes the best point on fresh seeds.
    fn pushVerify(r: *OptRun, c: Ctx) Fail!?[2]u32 {
        assert(r.pending == null);
        const m = r.samples orelse return null;
        if (r.verify != .none) return null;
        const b = r.opt.best() orelse return null;
        const p = try r.pushPoint(c, b.params, cen.verifySeed(m.seed));
        r.verify = .{ .running = p };
        assert(p[1] > p[0]);
        return p;
    }
};

fn allFinished(jobs: *const Jobs, p: [2]u32) bool {
    assert(p[0] <= p[1]);
    assert(p[1] <= jobs.len());
    for (jobs.state.items[p[0]..p[1]]) |s| if (!s.finished()) return false;
    return true;
}

/// Rust's `f64::max`: NaN loses.
fn rustMax(x: f64, y: f64) f64 {
    if (std.math.isNan(x)) return y;
    if (std.math.isNan(y)) return x;
    return @max(x, y);
}

fn pointCount(rec: *const plan_mod.Optimize) usize {
    assert(rec.configs.len <= limits.TABLE_MAX);
    assert(rec.corners.len <= limits.TABLE_MAX);
    return @max(rec.configs.len, 1) * @max(rec.corners.len, 1);
}

/// The record's score mode and sample record, or why it cannot be scored.
const ScoreOf = struct {
    score: Score,
    samples: ?plan_mod.MonteCarlo = null,
    why: ?[]const u8 = null,
};

fn scoreOfRecord(plan: *const Plan, rec: *const plan_mod.Optimize) ScoreOf {
    assert(rec.goals.len > 0 or std.mem.eql(u8, rec.algo, "maximin"));
    assert(rec.goals.len == rec.weights.len);
    const no_specs = plan.specs.len == 0;
    if (std.mem.eql(u8, rec.algo, "maximin")) return if (no_specs) .{
        .score = .maximin,
        .why = "maximin centers on the bench's specs: the bench has none",
    } else .{ .score = .maximin };
    if (!std.mem.eql(u8, rec.algo, "mincost")) return .{ .score = .sum };
    const y = rec.yield_min orelse
        return .{ .score = .sum, .why = "mincost needs `yield <min> [<confidence>]`" };
    if (rec.goals.len != 1 or rec.goals[0].goal != .min)
        return .{ .score = .sum, .why = "mincost takes one goal, the cost: `goal <output> min`" };
    if (no_specs) return .{
        .score = .sum,
        .why = "mincost bounds the yield over the bench's specs: it has none",
    };
    if (plan.montecarlos.len == 0) return .{
        .score = .sum,
        .why = "mincost samples each candidate: add a `montecarlo` record",
    };
    return .{ .score = .{ .mincost = y }, .samples = plan.montecarlos[0] };
}

/// The objectives: the weighted goals (`sum`), one maximized slack per spec (`maximin`),
/// or the cost goal plus the yield bound (`mincost`); in `a`.
fn objectivesOf(
    a: Allocator,
    plan: *const Plan,
    rec: *const plan_mod.Optimize,
    score: Score,
) Allocator.Error![]const Objective {
    assert(rec.goals.len == rec.weights.len);
    var out: std.ArrayList(Objective) = .empty;
    if (score == .maximin) {
        for (plan.specs) |sp| try out.append(a, .{
            .name = plan.outputs[sp.output].name,
            .goal = .max,
            .weight = 1.0,
        });
        return out.items;
    }
    for (rec.goals, rec.weights) |g, w| try out.append(a, .{
        .name = plan.outputs[g.output].name,
        .goal = g.goal,
        .weight = w,
    });
    if (score == .mincost) try out.append(a, .{ .name = "yield", .goal = .max, .weight = 1.0 });
    assert(out.items.len > 0 or rec.goals.len == 0);
    return out.items;
}
