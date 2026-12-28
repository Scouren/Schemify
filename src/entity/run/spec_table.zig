//! The spec table of a run: per bench spec its unit, its bounds, its value at the nominal corner
//! and at the worst job, the margin there and the verdict. What has no measurement says so: a
//! spec that any job could not measure (failed, lost, no value, a bound that does not evaluate)
//! is `unmeasured`, never absent and never a pass; one that a job measured outside its bounds
//! fails whatever the others say. Pure, over the run's tables.
// tidy: allow-file(missing-reserve) at most TABLE_MAX rows, in the caller's arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const expr = @import("../expr/expr.zig");
const limits = @import("limits.zig");
const plan_mod = @import("plan.zig");
const centering = @import("centering.zig");
const Jobs = @import("jobs.zig").Jobs;
const Results = @import("results.zig").Results;

/// What a spec's measurements say.
pub const Verdict = enum {
    fail,
    unmeasured,
    pass,

    /// The table's order: failing, then unmeasured, then passing.
    fn rank(v: Verdict) u8 {
        return @backingInt(v);
    }
};

/// A run's tables, and the done jobs whose raw file is gone.
pub const In = struct {
    plan: *const plan_mod.Plan,
    jobs: *const Jobs,
    results: *const Results,
    lost: []const u32 = &.{},
    /// The jobs the table is of, `[start, end)`; null: every one (a search's best candidate).
    range: ?[2]u32 = null,

    fn jobsOf(in: In) [2]u32 {
        return in.range orelse .{ 0, @intCast(in.jobs.len()) };
    }

    fn measurable(in: In, j: u32) bool {
        assert(j < in.jobs.len());
        return in.jobs.state.items[j] == .done and
            std.mem.indexOfScalar(u32, in.lost, j) == null;
    }
};

/// One spec of the run. `corner` and `job` are the worst measurement's, or the first unmeasured
/// job's when the verdict is `unmeasured`.
pub const Row = struct {
    name: []const u8,
    /// Declared by the bench, else the expression's; null when neither says.
    unit: ?[]const u8,
    /// The spec's index in the plan; null for one the plan does not hold.
    spec: ?u16 = null,
    min: ?f64 = null,
    max: ?f64 = null,
    nominal: ?f64 = null,
    worst: ?f64 = null,
    corner: ?[]const u8 = null,
    job: ?u32 = null,
    margin: ?f64 = null,
    norm_margin: ?f64 = null,
    /// Jobs that measured it, and that did not.
    measured: u32 = 0,
    unmeasured: u32 = 0,
    verdict: Verdict = .unmeasured,
    /// Why the first unmeasured job has no value; "" when unknown or all have one.
    why: []const u8 = "",

    /// The table's order (module header), then the smallest normalized margin.
    pub fn less(_: void, x: Row, y: Row) bool {
        if (x.verdict != y.verdict) return x.verdict.rank() < y.verdict.rank();
        const inf = std.math.inf(f64);
        const nx, const ny = .{ x.norm_margin orelse inf, y.norm_margin orelse inf };
        if (nx != ny) return nx < ny;
        return std.mem.order(u8, x.name, y.name) == .lt;
    }
};

/// One row per spec of the plan, sorted (`Row.less`), in `a`.
pub fn rows(a: Allocator, in: In) !std.ArrayList(Row) {
    assert(in.plan.specs.len <= limits.TABLE_MAX);
    assert(in.results.specs.len == in.plan.specs.len);
    var out: std.ArrayList(Row) = .empty;
    for (0..in.plan.specs.len) |s| try out.append(a, try rowOf(a, in, @intCast(s)));
    std.mem.sort(Row, out.items, {}, Row.less);
    return out;
}

fn rowOf(a: Allocator, in: In, s: u16) !Row {
    const o = in.plan.specs[s].output;
    var r: Row = .{ .name = in.plan.outputs[o].name, .unit = try unitOf(a, in, o), .spec = s };
    const home = nominalJob(in);
    var missing: ?u32 = null;
    var bounds: ?[2]?f64 = null;
    const range = in.jobsOf();
    for (range[0]..range[1]) |k| {
        const j: u32 = @intCast(k);
        const x: ?f64 = if (in.measurable(j)) in.results.valueOf(j, o) else null;
        if (home == j) r.nominal = x;
        const b = try centering.bounds(a, in.plan, in.results, j, s);
        if (bounds == null) bounds = b; // shown when no job measured it
        const m = if (x != null and b != null) centering.margin(x.?, b.?) else null;
        if (m == null) {
            r.unmeasured += 1;
            if (missing == null) missing = j;
            continue;
        }
        r.measured += 1;
        if (r.norm_margin) |n| if (n <= m.?.norm) continue;
        bounds = b;
        r.worst, r.job = .{ x, j };
        r.margin, r.norm_margin = .{ m.?.raw, m.?.norm };
    }
    assert(r.measured + r.unmeasured == range[1] - range[0]);
    if (bounds) |b| r.min, r.max = b;
    if (missing) |j| r.why = whyOf(in, j, o);
    const failed = if (r.norm_margin) |n| n < 0 else false;
    r.verdict = if (failed) .fail else if (missing != null or r.measured == 0)
        .unmeasured
    else
        .pass;
    if (r.verdict == .unmeasured and missing != null) r.job = missing;
    if (r.job) |j| r.corner = in.jobs.cornerOf(j);
    return r;
}

/// The declared unit of output `o`, else its expression's; null when neither is known.
pub fn unitOf(a: Allocator, in: In, o: u16) Allocator.Error!?[]const u8 {
    if (in.plan.outputs[o].unit) |u| return u;
    var buf: [expr.unit.text_max]u8 = undefined;
    const text = in.results.units[o].text(&buf) orelse return null;
    return try a.dupe(u8, text);
}

/// The job of the nominal value: no sample, at the bench's own corner (its first job when it
/// names none).
pub fn nominalJob(in: In) ?u32 {
    const range = in.jobsOf();
    for (range[0]..range[1]) |k| {
        const j: u32 = @intCast(k);
        if (in.jobs.sample.items[j] != limits.NO_SAMPLE) continue;
        const want = in.plan.default_corner orelse return j;
        if (std.mem.eql(u8, in.jobs.cornerOf(j) orelse return j, want)) return j;
    }
    return null;
}

/// Why job `j` has no value of output `o`: its own error row, else the job's.
fn whyOf(in: In, j: u32, o: u16) []const u8 {
    const r = in.results;
    for ([_]u16{ o, limits.JOB_LEVEL }) |want| {
        for (r.error_job.items, r.error_output.items, r.error_message.items) |ej, eo, m| {
            if (ej == j and eo == want) return m;
        }
    }
    if (std.mem.indexOfScalar(u32, in.lost, j) != null) return "its raw file is gone";
    return switch (in.jobs.state.items[j]) {
        .done => "the spec has no bound to judge by",
        else => |s| s.asStr(),
    };
}

/// How many of `table` have each verdict: `{fail, unmeasured, pass}`.
pub fn counts(table: []const Row) [3]u32 {
    var out: [3]u32 = @splat(0);
    for (table) |r| out[r.verdict.rank()] += 1;
    assert(out[0] + out[1] + out[2] == table.len);
    return out;
}

/// The bench's corners that no job of the run is at, in `a`: the table says nothing of them.
pub fn cornersNotRun(a: Allocator, in: In) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (in.plan.corners) |c| {
        for (0..in.jobs.len()) |j| {
            if (in.jobs.cornerOf(@intCast(j))) |x| if (std.mem.eql(u8, x, c.name)) break;
        } else try out.append(a, c.name);
    }
    assert(out.items.len <= in.plan.corners.len);
    return out.items;
}

test "a failed corner, a value of none and a missing bound are unmeasured, never a pass" {
    const t = std.testing;
    const record = @import("record.zig");
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Out = struct { []const u8, []const u8, ?[]const u8 };
    var outputs: [4]plan_mod.Output = undefined;
    for ([_]Out{
        .{ "cr", "cross(v(out), 9)", null },
        .{ "half", "at(v(out), 1) / 2", null },
        .{ "top", "at(v(out), 1)", "mV" },
        .{ "up", "at(v(out), 1)", null },
    }, &outputs) |o, *w| w.* = .{
        .name = o[0],
        .src = o[1],
        .prog = (try plan_mod.compile(a, o[1], .calc)).ok,
        .unit = o[2],
    };
    const bound = struct {
        fn of(al: Allocator, src: []const u8) !expr.Program {
            return (try plan_mod.compile(al, src, .scalar)).ok;
        }
    }.of;
    const specs = [_]plan_mod.Spec{
        .{ .output = 0, .min = try bound(a, "1"), .max = null },
        .{ .output = 1, .min = null, .max = null },
        .{ .output = 2, .min = try bound(a, "1"), .max = try bound(a, "4") },
        .{ .output = 3, .min = try bound(a, "1.5"), .max = null },
    };
    const corners = [_]plan_mod.Corner{
        .{ .name = "ff", .sets = &.{} }, .{ .name = "ss", .sets = &.{} },
        .{ .name = "tt", .sets = &.{} },
    };
    const plan: plan_mod.Plan = .{
        .outputs = &outputs,
        .specs = &specs,
        .corners = &corners,
        .default_corner = "tt",
    };
    var js = Jobs.init(a);
    var res = try Results.init(a, &plan, @splat(0));
    var perr: plan_mod.PlanError = .{};
    for ([_][]const u8{ "tt", "ss" }, [_]f64{ 2, 1 }) |c, top| {
        const j = try js.push(a, .{ .corner = c }, &perr);
        const raw = try std.fmt.allocPrint(a, "Title: t\nPlotname: Transient Analysis\n" ++
            "Flags: real\nNo. Variables: 2\nNo. Points: 2\nVariables:\n 0 time time\n" ++
            " 1 v(out) voltage\nValues:\n0 0\n 0\n1 1\n {d}\n", .{top});
        js.state.items[j] = .running;
        try record.record(&res, a, &plan, &js, j, raw);
    }
    const in: In = .{ .plan = &plan, .jobs = &js, .results = &res };
    var table = (try rows(a, in)).items;
    // `up` fails at ss (1 < 1.5); `cr` and `half` were never measured; `top` passes, just.
    try t.expectEqualSlices(u32, &.{ 1, 2, 1 }, &counts(table));
    const up = table[0];
    try t.expectEqualStrings("up", up.name);
    try t.expectEqualStrings("V", up.unit.?);
    try t.expectEqualStrings("ss", up.corner.?);
    try t.expectEqual(@as(?f64, 2), up.nominal);
    try t.expectEqual(@as(?f64, 1), up.worst);
    try t.expectEqual(@as(?f64, -0.5), up.margin);
    try t.expectApproxEqAbs(-1.0 / 3.0, up.norm_margin.?, 1e-12);
    try t.expectEqualStrings("cr", table[1].name);
    try t.expect(std.mem.indexOf(u8, table[1].why, "no answer") != null);
    try t.expectEqual(@as(?f64, 1), table[1].min);
    try t.expectEqualStrings("half", table[2].name);
    try t.expectEqualStrings("the spec has no bound to judge by", table[2].why);
    try t.expectEqualStrings("mV", table[3].unit.?);
    try t.expectEqual(Verdict.pass, table[3].verdict);
    const gone = try cornersNotRun(a, in);
    try t.expectEqual(@as(usize, 1), gone.len);
    try t.expectEqualStrings("ff", gone[0]);
    // A corner whose job failed is unmeasured: the passing spec is not a pass any more.
    const bad = try js.push(a, .{ .corner = "ff" }, &perr);
    try res.fail(a, &js, bad, "no convergence");
    table = (try rows(a, in)).items;
    const top = for (table) |r| {
        if (std.mem.eql(u8, r.name, "top")) break r;
    } else unreachable;
    try t.expectEqual(Verdict.unmeasured, top.verdict);
    try t.expectEqualStrings("ff", top.corner.?);
    try t.expectEqualStrings("no convergence", top.why);
    try t.expectEqual(@as(u32, 1), top.unmeasured);
    // A failing spec stays failing, with its unmeasured corner counted.
    try t.expectEqual(Verdict.fail, table[0].verdict);
    try t.expectEqual(@as(u32, 1), table[0].unmeasured);
    // A done job whose raw file is gone measures nothing.
    const lost: In = .{ .plan = &plan, .jobs = &js, .results = &res, .lost = &.{ 0, 1 } };
    for ((try rows(a, lost)).items) |r| {
        try t.expectEqual(Verdict.unmeasured, r.verdict);
        try t.expectEqual(@as(?f64, null), r.worst);
    }
}
