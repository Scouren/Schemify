//! Plan reading and expansion: the RC bench reads into a plan, records that cannot run are refused
//! with the texts, expansion is the ordered product (a seeded loop over random plans in place of
//! proptest), Monte Carlo assignments follow their distribution. Fixtures: tests/fixtures/run (run
//! from the repo root).
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const doc = @import("../doc/doc.zig");
const expr = @import("../expr/expr.zig");
const run = @import("run.zig");

const gpa = std.testing.allocator;
const Plan = run.Plan;

/// Reads fixture `name` under tests/fixtures/run.
pub fn fixture(a: std.mem.Allocator, name: []const u8) ![]u8 {
    const path = try std.fmt.allocPrint(a, "tests/fixtures/run/{s}", .{name});
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, a, .limited(1 << 20));
}

fn readPlan(a: std.mem.Allocator, bench: []const u8, d: *doc.Document, err: *run.PlanError) !Plan {
    var why: std.ArrayList(u8) = .empty;
    d.* = try doc.Document.fromText(gpa, bench, 7, &why);
    return run.plan.read(a, d, err);
}

test "bench records read into a plan" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var d: doc.Document = undefined;
    var err: run.PlanError = .{};
    const p = try readPlan(a, try fixture(a, "rc/tb.shbench"), &d, &err);
    defer d.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), p.vars.len);
    try std.testing.expectEqual(@as(usize, 1), p.dists.len);
    try std.testing.expectEqual(run.plan.DistKind.gauss, p.dists[0].kind);
    try std.testing.expectEqualStrings("ff", p.corners[0].name);
    try std.testing.expectEqualStrings("tt", p.corners[1].name);
    try std.testing.expectEqualStrings("2k", p.sweeps[0].values[1]);
    try std.testing.expectEqual(@as(u32, 4), p.montecarlos[0].samples);
    try std.testing.expectEqual(@as(u64, 11), p.montecarlos[0].seed);
    try std.testing.expectEqual(@as(u32, 40), p.optimizes[0].budget);
    try std.testing.expectEqualStrings("tau", p.outputs[0].name);
    try std.testing.expectEqualStrings("v1m", p.outputs[1].name);
    try std.testing.expectEqualStrings("tt", p.default_corner.?);
}

fn readErr(extra: []const u8) ![]const u8 {
    const S = struct {
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    };
    const a = S.arena.allocator();
    const bench = try std.fmt.allocPrint(
        a,
        "schemify 1 shbench\n\nvar R 1k\n  min 1\n  max 9k\n\n{s}",
        .{extra},
    );
    var d: doc.Document = undefined;
    var err: run.PlanError = .{};
    _ = readPlan(a, bench, &d, &err) catch |e| {
        d.deinit(gpa);
        try std.testing.expectEqual(error.Plan, e);
        return std.fmt.allocPrint(a, "{s}: {s}", .{ err.record, err.detail });
    };
    d.deinit(gpa);
    return error.TestUnexpectedResult;
}

fn expectRefused(extra: []const u8, want: []const u8) !void {
    const got = try readErr(extra);
    if (std.mem.indexOf(u8, got, want) == null) {
        std.debug.print("`{s}` lacks `{s}`\n", .{ got, want });
        return error.TestUnexpectedResult;
    }
}

test "records that cannot run are refused" {
    try expectRefused("sweep s\n  values 1 2\n", "no `var`");
    try expectRefused("sweep s\n  var R\n  values 1\n  lin 1 2 3\n", "exactly one");
    try expectRefused("sweep s\n  var R\n  log 0 1 3\n", "nonzero");
    try expectRefused("montecarlo m\n  seed 1\n", "no `samples`");
    try expectRefused("montecarlo m\n  samples 0\n", "count");
    try expectRefused("optimize o\n  goal x min\n  vary R\n", "no output");
    try expectRefused("output x \"v(a\"\n\nspec y\n", "output x");
    try expectRefused("output x \"1\"\n\nspec y\n", "names no output");
    const opt = "corner tt\n  set R 2k\n\noptimize o\n{s}  vary R\n\noutput x \"1\"\n";
    var buf: [256]u8 = undefined;
    const cases = [_][2][]const u8{
        .{ "  goal x min 2\n", "weight <w>" },
        .{ "  goal x target\n", "weight <w>" },
        .{ "  goal x min weight 0\n", "positive" },
        .{ "  goal x min weight -1\n", "positive" },
        .{ "  goal x min weight w\n", "weight" },
        .{ "  goal x min\n  corner ss\n", "no corner `ss`" },
        .{ "  goal x min\n  config b\n", "no config `b`" },
    };
    for (cases) |c| try expectRefused(try std.fmt.bufPrint(&buf, opt, .{c[0]}), c[1]);
    try expectRefused("var Q 1\n  dist gauss 0.1*Q\n", "cannot reference");
}

fn names(a: std.mem.Allocator, prefix: []const u8, n: usize) ![]const []const u8 {
    const out = try a.alloc([]const u8, n);
    for (out, 0..) |*o, k| o.* = try std.fmt.allocPrint(a, "{s}{d}", .{ prefix, k });
    return out;
}

/// The `plan()` helper: configs, corners (each setting v0), sweeps, one MC record.
fn synthPlan(
    a: std.mem.Allocator,
    nc: usize,
    nk: usize,
    sweeps: []const usize,
    samples: u32,
    dists: usize,
) !Plan {
    const corners = try a.alloc(run.plan.Corner, nk);
    for (corners, 0..) |*c, k| {
        const sets = try a.alloc(run.plan.Assignment, 1);
        sets[0] = .{ .name = "v0", .value = try std.fmt.allocPrint(a, "{d}00", .{k}) };
        c.* = .{ .name = try std.fmt.allocPrint(a, "k{d}", .{k}), .sets = sets };
    }
    const sw = try a.alloc(run.plan.Sweep, sweeps.len);
    for (sw, sweeps, 0..) |*s, n, i| s.* = .{
        .name = try std.fmt.allocPrint(a, "s{d}", .{i}),
        .var_name = try std.fmt.allocPrint(a, "w{d}", .{i}),
        .values = try names(a, "", n),
    };
    const mcs = try a.alloc(run.plan.MonteCarlo, 1);
    mcs[0] = .{ .name = "mc", .samples = @max(samples, 1), .seed = 5 };
    const vars = try a.alloc(run.plan.Var, dists);
    const ds = try a.alloc(run.plan.Dist, dists);
    for (vars, ds, 0..) |*v, *d, k| {
        const n = try std.fmt.allocPrint(a, "v{d}", .{k});
        v.* = .{ .name = n, .expr = "1k", .min = null, .max = null };
        d.* = .{ .var_name = n, .kind = .gauss, .spread = "10", .rel = false };
    }
    return .{
        .configs = try names(a, "cfg", nc),
        .corners = corners,
        .sweeps = sw,
        .montecarlos = mcs,
        .vars = vars,
        .dists = ds,
    };
}

test "expansion is the ordered product" {
    var prng: std.Random.DefaultPrng = .init(64);
    const rnd = prng.random();
    for (0..64) |_| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const nc = rnd.uintLessThan(usize, 3);
        const nk = rnd.uintLessThan(usize, 3);
        const sweeps = try a.alloc(usize, rnd.uintLessThan(usize, 3));
        for (sweeps) |*s| s.* = 1 + rnd.uintLessThan(usize, 3);
        const samples = rnd.uintLessThan(u32, 4);
        const dists = rnd.uintLessThan(usize, 3);
        const p = try synthPlan(a, nc, nk, sweeps, samples, dists);
        const over = [_]run.plan.Assignment{.{ .name = "cli", .value = "42" }};
        const sel: run.Select = .{
            .configs = p.configs,
            .corners = try names(a, "k", nk),
            .sweeps = try names(a, "s", sweeps.len),
            .montecarlo = if (samples > 0) "mc" else null,
            .overrides = &over,
        };
        var jobs = run.Jobs.init(gpa);
        defer jobs.deinit(gpa);
        var err: run.PlanError = .{};
        try run.jobs.expand(gpa, a, &p, sel, &jobs, &err);
        const ns: u32 = if (samples > 0) samples else 1;
        var points: usize = 1;
        for (sweeps) |s| points *= s;
        try std.testing.expectEqual(@max(nc, 1) * @max(nk, 1) * points * ns, jobs.len());
        var j: u32 = 0;
        for (0..@max(nc, 1)) |c| for (0..@max(nk, 1)) |k| for (0..points) |flat| for (0..ns) |s| {
            try std.testing.expectEqual(nc > 0, jobs.configOf(j) != null);
            if (nc > 0) try std.testing.expectEqualStrings(p.configs[c], jobs.configOf(j).?);
            if (nk > 0) try std.testing.expectEqualStrings(sel.corners[k], jobs.cornerOf(j).?);
            const mc = samples > 0;
            try std.testing.expectEqual(
                if (mc) @as(u32, @intCast(s)) else run.limits.NO_SAMPLE,
                jobs.sample.items[j],
            );
            try std.testing.expectEqual(
                if (mc) run.mc.simSeed(5, @intCast(s)) else null,
                jobs.seedOf(j),
            );
            const r = jobs.assignRange(j);
            const nd: usize = if (mc) dists else 0;
            try std.testing.expectEqual(sweeps.len + nd + 1, r[1] - r[0]);
            var rest = flat;
            var i = sweeps.len;
            while (i > 0) {
                i -= 1;
                const x = jobs.assignment(r[0] + @as(u32, @intCast(i)));
                var b: [8]u8 = undefined;
                try std.testing.expectEqualStrings(
                    try std.fmt.bufPrint(&b, "{d}", .{rest % sweeps[i]}),
                    x.value,
                );
                rest /= sweeps[i];
            }
            for (0..nd) |d| {
                const x = jobs.assignment(r[0] + @as(u32, @intCast(sweeps.len + d)));
                var b: [16]u8 = undefined;
                const base = if (d == 0 and nk > 0) try std.fmt.bufPrint(
                    &b,
                    "({d}00)",
                    .{k},
                ) else "(1k)";
                try std.testing.expect(std.mem.startsWith(u8, x.value, base));
            }
            try std.testing.expectEqualStrings("42", jobs.assignment(r[1] - 1).value);
            j += 1;
        };
        try std.testing.expectEqual(j, jobs.len());
    }
}

test "monte carlo assignments follow the declared distribution" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const n = 8000;
    var p = try synthPlan(a, 0, 0, &.{}, n, 0);
    p.vars = &.{.{ .name = "R", .expr = "1k", .min = null, .max = null }};
    const kinds = [_]struct { run.plan.DistKind, []const u8, bool }{
        .{ .gauss, "50", false },
        .{ .gauss, "0.05", true },
        .{ .uniform, "100", false },
    };
    for (kinds) |kd| {
        p.dists = &.{.{ .var_name = "R", .kind = kd[0], .spread = kd[1], .rel = kd[2] }};
        var jobs = run.Jobs.init(gpa);
        defer jobs.deinit(gpa);
        var err: run.PlanError = .{};
        try run.jobs.expand(gpa, a, &p, .{ .montecarlo = "mc" }, &jobs, &err);
        var sum: f64 = 0;
        var sq: f64 = 0;
        for (0..n) |j| {
            const x = (try run.plan.constValue(a, jobs.assigned(@intCast(j), "R").?)).ok;
            sum += x;
            sq += x * x;
        }
        const m = sum / n;
        const sd = @sqrt((sq - n * m * m) / (n - 1));
        const want: f64 = if (kd[0] == .uniform) 100.0 / @sqrt(3.0) else 50;
        try std.testing.expect(@abs(m - 1000) < 5.0 * want / @sqrt(@as(f64, n)));
        try std.testing.expect(@abs(sd - want) < 0.05 * want);
    }
}

test "sortByName is stable" {
    const Row = struct { name: []const u8, k: u8 };
    var v = [_]Row{
        .{ .name = "b", .k = 0 },
        .{ .name = "a", .k = 1 },
        .{ .name = "b", .k = 2 },
        .{ .name = "a", .k = 3 },
    };
    run.plan.sortByName(Row, &v);
    try std.testing.expectEqual(@as(u8, 1), v[0].k);
    try std.testing.expectEqual(@as(u8, 3), v[1].k);
    try std.testing.expectEqual(@as(u8, 0), v[2].k);
    try std.testing.expectEqual(@as(u8, 2), v[3].k);
}

test "constants and counts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(@as(f64, 2000), (try run.plan.constValue(a, "2*1k")).ok);
    try std.testing.expect((try run.plan.constValue(a, "R")) == .err);
    try std.testing.expect((try run.plan.constValue(a, "1 +")) == .err);
    try std.testing.expectEqual(@as(u32, 3), (try run.plan.parseCount(a, "3", 3)).ok);
    try std.testing.expect((try run.plan.parseCount(a, "0", 3)) == .err);
    try std.testing.expect((try run.plan.parseCount(a, "4", 3)) == .err);
    try std.testing.expect((try run.plan.parseCount(a, "1e2", 300)) == .err);
}

test "goal errors rank lower as better" {
    try std.testing.expectEqual(@as(f64, 2), (run.plan.Goal{ .min = {} }).err(2));
    try std.testing.expectEqual(@as(f64, -2), (run.plan.Goal{ .max = {} }).err(2));
    try std.testing.expectEqual(@as(f64, 2), (run.plan.Goal{ .target = 3 }).err(1));
    try std.testing.expectEqual(@as(f64, 2), (run.plan.Goal{ .target = 3 }).err(5));
}

test "an op() signal the results know no device for is an error row, never a crash" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var d: doc.Document = undefined;
    var err: run.PlanError = .{};
    const plan = try readPlan(a, "schemify 1 shbench\n\noutput g \"op(M1, gm)\"\n", &d, &err);
    defer d.deinit(gpa);
    var jobs = run.Jobs.init(a);
    try run.jobs.expand(a, a, &plan, .{}, &jobs, &err);
    var r = try run.Results.init(a, &plan, @splat(0));
    r.ops = &.{};
    const raw = "Title: t\nPlotname: Operating Point\nFlags: real\nNo. Variables: 1\n" ++
        "No. Points: 1\nVariables:\n 0 v(out) voltage\nValues:\n0 1.8\n";
    try run.record.record(&r, a, &plan, &jobs, 0, raw);
    try std.testing.expect(r.valueOf(0, 0) == null);
    const msg = r.error_message.items[0];
    try std.testing.expect(std.mem.indexOf(u8, msg, "run it again") != null);
}

/// The same wave in an AC and a transient analysis.
const TWO_PLOTS = "Title: t\nPlotname: AC Analysis\nFlags: complex\nNo. Variables: 2\n" ++
    "No. Points: 2\nVariables:\n 0 frequency frequency\n 1 v(out) voltage\nValues:\n" ++
    "0 1,0\n 100,0\n1 10,0\n 50,0\n" ++
    "Title: t\nPlotname: Transient Analysis\nFlags: real\nNo. Variables: 2\nNo. Points: 2\n" ++
    "Variables:\n 0 time time\n 1 v(out) voltage\nValues:\n0 0\n 0.5\n1 1\n 0.9\n";

fn twoPlotBench(a: std.mem.Allocator, code: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "schemify 1 shbench\n\noutput a0 \"ymax(mag(v(out)))\"\n" ++
        "output end \"at(v(out), 1)\"\n\ncode ana spice\n" ++
        "  | .ac dec 1 1 10\n  | .tran 1 1\n{s}", .{code});
}

test "an output over a wave two analyses have is an error naming them, until its bench says which" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const both = "  | *@ plot a0 ac\n  | *@ plot end tran\n";
    for ([_][]const u8{ "", both, "  | *@ plot a0 0\n" }, 0..) |code, k| {
        var d: doc.Document = undefined;
        var err: run.PlanError = .{};
        const plan = try readPlan(a, try twoPlotBench(a, code), &d, &err);
        defer d.deinit(gpa);
        var js = run.Jobs.init(a);
        const j = try js.push(a, .{}, &err);
        js.state.items[j] = .running;
        var res = try run.Results.init(a, &plan, @splat(0));
        try run.record.record(&res, a, &plan, &js, j, TWO_PLOTS);
        try std.testing.expectEqual(@as(?f64, if (k == 0) null else 100), res.valueOf(j, 0));
        try std.testing.expectEqual(@as(?f64, if (k == 1) 0.9 else null), res.valueOf(j, 1));
        if (k != 0) continue;
        const why = res.error_message.items[0];
        for ([_][]const u8{ "v(out)", "0 AC Analysis", "1 Transient Analysis", "*@ plot a0" }) |w| {
            try std.testing.expect(std.mem.indexOf(u8, why, w) != null);
        }
    }
    for ([_][2][]const u8{
        .{ "  | *@ plot nope ac\n", "plot nope" },
        .{ "  | *@ plot a0\n", "plot a0" },
    }) |c| {
        var d: doc.Document = undefined;
        var err: run.PlanError = .{};
        const text = try twoPlotBench(a, c[0]);
        try std.testing.expectError(error.Plan, readPlan(a, text, &d, &err));
        defer d.deinit(gpa);
        try std.testing.expectEqualStrings(c[1], err.record);
    }
}
