//! Yield: the one-sided Clopper-Pearson lower bound every yield gate and the `mincost` optimizer
//! use, and the per-spec pass counts with their 95% Wilson interval the results table shows. Pure;
//! transcendental math through expr's libm.
//!

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const libm = @import("../expr/expr.zig").libm;
const limits = @import("limits.zig");
const Plan = @import("plan.zig").Plan;
const Jobs = @import("jobs.zig").Jobs;
const results_mod = @import("results.zig");
const Results = results_mod.Results;

/// Bisection steps: `[0, 1]` halves to below 2^-60, past f64 precision.
const BISECT_STEPS: u32 = 64;
/// Continued-fraction terms before giving up (converges in tens for a, b ≤ 2^20).
const CF_TERMS_MAX: u32 = 1 << 14;
/// Relative step that ends the continued fraction.
const CF_EPS: f64 = 1e-15;
/// The greatest f64 below 1.
const BELOW_ONE: f64 = 1.0 - std.math.floatEps(f64) / 2.0;
/// The smallest magnitude Lentz's method lets a denominator take.
const CF_TINY: f64 = 1e-300;

/// The one-sided lower Clopper-Pearson bound on the pass rate at `confidence` for `pass`
/// passing samples of `total`: 0 when nothing passed, `(1 − confidence)^(1/total)` when all
/// did, else the `1 − confidence` quantile of Beta(pass, total − pass + 1) by bisection; at most
/// the pass rate, and below 1 (a confidence near 0 puts the quantile above both).
/// Asserts `pass ≤ total` and `confidence` in (0, 1). About 64 continued fractions.
pub fn clopperPearsonLow(pass: u32, total: u32, confidence: f64) f64 {
    assert(pass <= total);
    assert(confidence > 0.0);
    assert(confidence < 1.0);
    if (pass == 0) return 0.0;
    const alpha = 1.0 - confidence;
    if (pass == total) {
        const low = libm.pow(alpha, 1.0 / @as(f64, @floatFromInt(total)));
        return std.math.clamp(low, 0.0, BELOW_ONE);
    }
    const a: f64 = @floatFromInt(pass);
    const b: f64 = @floatFromInt(total - pass + 1);
    var lo: f64 = 0.0;
    var hi: f64 = 1.0;
    for (0..BISECT_STEPS) |_| {
        const mid = 0.5 * (lo + hi);
        if (betaInc(a, b, mid) < alpha) lo = mid else hi = mid;
    }
    return std.math.clamp(0.5 * (lo + hi), 0.0, a / @as(f64, @floatFromInt(total)));
}

/// The regularized incomplete beta I_x(a, b) for a, b > 0, x in [0, 1].
fn betaInc(a: f64, b: f64, x: f64) f64 {
    assert(a > 0.0);
    assert(b > 0.0);
    assert(x >= 0.0);
    assert(x <= 1.0);
    if (x == 0.0 or x == 1.0) return x;
    const ln_front = libm.lgamma(a + b) - libm.lgamma(a) - libm.lgamma(b) +
        a * libm.log(x) + b * libm.log1p(-x);
    const front = libm.exp(ln_front);
    const i = if (x < (a + 1.0) / (a + b + 2.0))
        front * betaCf(a, b, x) / a
    else
        1.0 - front * betaCf(b, a, 1.0 - x) / b;
    return std.math.clamp(i, 0.0, 1.0);
}

fn tiny(v: f64) f64 {
    return if (@abs(v) < CF_TINY) CF_TINY else v;
}

/// The continued fraction of I_x(a, b) (even/odd terms), modified Lentz.
fn betaCf(a: f64, b: f64, x: f64) f64 {
    assert(a > 0.0);
    assert(b > 0.0);
    assert(x > 0.0);
    assert(x < 1.0);
    const qab = a + b;
    const qap = a + 1.0;
    const qam = a - 1.0;
    var c: f64 = 1.0;
    var d = 1.0 / tiny(1.0 - qab * x / qap);
    var h = d;
    for (1..CF_TERMS_MAX) |mi| {
        const m: f64 = @floatFromInt(mi);
        const m2 = 2.0 * m;
        var aa = m * (b - m) * x / ((qam + m2) * (a + m2));
        d = 1.0 / tiny(1.0 + aa * d);
        c = tiny(1.0 + aa / c);
        h *= d * c;
        aa = -(a + m) * (qab + m) * x / ((a + m2) * (qap + m2));
        d = 1.0 / tiny(1.0 + aa * d);
        c = tiny(1.0 + aa / c);
        const step = d * c;
        h *= step;
        if (@abs(step - 1.0) < CF_EPS) return h;
    }
    unreachable; // converges within CF_TERMS_MAX terms
}

/// Pass rate of one spec over a run's finished Monte Carlo samples.
pub const Yield = struct {
    /// Index into `Plan.specs`.
    spec: u16,
    pass: u32,
    /// Finished samples (a failed simulation or a missing output counts as a failure).
    total: u32,
    /// The 95% Wilson interval of the pass rate.
    low: f64,
    high: f64,
};

/// Yield per spec over the finished Monte Carlo jobs (cancelled ones left out) into `out`
/// (cleared first). Asserts `results` belongs to `plan`. O(jobs × specs).
pub fn yieldSummary(
    gpa: Allocator,
    plan: *const Plan,
    jobs: *const Jobs,
    results: *const Results,
    out: *std.ArrayList(Yield),
) Allocator.Error!void {
    assert(results.specs.len == plan.specs.len);
    assert(plan.specs.len <= limits.TABLE_MAX);
    out.clearRetainingCapacity();
    try out.ensureTotalCapacity(gpa, plan.specs.len);
    for (0..plan.specs.len) |k| out.appendAssumeCapacity(
        .{ .spec = @intCast(k), .pass = 0, .total = 0, .low = 0.0, .high = 1.0 },
    );
    for (0..jobs.len()) |ju| {
        const j: u32 = @intCast(ju);
        const state = jobs.state.items[j];
        if (jobs.sample.items[j] == limits.NO_SAMPLE) continue;
        if (!state.finished() or state == .cancelled) continue;
        for (out.items) |*y| {
            y.total += 1;
            const ok = state == .done and results.passOf(j, y.spec) == .pass;
            y.pass += @intFromBool(ok);
        }
    }
    for (out.items) |*y| {
        const w = wilson(y.pass, y.total);
        y.low = w[0];
        y.high = w[1];
        assert(y.pass <= y.total);
        assert(y.total <= jobs.len());
    }
}

/// The 95% Wilson score interval of `pass / total` ([0, 1] when `total` is 0).
pub fn wilson(pass: u32, total: u32) [2]f64 {
    assert(pass <= total);
    if (total == 0) return .{ 0.0, 1.0 };
    const z: f64 = 1.959_963_984_540_054;
    const n: f64 = @floatFromInt(total);
    const p = @as(f64, @floatFromInt(pass)) / n;
    const denom = 1.0 + z * z / n;
    const center = (p + z * z / (2.0 * n)) / denom;
    const half = z * @sqrt(p * (1.0 - p) / n + z * z / (4.0 * n * n)) / denom;
    const lo = @max(center - half, 0.0);
    const hi = @min(center + half, 1.0);
    assert(lo <= p + 1e-12);
    assert(p <= hi + 1e-12);
    return .{ lo, hi };
}
