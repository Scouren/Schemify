//! Ask-tell optimizer core: bounded params and weighted min/max/target objectives in, one candidate
//! at a time out, `random` or `nelder-mead` search, deterministic given a seed. `opt_run.zig` binds
//! it to an `optimize` record and the run tables.
//!
//! Scoring: `score = Σ weight·err` (`Goal.err`), lower is better; a failed evaluation
//! scores `UNEVALUATED` (f64 max). History is SoA (`params_flat` evals × params,
//! `objectives_flat` evals × objectives, `scores`), reserved for the whole budget by
//! `init`, so `tell` never allocates. Names are borrowed and outlive the optimizer.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const limits = @import("limits.zig");
const Goal = @import("plan.zig").Goal;
const nm_mod = @import("nelder_mead.zig");
const NelderMead = nm_mod.NelderMead;

/// See `nelder_mead.UNEVALUATED`.
pub const UNEVALUATED = nm_mod.UNEVALUATED;

/// One bounded search parameter; `init` is clamped into `[min, max]` at use. With `log` the three
/// and every candidate are logarithms of the quantity (`value`): a size is searched in ratios.
pub const Param = struct {
    name: []const u8,
    min: f64,
    max: f64,
    init: f64,
    log: bool = false,

    /// The param of a quantity in `[min, max]` that starts at `init`, all above 0.
    pub fn ofSize(name: []const u8, min: f64, max: f64, init: f64) Param {
        assert(min > 0);
        assert(init > 0);
        return .{
            .name = name,
            .min = @log(min),
            .max = @log(max),
            .init = @log(init),
            .log = true,
        };
    }

    /// The quantity at candidate coordinate `x`. A size has three digits, so what is simulated is
    /// what is written down.
    // ponytail: three digits, no kit's grid: snap to `grid` of the param when a kit states one.
    pub fn value(p: Param, x: f64) f64 {
        if (!p.log) return x;
        return threeDigits(@exp(x));
    }
};

/// The number nearest to `v` of three significant digits.
pub fn threeDigits(v: f64) f64 {
    assert(std.math.isFinite(v));
    var buf: [32]u8 = undefined;
    // tidy: allow(swallowed-error) a sign, three digits and an exponent fit, and parse back
    const text = std.fmt.bufPrint(&buf, "{e:.2}", .{v}) catch unreachable;
    // tidy: allow(swallowed-error) as above
    return std.fmt.parseFloat(f64, text) catch unreachable;
}

/// A named, weighted objective.
pub const Objective = struct { name: []const u8, goal: Goal, weight: f64 };

/// One history row, borrowed until the next `tell`.
pub const Evaluation = struct {
    index: u32,
    params: []const f64,
    /// NaN for a failed evaluation.
    objectives: []const f64,
    /// `UNEVALUATED` for a failed evaluation.
    score: f64,
};

/// The search strategy; both clamp every candidate into the bounds.
pub const Algorithm = enum(u8) {
    random,
    nelder_mead,

    /// The `algo` word: `random`, else `nelder-mead`, `maximin`, `mincost` (the last two
    /// search with Nelder-Mead and differ in the score, `opt_run`).
    pub fn parse(word: []const u8) ?Algorithm {
        assert(word.len < 1 << 16);
        if (std.mem.eql(u8, word, "random")) return .random;
        for ([_][]const u8{ "nelder-mead", "maximin", "mincost" }) |w|
            if (std.mem.eql(u8, word, w)) return .nelder_mead;
        return null;
    }
};

/// Misuse: `CountMismatch` (wrong number of values), `BudgetSpent` (tell past the budget).
const TellError = error{ CountMismatch, BudgetSpent };
/// `Empty` (no params or no objectives), `InvalidBounds` (non-finite or min > max).
const InitError = error{ Empty, InvalidBounds } || Allocator.Error;

/// Seed used for 0, which xorshift cannot leave.
const DEFAULT_SEED: u64 = 0x9e37_79b9_7f4a_7c15;

/// The `OptError` Display for `e`: `no params or no objectives`, `invalid bounds for param {p}`
/// (the first bad one of `params`), `expected {n} objective values, got {g}` (`got` given),
/// `budget spent`.
pub fn errText(
    a: Allocator,
    e: anyerror,
    params: []const Param,
    counts: [2]usize,
) Allocator.Error![]const u8 {
    assert(@errorName(e).len > 0);
    assert(params.len <= limits.TABLE_MAX);
    return switch (e) {
        error.Empty => "no params or no objectives",
        error.InvalidBounds => std.fmt.allocPrint(
            a,
            "invalid bounds for param {s}",
            .{params[firstInvalid(params).?].name},
        ),
        error.CountMismatch => std.fmt.allocPrint(
            a,
            "expected {d} objective values, got {d}",
            .{ counts[0], counts[1] },
        ),
        else => "budget spent",
    };
}

fn firstInvalid(params: []const Param) ?usize {
    assert(params.len <= limits.TABLE_MAX);
    for (params, 0..) |p, i|
        if (!std.math.isFinite(p.min) or !std.math.isFinite(p.max) or p.min > p.max) return i;
    return null;
}

/// Ask-tell optimizer over bounded params and weighted objectives.
pub const Optimizer = struct {
    rng_state: u64,
    budget: u32,
    params: []const Param,
    objectives: []const Objective,
    params_flat: std.ArrayList(f64) = .empty,
    objectives_flat: std.ArrayList(f64) = .empty,
    scores: std.ArrayList(f64) = .empty,
    search: union(enum) { random: []f64, nelder_mead: NelderMead },

    /// An optimizer asking at most `budget` (1..=`BUDGET_MAX`) candidates; the first is the
    /// clamped init point. `params` and `objectives` are copied, their names borrowed.
    pub fn init(
        gpa: Allocator,
        params: []const Param,
        objectives: []const Objective,
        algorithm: Algorithm,
        seed: u64,
        budget: u32,
    ) InitError!Optimizer {
        assert(budget >= 1);
        assert(budget <= limits.BUDGET_MAX);
        if (params.len == 0 or objectives.len == 0) return error.Empty;
        if (firstInvalid(params) != null) return error.InvalidBounds;
        assert(params.len <= limits.TABLE_MAX);
        const ps = try gpa.dupe(Param, params);
        errdefer gpa.free(ps);
        const os = try gpa.dupe(Objective, objectives);
        errdefer gpa.free(os);
        const start = try gpa.alloc(f64, params.len);
        errdefer gpa.free(start);
        for (start, params) |*x, p| x.* = std.math.clamp(p.init, p.min, p.max);
        var o: Optimizer = .{
            .rng_state = if (seed == 0) DEFAULT_SEED else seed,
            .budget = budget,
            .params = ps,
            .objectives = os,
            .search = .{ .random = start },
        };
        errdefer o.params_flat.deinit(gpa);
        errdefer o.objectives_flat.deinit(gpa);
        errdefer o.scores.deinit(gpa);
        try o.params_flat.ensureTotalCapacityPrecise(gpa, budget * params.len);
        try o.objectives_flat.ensureTotalCapacityPrecise(gpa, budget * objectives.len);
        try o.scores.ensureTotalCapacityPrecise(gpa, budget);
        if (algorithm == .nelder_mead) {
            const lo = try gpa.alloc(f64, params.len);
            defer gpa.free(lo);
            const hi = try gpa.alloc(f64, params.len);
            defer gpa.free(hi);
            for (lo, hi, params) |*l, *h, p| {
                l.* = p.min;
                h.* = p.max;
            }
            const step = for (params) |p| {
                if (p.log) break nm_mod.COARSE;
            } else nm_mod.FINE;
            o.search = .{ .nelder_mead = try NelderMead.init(gpa, lo, hi, start, step) };
            gpa.free(start);
        }
        assert(o.rng_state != 0);
        assert(o.ask().?.len == params.len);
        return o;
    }

    /// Frees the history and the search state.
    pub fn deinit(o: *Optimizer, gpa: Allocator) void {
        assert(o.scores.items.len <= o.budget);
        assert(o.params.len >= 1);
        switch (o.search) {
            .random => |x| gpa.free(x),
            .nelder_mead => |*nm| nm.deinit(gpa),
        }
        o.params_flat.deinit(gpa);
        o.objectives_flat.deinit(gpa);
        o.scores.deinit(gpa);
        gpa.free(o.params);
        gpa.free(o.objectives);
        o.* = undefined;
    }

    /// The candidate to evaluate next (inside the bounds), null once the budget is spent.
    /// A pure read.
    pub fn ask(o: *const Optimizer) ?[]const f64 {
        assert(o.params.len >= 1);
        if (o.evaluationCount() >= o.budget) return null;
        const c: []const f64 = switch (o.search) {
            .random => |x| x,
            .nelder_mead => |*nm| nm.candidate,
        };
        assert(c.len == o.params.len);
        for (c, o.params) |x, p| {
            assert(x >= p.min);
            assert(x <= p.max);
        }
        return c;
    }

    /// Records the asked candidate's measured objectives; returns its weighted-sum score.
    /// Asserts the score is not NaN (a NaN value, or inf − inf under a target).
    pub fn tell(o: *Optimizer, measured: []const f64) TellError!f64 {
        assert(o.objectives.len >= 1);
        if (measured.len != o.objectives.len) return error.CountMismatch;
        var score: f64 = 0;
        for (o.objectives, measured) |ob, v| score += ob.weight * ob.goal.err(v);
        return o.tellScored(measured, score);
    }

    /// `tell` with the caller's score (`maximin`, `mincost`).
    pub fn tellScored(o: *Optimizer, measured: []const f64, score: f64) TellError!f64 {
        if (measured.len != o.objectives.len) return error.CountMismatch;
        const before = o.scores.items.len;
        try o.advance(measured, score);
        assert(o.scores.items.len == before + 1);
        assert(o.scores.items[before] == score);
        return score;
    }

    /// Records that the asked candidate could not be evaluated: NaN objectives, score
    /// `UNEVALUATED`, so the search moves away from it.
    pub fn tellFailed(o: *Optimizer) TellError!f64 {
        assert(o.objectives.len >= 1);
        try o.advance(null, UNEVALUATED);
        assert(o.scores.getLast() == UNEVALUATED);
        return UNEVALUATED;
    }

    /// Evaluations told, at most the budget.
    pub fn evaluationCount(o: *const Optimizer) u32 {
        assert(o.scores.items.len <= o.budget);
        assert(o.params_flat.items.len == o.scores.items.len * o.params.len);
        return @intCast(o.scores.items.len);
    }

    /// Evaluation `i`, null past `evaluationCount`.
    pub fn eval(o: *const Optimizer, i: u32) ?Evaluation {
        if (i >= o.scores.items.len) return null;
        const np = o.params.len;
        const no = o.objectives.len;
        assert(o.objectives_flat.items.len == o.scores.items.len * no);
        return .{
            .index = i,
            .params = o.params_flat.items[i * np ..][0..np],
            .objectives = o.objectives_flat.items[i * no ..][0..no],
            .score = o.scores.items[i],
        };
    }

    /// The lowest-score evaluation (the first on ties); O(evaluations).
    pub fn best(o: *const Optimizer) ?Evaluation {
        if (o.scores.items.len == 0) return null;
        var bi: u32 = 0;
        for (o.scores.items, 0..) |s, i| {
            if (nm_mod.totalKey(s) < nm_mod.totalKey(o.scores.items[bi])) bi = @intCast(i);
        }
        const b = o.eval(bi).?;
        assert(!std.math.isNan(b.score));
        return b;
    }

    /// Records one row; `measured` null is a failure (NaN objectives).
    fn advance(o: *Optimizer, measured: ?[]const f64, score: f64) TellError!void {
        if (o.ask() == null) return error.BudgetSpent;
        assert(!std.math.isNan(score));
        assert(measured == null or measured.?.len == o.objectives.len);
        switch (o.search) {
            .random => |pending| {
                o.params_flat.appendSliceAssumeCapacity(pending);
                for (pending, o.params) |*x, p|
                    x.* = p.min + nextUnit(&o.rng_state) * (p.max - p.min);
            },
            .nelder_mead => |*nm| {
                o.params_flat.appendSliceAssumeCapacity(nm.candidate);
                nm.tell(score);
            },
        }
        if (measured) |m|
            o.objectives_flat.appendSliceAssumeCapacity(m)
        else
            o.objectives_flat.appendNTimesAssumeCapacity(std.math.nan(f64), o.objectives.len);
        o.scores.appendAssumeCapacity(score);
        assert(o.params_flat.items.len == o.scores.items.len * o.params.len);
    }
};

/// xorshift64*: the next uniform in [0, 1); the state is never 0.
fn nextUnit(state: *u64) f64 {
    assert(state.* != 0);
    var x = state.*;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    state.* = x;
    const u = @as(f64, @floatFromInt((x *% 0x2545_f491_4f6c_dd1d) >> 11)) /
        @as(f64, @floatFromInt(@as(u64, 1) << 53));
    assert(u >= 0.0);
    assert(u < 1.0);
    return u;
}
