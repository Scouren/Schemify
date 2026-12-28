//! Yield tests: Clopper-Pearson closed forms, published values, the rule-of-three count, the
//! binomial tail at the bound equal to alpha, monotone in passes; the bits over a grid
//! (`cp.golden`); Wilson reference values; `yieldSummary` counting only finished Monte Carlo
//! samples.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const libm = @import("../expr/expr.zig").libm;
const run = @import("run.zig");
const y = @import("yield.zig");
const fixture = @import("test_run.zig").fixture;

const gpa = std.testing.allocator;
const cp = y.clopperPearsonLow;

/// P(X ≥ k) for X ~ Binomial(n, p), term by term in log space (independent of beta).
fn tail(n: u32, k: u32, p: f64) f64 {
    const nf: f64 = @floatFromInt(n);
    var sum: f64 = 0;
    for (k..n + 1) |iu| {
        const i: f64 = @floatFromInt(iu);
        const ln_choose = libm.lgamma(nf + 1.0) - libm.lgamma(i + 1.0) -
            libm.lgamma(nf - i + 1.0);
        sum += libm.exp(ln_choose + i * libm.log(p) + (nf - i) * libm.log1p(-p));
    }
    return sum;
}

test "clopper-pearson closed forms hold" {
    for ([_]u32{ 1, 2, 10, 100, 2300 }) |n| {
        const nf: f64 = @floatFromInt(n);
        try std.testing.expect(@abs(cp(n, n, 0.95) - std.math.pow(f64, 0.05, 1.0 / nf)) < 1e-12);
        if (n > 1) {
            const want = 1.0 - std.math.pow(f64, 0.95, 1.0 / nf);
            try std.testing.expect(@abs(cp(1, n, 0.95) - want) < 1e-9);
        }
    }
    try std.testing.expectEqual(0.0, cp(0, 10, 0.95));
    try std.testing.expectEqual(0.0, cp(0, 0, 0.95));
}

test "clopper-pearson matches published values and the rule of three" {
    try std.testing.expect(@abs(cp(8, 10, 0.95) - 0.4930987) < 1e-6);
    try std.testing.expect(@abs(cp(8, 10, 0.975) - 0.4439045) < 1e-6);
    const three_sigma = 0.9986501;
    try std.testing.expect(cp(2300, 2300, 0.95) >= three_sigma);
    try std.testing.expect(cp(2200, 2200, 0.95) < three_sigma);
}

test "a confidence near 0 or 1 stays within the pass rate and below 1" {
    try std.testing.expectEqual(@as(f64, 0.9), cp(9, 10, 0.05));
    try std.testing.expect(cp(5, 5, 1e-17) < 1.0);
    try std.testing.expect(cp(5, 5, 1.0 - 1e-16) >= 0.0);
}

test "the binomial tail at the bound is alpha, and more passes never lower it" {
    for ([_][2]u32{ .{ 3, 7 }, .{ 50, 60 }, .{ 990, 1000 }, .{ 12, 400 }, .{ 2299, 2300 } }) |kn| {
        for ([_]f64{ 0.9, 0.95, 0.99 }) |c| {
            const low = cp(kn[0], kn[1], c);
            try std.testing.expect(@abs(tail(kn[1], kn[0], low) - (1.0 - c)) < 1e-7);
            const pf = @as(f64, @floatFromInt(kn[0])) / @as(f64, @floatFromInt(kn[1]));
            try std.testing.expect(low < pf);
        }
    }
    var last: f64 = 0;
    for (0..201) |k| {
        const low = cp(@intCast(k), 200, 0.95);
        try std.testing.expect(low >= last);
        last = low;
    }
}

test "golden: clopper-pearson bits equal the golden" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const text = try fixture(arena.allocator(), "cp.golden");
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    var n: u32 = 0;
    while (lines.next()) |l| : (n += 1) {
        var f = std.mem.tokenizeScalar(u8, l, ' ');
        const pass = try std.fmt.parseInt(u32, f.next().?, 10);
        const total = try std.fmt.parseInt(u32, f.next().?, 10);
        const c = try std.fmt.parseFloat(f64, f.next().?);
        const want = try std.fmt.parseInt(u64, f.next().?, 16);
        const got: u64 = @bitCast(cp(pass, total, c));
        if (got != want) std.debug.print("cp({d}, {d}, {d}) = {x}, main {x}\n", .{
            pass, total, c, got, want,
        });
        try std.testing.expectEqual(want, got);
    }
    try std.testing.expect(n > 400);
}

test "wilson matches reference values" {
    const cases = [_]struct { u32, u32, f64, f64 }{
        .{ 8, 10, 0.4902, 0.9433 },
        .{ 0, 10, 0.0, 0.2775 },
        .{ 10, 10, 0.7225, 1.0 },
        .{ 50, 100, 0.4038, 0.5962 },
    };
    for (cases) |c| {
        const w = y.wilson(c[0], c[1]);
        try std.testing.expect(@abs(w[0] - c[2]) < 1e-4 and @abs(w[1] - c[3]) < 1e-4);
    }
    try std.testing.expectEqual([2]f64{ 0.0, 1.0 }, y.wilson(0, 0));
}

test "yield counts finished samples; a failure fails, cancelled is left out" {
    var jobs = run.Jobs.init(gpa);
    defer jobs.deinit(gpa);
    var err: run.PlanError = .{};
    const states = [_]run.State{ .done, .done, .failed, .cancelled, .running, .done };
    for (states, 0..) |_, k| {
        const sample: u32 = if (k == 5) run.limits.NO_SAMPLE else @intCast(k);
        _ = try jobs.push(gpa, .{ .sample = sample }, &err);
    }
    for (states, 0..) |s, k| try jobs.setState(gpa, @intCast(k), s);
    const specs = [_]run.plan.Spec{.{ .output = 0, .min = null, .max = null }};
    const plan: run.Plan = .{ .specs = &specs };
    var res = try run.Results.fromColumns(gpa, @splat(0), 1, 1, 0);
    defer res.deinit(gpa);
    for (0..3) |j| try res.ensure(gpa, @intCast(j));
    res.setPass(0, 0, .pass);
    res.setPass(1, 0, .fail);
    res.setPass(2, 0, .pass);
    var out: std.ArrayList(y.Yield) = .empty;
    defer out.deinit(gpa);
    try y.yieldSummary(gpa, &plan, &jobs, &res, &out);
    try std.testing.expectEqual(1, out.items.len);
    try std.testing.expectEqual(1, out.items[0].pass);
    try std.testing.expectEqual(3, out.items[0].total);
    try std.testing.expectEqual(y.wilson(1, 3), [2]f64{ out.items[0].low, out.items[0].high });
}
