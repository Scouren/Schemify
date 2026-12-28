//! Design centering and least-cost sizing: a candidate's finished jobs in, the numbers its score is
//! made of out. `maximin` maximizes the smallest normalized slack over every spec and job;
//! `mincost` minimizes the cost goal subject to the Clopper-Pearson bound on the yield over a fixed
//! sample set, then verifies the best point on fresh seeds.
//!
//! Slack of spec `i` at job `c`: the smaller of `(x − min)/|min|` and `(max − x)/|max|` over
//! the bounds the spec has (a bound of 0 scales by 1), positive inside.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const expr = @import("../expr/expr.zig");
const limits = @import("limits.zig");
const plan_mod = @import("plan.zig");
const num = @import("num.zig");
const Jobs = @import("jobs.zig").Jobs;
const Results = @import("results.zig").Results;

const Plan = plan_mod.Plan;

/// What a candidate's score is made of (the record's `algo`).
pub const Score = union(enum) {
    /// The weighted sum of goal errors (`random`, `nelder-mead`).
    sum,
    /// Minus the smallest normalized slack (`maximin`).
    maximin,
    /// `mincost`: (least lower bound, its confidence).
    mincost: [2]f64,
};

/// The score floor of a candidate whose yield bound misses: above any cost, ordered by the
/// shortfall.
// ponytail: a fixed penalty; a bisection on the cost budget with maximin inside if the
// simplex stalls on the constraint boundary.
pub const INFEASIBLE: f64 = 1e12;

/// The job's bench var values as an expr resolver.
const VarLookup = struct {
    r: *const Results,
    j: u32,

    pub fn lookup(l: VarLookup, n: []const u8) ?expr.Value {
        assert(n.len > 0);
        assert(l.j < l.r.rows);
        for (l.r.vars, 0..) |k, v| if (std.mem.eql(u8, k, n))
            return .{ .num = l.r.varValue(l.j, @intCast(v)) orelse return null };
        return null;
    }
};

/// The bounds of spec `s` at job `j`, each null when the spec has none; null when one does not
/// evaluate. `a` is scratch.
pub fn bounds(
    a: Allocator,
    plan: *const Plan,
    results: *const Results,
    j: u32,
    s: u16,
) !?[2]?f64 {
    assert(s < plan.specs.len);
    const spec = &plan.specs[s];
    const look: VarLookup = .{ .r = results, .j = j };
    var out: [2]?f64 = .{ null, null };
    for ([_]?expr.Program{ spec.min, spec.max }, &out) |bound, *o| {
        const p = bound orelse continue;
        switch (try num.evalScalar(a, &p, look, null)) {
            .ok => |v| o.* = v,
            .err => return null,
        }
    }
    return out;
}

/// The normalized slack of spec `s` at job `j`: null when the job has no value for the
/// spec's output, a bound fails to evaluate, or the spec has no bound. `a` is scratch.
pub fn slack(a: Allocator, plan: *const Plan, results: *const Results, j: u32, s: u16) !?f64 {
    assert(s < plan.specs.len);
    assert(results.specs.len == plan.specs.len);
    const x = results.valueOf(j, plan.specs[s].output) orelse return null;
    const m = margin(x, try bounds(a, plan, results, j, s) orelse return null) orelse return null;
    return m.norm;
}

/// How far `x` is inside its `{min, max}`, in its own unit and as a part of the bound it is
/// nearest to (a bound of 0 scales by 1); negative outside, null without a bound.
pub fn margin(x: f64, b: [2]?f64) ?struct { raw: f64, norm: f64 } {
    assert(std.math.isFinite(x));
    const low: ?f64 = if (b[0]) |lo| x - lo else null;
    const high: ?f64 = if (b[1]) |hi| hi - x else null;
    const n0 = if (low) |v| v / scale(b[0].?) else std.math.inf(f64);
    const n1 = if (high) |v| v / scale(b[1].?) else std.math.inf(f64);
    const raw = (if (n0 <= n1) low else high) orelse return null;
    assert(std.math.isFinite(raw));
    return .{ .raw = raw, .norm = @min(n0, n1) };
}

fn scale(b: f64) f64 {
    return if (b == 0.0) 1.0 else @abs(b);
}

/// Per spec, the smallest slack over jobs `[r0, r1)` into `out` (one per spec); false when
/// a job is not done or a spec has no slack.
pub fn worstSlacks(
    a: Allocator,
    plan: *const Plan,
    jobs: *const Jobs,
    results: *const Results,
    r: [2]u32,
    out: []f64,
) !bool {
    assert(r[0] < r[1]);
    assert(out.len == plan.specs.len);
    assert(out.len > 0);
    @memset(out, std.math.inf(f64));
    for (r[0]..r[1]) |ju| {
        const j: u32 = @intCast(ju);
        if (jobs.state.items[j] != .done) return false;
        for (out, 0..) |*w, s| {
            const sl = try slack(a, plan, results, j, @intCast(s)) orelse return false;
            w.* = @min(w.*, sl);
        }
    }
    for (out) |w| assert(std.math.isFinite(w));
    return true;
}

/// (passing samples, samples) of jobs `[r0, r1)`: a sample passes when every job of it is
/// done and passes every spec. O(|r| + S) time, S bytes of `a` (S the largest sample + 1).
pub fn samplePasses(
    a: Allocator,
    jobs: *const Jobs,
    results: *const Results,
    r: [2]u32,
) Allocator.Error![2]u32 {
    assert(r[0] <= r[1]);
    assert(r[1] <= jobs.len());
    const Seen = enum(u8) { unseen, pass, fail };
    var state: std.ArrayList(Seen) = .empty;
    for (r[0]..r[1]) |ju| {
        const j: u32 = @intCast(ju);
        const s = jobs.sample.items[j];
        assert(s != limits.NO_SAMPLE);
        assert(s < limits.SAMPLES_MAX);
        if (s >= state.items.len) try state.appendNTimes(a, .unseen, s + 1 - state.items.len);
        var ok = jobs.state.items[j] == .done;
        for (0..results.specs.len) |k| ok = ok and results.passOf(j, @intCast(k)) == .pass;
        state.items[s] = if (ok and state.items[s] != .fail) .pass else .fail;
    }
    var total: u32 = 0;
    var pass: u32 = 0;
    for (state.items) |t| {
        total += @intFromBool(t != .unseen);
        pass += @intFromBool(t == .pass);
    }
    assert(pass <= total);
    return .{ pass, total };
}

/// The `mincost` score of a candidate costing `cost` whose yield has lower confidence bound
/// `low` (`clopperPearsonLow` of its passing samples), against the required yield `min`.
pub fn mincostScore(cost: f64, low: f64, min: f64) f64 {
    assert(!std.math.isNan(low));
    const score = if (low >= min) cost else INFEASIBLE + (min - low);
    assert(!std.math.isNan(score));
    return score;
}

/// The Monte Carlo seed of the fresh-seed verify of a mincost run seeded `seed`.
pub fn verifySeed(seed: u64) u64 {
    const m = (seed ^ 0x005e_ed0f_ce11) *% 0x9e37_79b9_7f4a_7c15;
    var v = std.math.rotl(u64, m, 17);
    if (v == seed) v = ~v;
    assert(v != seed);
    return v;
}
