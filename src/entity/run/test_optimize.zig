//! Optimizer tests: Nelder-Mead and random search on analytic functions, budget and errors;
//! `OptRun` over benches whose jobs get synthetic raw files analytic in R, the corner and the Monte
//! Carlo draw (weights, the worst case over configs × corners, maximin, mincost and its verify, the
//! refusals); and the bits for every evaluation of those runs (`optimize.golden`).
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const doc = @import("../doc/doc.zig");
const text = @import("../text/text.zig");
const run = @import("run.zig");
const optimizer = @import("optimizer.zig");
const cen = @import("centering.zig");
const OptRun = @import("opt_run.zig").OptRun;
const cp = @import("yield.zig").clopperPearsonLow;
const fixture = @import("test_run.zig").fixture;

const gpa = std.testing.allocator;
const Optimizer = optimizer.Optimizer;

fn opt(
    algo: optimizer.Algorithm,
    bounds: []const [3]f64,
    goal: run.plan.Goal,
    budget: u32,
) !Optimizer {
    var params: [8]optimizer.Param = undefined;
    for (bounds, 0..) |b, i| params[i] = .{ .name = "x", .min = b[0], .max = b[1], .init = b[2] };
    const obj = [_]optimizer.Objective{.{ .name = "f", .goal = goal, .weight = 1.0 }};
    return Optimizer.init(gpa, params[0..bounds.len], &obj, algo, 42, budget);
}

fn drive(o: *Optimizer, f: *const fn ([]const f64) f64) !void {
    var x: [8]f64 = undefined;
    while (o.ask()) |c| {
        @memcpy(x[0..c.len], c);
        for (c, o.params) |v, p| try std.testing.expect(v >= p.min and v <= p.max);
        _ = try o.tell(&.{f(x[0..c.len])});
    }
}

fn rosenbrock(x: []const f64) f64 {
    return std.math.pow(f64, 1.0 - x[0], 2) + 100.0 * std.math.pow(f64, x[1] - x[0] * x[0], 2);
}

fn bowl(x: []const f64) f64 {
    return (x[0] - 3.0) * (x[0] - 3.0) + (x[1] + 3.0) * (x[1] + 3.0);
}

fn square(x: []const f64) f64 {
    return x[0] * x[0];
}

fn sphere(x: []const f64) f64 {
    var s: f64 = 0;
    for (x) |v| s += v * v;
    return s;
}

fn negAbs(x: []const f64) f64 {
    return -@abs(x[0]) - @abs(x[1]);
}

test "nelder-mead: rosenbrock, a clipped bowl, a target in one dimension" {
    var o = try opt(.nelder_mead, &.{ .{ -2, 2, -1.2 }, .{ -2, 2, 1 } }, .min, 2000);
    defer o.deinit(gpa);
    try drive(&o, rosenbrock);
    const b = o.best().?;
    try std.testing.expect(@abs(b.params[0] - 1) < 1e-2 and @abs(b.params[1] - 1) < 2e-2);
    try std.testing.expect(b.score < 1e-4);
    var c = try opt(.nelder_mead, &.{ .{ -1, 1, 0 }, .{ -1, 1, 0 } }, .min, 400);
    defer c.deinit(gpa);
    try drive(&c, bowl);
    const cb = c.best().?;
    try std.testing.expect(@abs(cb.params[0] - 1) < 1e-6 and @abs(cb.params[1] + 1) < 1e-6);
    var t = try opt(.nelder_mead, &.{.{ 0, 10, 9 }}, .{ .target = 4 }, 200);
    defer t.deinit(gpa);
    try drive(&t, square);
    try std.testing.expect(@abs(t.best().?.params[0] - 2) < 1e-4);
}

test "random improves a sphere; seeded runs are deterministic" {
    var o = try opt(.random, &.{ .{ -5, 5, 4 }, .{ -5, 5, 4 }, .{ -5, 5, 4 } }, .min, 400);
    defer o.deinit(gpa);
    try drive(&o, sphere);
    try std.testing.expectEqual(400, o.evaluationCount());
    const first = o.eval(0).?.score;
    const best = o.best().?.score;
    try std.testing.expect(best < first and best < 3.0);
    for ([_]optimizer.Algorithm{ .random, .nelder_mead }) |algo| {
        var a = try opt(algo, &.{ .{ -5, 5, 4 }, .{ -5, 5, 4 } }, .max, 60);
        defer a.deinit(gpa);
        var b = try opt(algo, &.{ .{ -5, 5, 4 }, .{ -5, 5, 4 } }, .max, 60);
        defer b.deinit(gpa);
        try drive(&a, negAbs);
        try drive(&b, negAbs);
        try std.testing.expectEqualSlices(f64, a.params_flat.items, b.params_flat.items);
        try std.testing.expectEqualSlices(f64, a.scores.items, b.scores.items);
    }
}

test "failures, the budget and the errors" {
    var o = try opt(.nelder_mead, &.{.{ 0, 1, 0.5 }}, .min, 2);
    defer o.deinit(gpa);
    const x0 = o.ask().?[0];
    try std.testing.expectEqual(x0, o.ask().?[0]);
    try std.testing.expectError(error.CountMismatch, o.tell(&.{ 1, 2 }));
    try std.testing.expectEqual(optimizer.UNEVALUATED, try o.tellFailed());
    _ = try o.tell(&.{0.25});
    try std.testing.expect(o.ask() == null);
    try std.testing.expectError(error.BudgetSpent, o.tell(&.{0}));
    try std.testing.expectEqual(1, o.best().?.index);
    try std.testing.expect(std.math.isNan(o.eval(0).?.objectives[0]));
    const obj = [_]optimizer.Objective{.{ .name = "f", .goal = .min, .weight = 1 }};
    const bad = [_]optimizer.Param{.{ .name = "p", .min = 2, .max = 1, .init = 0 }};
    const init = Optimizer.init;
    try std.testing.expectError(error.InvalidBounds, init(gpa, &bad, &obj, .random, 1, 5));
    const nan = [_]optimizer.Param{.{ .name = "p", .min = 0, .max = std.math.nan(f64), .init = 0 }};
    try std.testing.expectError(error.InvalidBounds, init(gpa, &nan, &obj, .random, 1, 5));
    try std.testing.expectError(error.Empty, Optimizer.init(gpa, &.{}, &obj, .random, 1, 5));
    try std.testing.expect(optimizer.Algorithm.parse("anneal") == null);
    try std.testing.expectEqual(.nelder_mead, optimizer.Algorithm.parse("nelder-mead").?);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const why = try optimizer.errText(arena.allocator(), error.InvalidBounds, &bad, .{ 0, 0 });
    try std.testing.expectEqualStrings("invalid bounds for param p", why);
}

test "centering: a missed bound scores above any cost; samples counted once; fresh seeds" {
    try std.testing.expectEqual(5.0, cen.mincostScore(5.0, cp(2300, 2300, 0.95), 0.99865));
    const miss = cen.mincostScore(5.0, cp(2299, 2300, 0.95), 0.99865);
    try std.testing.expect(miss > cen.INFEASIBLE);
    try std.testing.expect(cen.mincostScore(1.0, cp(2290, 2300, 0.95), 0.99865) > miss);
    for ([_]u64{ 0, 1, 2, std.math.maxInt(u64) }) |s| {
        try std.testing.expect(cen.verifySeed(s) != s);
        try std.testing.expect(cen.verifySeed(s) != cen.verifySeed(s +% 1));
    }
    var jobs = run.Jobs.init(gpa);
    defer jobs.deinit(gpa);
    var err: run.PlanError = .{};
    const m: u32 = 1000;
    for ([_][]const u8{ "ff", "tt", "ss" }) |corner| for (0..m) |s| {
        const j = try jobs.pushRow(gpa, .{ .corner = corner, .sample = @intCast(s) }, &err);
        const fail = std.mem.eql(u8, corner, "ss") and s % 7 == 0;
        try jobs.setState(gpa, j, if (fail) .failed else .done);
    };
    var res = try run.Results.fromColumns(gpa, @splat(1), 0, 0, 0);
    defer res.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const all = try cen.samplePasses(arena.allocator(), &jobs, &res, .{ 0, jobs.len() });
    try std.testing.expectEqual([2]u32{ m - (m + 6) / 7, m }, all);
    const one = try cen.samplePasses(arena.allocator(), &jobs, &res, .{ 0, m });
    try std.testing.expectEqual([2]u32{ m, m }, one);
}

/// The synthetic simulator: a job's (f, g), or null to fail it.
const Sim = *const fn (a: std.mem.Allocator, jobs: *const run.Jobs, j: u32) ?[2]f64;

/// A job's value of var `name` (a number or the Monte Carlo expression) evaluated.
fn varOf(a: std.mem.Allocator, jobs: *const run.Jobs, j: u32, name: []const u8) f64 {
    const t = jobs.assigned(j, name).?;
    return (run.plan.constValue(a, t) catch unreachable).ok;
}

fn raw(a: std.mem.Allocator, f: f64, g: f64) ![]const u8 {
    var b1: [text.float.display_max]u8 = undefined;
    var b2: [text.float.display_max]u8 = undefined;
    return std.fmt.allocPrint(a, "Title: t\nPlotname: Transient Analysis\nFlags: real\n" ++
        "No. Variables: 3\nNo. Points: 1\nVariables:\n 0 time time\n 1 v(f) voltage\n" ++
        " 2 v(g) voltage\nValues:\n0 0\n {s}\n {s}\n", .{
        text.float.formatDisplay(&b1, f),
        text.float.formatDisplay(&b2, g),
    });
}

/// One finished optimize run: the optimizer, its jobs, and the evaluation dump in the golden
/// format.
const Ran = struct {
    o: OptRun,
    jobs: run.Jobs,
    dump: []const u8,

    fn deinit(r: *Ran) void {
        r.o.deinit(gpa);
        r.jobs.deinit(gpa);
    }
};

fn optimize(
    a: std.mem.Allocator,
    tag: []const u8,
    vars: []const u8,
    records: []const u8,
    sim: Sim,
) !Ran {
    const bench = try std.fmt.allocPrint(
        a,
        "schemify 1 shbench\n\n{s}\n{s}\noutput f \"v(f)\"\noutput g \"v(g)\"\n",
        .{ vars, records },
    );
    var why: std.ArrayList(u8) = .empty;
    const d = try a.create(doc.Document);
    d.* = try doc.Document.fromText(gpa, bench, 7, &why);
    defer d.deinit(gpa);
    var err: run.PlanError = .{};
    const plan = try run.plan.read(a, d, &err);
    const sizes = std.mem.startsWith(u8, tag, "sizes");
    const how: run.opt_run.Options = if (sizes) .{ .sizes = true, .enough = 0.2 } else .{};
    var o = try OptRun.init(gpa, a, &plan, "o", how, &err);
    errdefer o.deinit(gpa);
    var jobs = run.Jobs.init(gpa);
    errdefer jobs.deinit(gpa);
    var results = try run.Results.init(gpa, &plan, @splat(7));
    defer results.deinit(gpa);
    for (0..100_000) |_| {
        if (o.done()) break;
        const c: run.opt_run.Ctx = .{
            .gpa = gpa,
            .a = a,
            .plan = &plan,
            .jobs = &jobs,
            .err = &err,
        };
        if (o.finished(&jobs)) |p| beside(&o, tag, varOf(a, &jobs, p[0], "R"));
        const r = try o.step(c, &results) orelse continue;
        try std.testing.expectEqual(o.jobsPerCandidate(), r[1] - r[0]);
        for (r[0]..r[1]) |ju| {
            const j: u32 = @intCast(ju);
            if (sim(a, &jobs, j)) |out| {
                try run.record.record(&results, gpa, &plan, &jobs, j, try raw(a, out[0], out[1]));
            } else try results.fail(gpa, &jobs, j, "simulator failed");
            try std.testing.expect(jobs.state.items[j].finished());
        }
    }
    try std.testing.expect(o.done());
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "# {s} {d} {d}\n", .{ tag, o.opt.evaluationCount(), jobs.len() });
    for (0..o.opt.evaluationCount()) |iu| {
        const i: u32 = @intCast(iu);
        const e = o.opt.eval(i).?;
        try out.print(a, "{d}", .{o.evalJob(i)});
        for (e.params) |x| try out.print(a, " {x:0>16}", .{@as(u64, @bitCast(x))});
        try out.appendSlice(a, " :");
        for (e.objectives) |x| try out.print(a, " {x:0>16}", .{@as(u64, @bitCast(x))});
        try out.print(a, " = {x:0>16}\n", .{@as(u64, @bitCast(e.score))});
    }
    switch (o.verify) {
        .done => |v| try out.print(
            a,
            "verify {d} {d} {x:0>16}\n",
            .{ v.pass, v.total, @as(u64, @bitCast(v.low)) },
        ),
        else => {},
    }
    return .{ .o = o, .jobs = jobs, .dump = out.items };
}

/// What the bench does not say of a finished candidate at R = `x`. The `region` runs: a device is
/// in triode below 3, by as much as is missing. The `sizes` runs: R is 10 at most, and not measured
/// past 500.
fn beside(o: *OptRun, tag: []const u8, x: f64) void {
    if (std.mem.startsWith(u8, tag, "region")) {
        o.region = if (x < 3) .{ .state = .triode, .depth = 3 - x } else .{ .state = .ok };
    }
    if (!std.mem.startsWith(u8, tag, "sizes")) return;
    o.outside = .{ .slack = if (x > 500) -std.math.inf(f64) else (10 - x) / 10, .name = "area" };
}

const r10 = "var R 1\n  min 0\n  max 10\n";
const rn = "var R 1\n  min 0\n  max 10\nvar N 0\n  dist gauss 1\n";

fn fg(a: std.mem.Allocator, jobs: *const run.Jobs, j: u32) ?[2]f64 {
    const r = varOf(a, jobs, j, "R");
    return .{ (r - 1) * (r - 1), (r - 4) * (r - 4) };
}

fn byCorner(a: std.mem.Allocator, jobs: *const run.Jobs, j: u32) ?[2]f64 {
    const r = varOf(a, jobs, j, "R");
    const c = jobs.cornerOf(j).?;
    if (std.mem.eql(u8, c, "a")) return .{ (r - 1) * (r - 1), 0 };
    if (r > 5.0) return null;
    return .{ (r - 3) * (r - 3), 0 };
}

fn centered(a: std.mem.Allocator, jobs: *const run.Jobs, j: u32) ?[2]f64 {
    const d: f64 = if (std.mem.eql(u8, jobs.cornerOf(j).?, "a")) -1 else 1;
    return .{ varOf(a, jobs, j, "R") + d, 0 };
}

fn costYield(a: std.mem.Allocator, jobs: *const run.Jobs, j: u32) ?[2]f64 {
    const r = varOf(a, jobs, j, "R");
    return .{ r, r + varOf(a, jobs, j, "N") };
}

const weights_rec = "optimize o\n  goal f min weight 3\n  goal g min\n  vary R\n  budget 200\n";
const points_rec = "config x\n  order spice\nconfig y\n  order spice\n\ncorner a\ncorner b\n\n" ++
    "optimize o\n  goal f min\n  vary R\n  config x\n  config y\n  corner a\n  corner b\n" ++
    "  budget 200\n";
const maximin_rec = "corner a\ncorner b\n\noptimize o\n  algo maximin\n  vary R\n  corner a\n" ++
    "  corner b\n  budget 200\n\nspec f\n  min 2\n  max 8\n";
const mincost_rec = "montecarlo m\n  samples 200\n  seed 5\n\noptimize o\n  algo mincost\n" ++
    "  goal f min\n  vary R\n  yield 0.9 0.95\n  budget 120\n\nspec g\n  min 3\n";

test "opt run: weights, the worst case over configs x corners, failed candidates" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var w = try optimize(a, "weights", r10, weights_rec, fg);
    defer w.deinit();
    const best = w.o.opt.best().?;
    try std.testing.expect(@abs(best.params[0] - 1.75) < 1e-3);
    try std.testing.expect(@abs(best.score - 6.75) < 1e-5);
    try std.testing.expectEqual(1, w.o.jobsPerCandidate());
    try std.testing.expect(w.jobs.configOf(0) == null and w.jobs.cornerOf(0) == null);
    var p = try optimize(a, "points", r10, points_rec, byCorner);
    defer p.deinit();
    try std.testing.expectEqual(4, p.o.jobsPerCandidate());
    const want = [_][2][]const u8{ .{ "x", "a" }, .{ "x", "b" }, .{ "y", "a" }, .{ "y", "b" } };
    for (want, 0..) |c, j| {
        try std.testing.expectEqualStrings(c[0], p.jobs.configOf(@intCast(j)).?);
        try std.testing.expectEqualStrings(c[1], p.jobs.cornerOf(@intCast(j)).?);
    }
    const pb = p.o.opt.best().?;
    try std.testing.expect(@abs(pb.params[0] - 2.0) < 1e-3 and @abs(pb.score - 1.0) < 1e-3);
    try std.testing.expectEqual(p.o.evalJob(pb.index), p.o.bestJob().?);
    for (0..p.o.opt.evaluationCount()) |i| {
        const e = p.o.opt.eval(@intCast(i)).?;
        if (e.params[0] > 5.0) try std.testing.expectEqual(optimizer.UNEVALUATED, e.score);
    }
}

test "opt run: sizes go in ratios and three digits, to what the bench and others ask, then stop" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const vars = "var R 900\n  min 1\n  max 1000\n";
    const rec = "corner a\ncorner b\n\noptimize o\n  algo maximin\n  vary R\n  corner a\n" ++
        "  corner b\n  budget 200\n\nspec f\n  min 4\n";
    var s = try optimize(a, "sizes", vars, rec, centered);
    defer s.deinit();
    const n = s.o.opt.evaluationCount();
    try std.testing.expect(n < 40); // of 200: it stopped at the first that is enough
    const p = s.o.opt.params[0];
    const last = s.o.opt.eval(n - 1).?;
    const r = p.value(last.params[0]);
    try std.testing.expect(r >= 5.8 and r <= 8);
    try std.testing.expectEqual(r, varOf(a, &s.jobs, s.o.evalJob(n - 1), "R"));
    try std.testing.expectEqual(n - 1, s.o.bestFeasible().?);
    // What was not measured elsewhere is a failed candidate, and says whose it is.
    try std.testing.expectEqual(900, varOf(a, &s.jobs, 0, "R"));
    try std.testing.expectEqual(optimizer.UNEVALUATED, s.o.opt.eval(0).?.score);
    try std.testing.expectEqualStrings("area", s.o.checks.items[0].outside);
    try std.testing.expectEqual(1.23e-5, optimizer.threeDigits(1.2349e-5));
    try std.testing.expectEqual(0.5, optimizer.Param.ofSize("l", 0.5, 2, 1).value(@log(0.5)));
}

test "opt run: maximin centers, mincost keeps its yield bound and verifies" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var mm = try optimize(a, "maximin", rn, maximin_rec, centered);
    defer mm.deinit();
    const b = mm.o.opt.best().?;
    try std.testing.expect(@abs(b.params[0] - 3.8) < 1e-3 and @abs(b.score + 0.4) < 1e-4);
    try std.testing.expect(mm.o.verify == .none);
    var mc = try optimize(a, "mincost", rn, mincost_rec, costYield);
    defer mc.deinit();
    try std.testing.expectEqual(200, mc.o.jobsPerCandidate());
    var n: [200]f64 = undefined;
    for (&n, 0..) |*x, j| x.* = varOf(a, &mc.jobs, @intCast(j), "N");
    try std.testing.expectEqual(n[17], varOf(a, &mc.jobs, mc.o.evalJob(5) + 17, "N"));
    std.sort.pdq(f64, &n, {}, std.sort.asc(f64));
    var need: u32 = 0;
    while (cp(need, 200, 0.95) < 0.9) need += 1;
    const threshold = 3.0 - n[200 - need];
    const best = mc.o.opt.best().?;
    try std.testing.expect(best.params[0] >= threshold - 1e-12);
    try std.testing.expect(best.params[0] - threshold < 0.05);
    try std.testing.expect(@abs(best.score - best.params[0]) < 1e-12);
    const v = mc.o.verify.done;
    try std.testing.expectEqual(200, v.total);
    const start = mc.jobs.len() - 200;
    var recount: u32 = 0;
    for (start..mc.jobs.len()) |j| {
        const x = varOf(a, &mc.jobs, @intCast(j), "R") + varOf(a, &mc.jobs, @intCast(j), "N");
        recount += @intFromBool(x >= 3.0);
    }
    try std.testing.expectEqual(recount, v.pass);
    try std.testing.expectEqual(cp(v.pass, 200, 0.95), v.low);
}

fn refusal(a: std.mem.Allocator, bench: []const u8) ![]const u8 {
    var why: std.ArrayList(u8) = .empty;
    var d = try doc.Document.fromText(gpa, bench, 7, &why);
    defer d.deinit(gpa);
    var err: run.PlanError = .{};
    const plan = try run.plan.read(a, &d, &err);
    if (OptRun.init(gpa, a, &plan, "o", .{}, &err)) |o| {
        var x = o;
        x.deinit(gpa);
        return error.TestUnexpectedResult;
    } else |e| try std.testing.expectEqual(error.Plan, e);
    return err.detail;
}

test "opt run: maximin without specs and mincost without its parts are refused" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const mm = try refusal(a, "schemify 1 shbench\n\nvar R 1\n  min 0\n  max 10\n\n" ++
        "optimize o\n  algo maximin\n  vary R\n\noutput f \"v(f)\"\n");
    try std.testing.expect(std.mem.indexOf(u8, mm, "specs") != null);
    const base = "schemify 1 shbench\n\nvar R 1\n  min 0\n  max 10\n\noutput f \"v(f)\"\n" ++
        "spec f\n  min 1\n\n";
    const cases = [_][2][]const u8{
        .{ "optimize o\n  algo mincost\n  goal f min\n  vary R\n", "yield" },
        .{ "optimize o\n  algo mincost\n  goal f min\n  vary R\n  yield 0.9\n", "montecarlo" },
        .{ "montecarlo m\n  samples 4\n\noptimize o\n  algo mincost\n  goal f max\n  vary R\n" ++
            "  yield 0.9\n", "one goal" },
    };
    for (cases) |c| {
        const got = try refusal(a, try std.fmt.allocPrint(a, "{s}{s}", .{ base, c[0] }));
        try std.testing.expect(std.mem.indexOf(u8, got, c[1]) != null);
    }
}

test "golden: every evaluation's bits equal the golden" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    const runs = [_]struct { []const u8, []const u8, []const u8, Sim }{
        .{ "weights", r10, weights_rec, fg },
        .{ "unit", r10, "optimize o\n  goal f min\n  goal g min\n  vary R\n  budget 200\n", fg },
        .{ "random", r10, "optimize o\n  algo random\n  goal f min\n  goal g min\n  vary R\n" ++
            "  budget 60\n  seed 9\n", fg },
        .{ "points", r10, points_rec, byCorner },
        .{ "maximin", rn, maximin_rec, centered },
        .{ "mincost", rn, mincost_rec, costYield },
    };
    for (runs) |r| {
        var x = try optimize(a, r[0], r[1], r[2], r[3]);
        defer x.deinit();
        try out.appendSlice(a, x.dump);
    }
    try std.testing.expectEqualStrings(try fixture(a, "optimize.golden"), out.items);
}

test "opt run: triode is a constraint of the search, a missed spec of the answer" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Unconstrained the best is R = 1.75, in triode.
    var w = try optimize(a, "region", r10, weights_rec, fg);
    defer w.deinit();
    const i = w.o.bestFeasible().?;
    try std.testing.expectEqual(w.o.opt.best().?.index, i);
    try std.testing.expect(@abs(w.o.opt.eval(i).?.params[0] - 3) < 1e-2);
    try std.testing.expectEqual(run.opt_run.Region.State.triode, w.o.checks.items[0].region);
    try std.testing.expect(!w.o.checks.items[0].feasible);
    // f = (R - 1)^2 <= 1 holds only in triode: nothing is feasible, the spec binds.
    const tight = weights_rec ++ "\nspec f\n  max 1\n";
    var n = try optimize(a, "region none", r10, tight, fg);
    defer n.deinit();
    try std.testing.expectEqual(@as(?u32, null), n.o.bestFeasible());
    const c = n.o.checks.items[n.o.opt.best().?.index];
    try std.testing.expect(c.slack < 0 and c.spec == 0);
    // Without the region the same bench has a feasible best that is not the lowest score.
    var f = try optimize(a, "free", r10, weights_rec ++ "\nspec f\n  max 0.25\n", fg);
    defer f.deinit();
    const b = f.o.bestFeasible().?;
    try std.testing.expect(b != f.o.opt.best().?.index);
    try std.testing.expect(f.o.opt.eval(b).?.params[0] <= 1.5);
}
