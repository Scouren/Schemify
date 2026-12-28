//! The recompute tools against synthetic raw data whose answer is known: runs written through the
//! run entity's own tables with raw files chosen per job, a gate going green on honest data, and a
//! kit file never read.
//!
//! Oracles: the slack and the Clopper-Pearson bound by hand from the chosen values
//! (`(x − min)/|min|`, `0.05^(1/n)`), the expected verdict of each crafted file.

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const json = @import("../../../../entity/json/json.zig");
const doc = @import("../../../../entity/doc/doc.zig");
const elab = @import("../../../../entity/elab/elab.zig");
const expr = @import("../../../../entity/expr/expr.zig");
const platform = @import("../../../platform/platform.zig");
const run_entity = @import("../../../../entity/run/run.zig");
const call = @import("../call.zig");
const Harness = call.Harness;
const Jobs = run_entity.Jobs;

/// The block's bench: two corners, three mismatch records, a mincost yield row at 0.9, one spec.
pub const TB = "schemify 1 shbench\n\nvar R 1k\n  min 100\n  max 10k\n\n" ++
    "corner ss\n  set R 1k\ncorner tt\n  set R 1k\n\n" ++
    "config sch\n  order schematic\nconfig post\n  order pex\n\n" ++
    "montecarlo mc\n  samples 30\n  seed 1\nmontecarlo fresh\n  samples 30\n  seed 9\n" ++
    "montecarlo few\n  samples 20\n  seed 5\n\n" ++
    "optimize area\n  algo mincost\n  goal v1m min\n  vary R\n  yield 0.9\n\n" ++
    "output v1m \"at(v(out), 1m)\"\n\nspec v1m\n  min 0.3\n  max 0.9\n";

/// The block's cell: pins and one width from a lookup.
const AMP = "schemify 1 shcomp\n\npin in in -40 0\npin out out 40 0\n\n" ++
    "param wn \"gmid.w(\\\"nch\\\", 12, 5e-7, 1e-5)\"\n\nimpl sch schematic\n\n" ++
    "inst m00001 dev:nmos\n  at 0 50 R0\n  name M1\n  W wn\n";

const CORNERS = [_][]const u8{ "ss", "tt" };

pub const Raw = *const fn (a: Allocator, jobs: *const Jobs, j: u32) anyerror![]const u8;

pub const Fx = struct {
    arena: std.heap.ArenaAllocator,
    tmp: t.TmpDir,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    h: Harness,
    root: []const u8,

    pub fn init(fx: *Fx) !void {
        fx.arena = .init(t.allocator);
        const a = fx.arena.allocator();
        fx.tmp = t.tmpDir(.{});
        try fx.write("schemify.project", "schemify 1 project\n");
        try fx.write("amp.shcomp", AMP);
        try fx.write("amp_tb.shbench", TB);
        try fx.write(".schemify/tools/flow/gates.records", "gates 1\nblock amp amp.shcomp\n");
        fx.root = try fx.tmp.dir.realPathFileAlloc(t.io, ".", a);
        fx.env = .init(a);
        fx.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &fx.env };
        fx.h = Harness.init(t.allocator, .{ .root = fx.root, .ctx = &fx.ctx }, .{});
    }

    pub fn deinit(fx: *Fx) void {
        fx.h.deinit();
        fx.tmp.cleanup();
        fx.arena.deinit();
    }

    pub fn write(fx: *Fx, rel: []const u8, bytes: []const u8) !void {
        if (std.fs.path.dirname(rel)) |d| try fx.tmp.dir.createDirPath(t.io, d);
        try fx.tmp.dir.writeFile(t.io, .{ .sub_path = rel, .data = bytes });
    }

    fn call(fx: *Fx, tool: []const u8, args: []const u8) ![]const u8 {
        const r = try fx.h.call(fx.arena.allocator(), tool, args);
        if (r != .done) std.debug.print(
            "{s}: {s}\n",
            .{ tool, try r.content(fx.arena.allocator()) },
        );
        return r.done;
    }

    /// `tool` for block `amp` at `gate`: its result object.
    pub fn rc(fx: *Fx, tool: []const u8, g: []const u8) ![]const u8 {
        const args = try std.fmt.allocPrint(
            fx.arena.allocator(),
            "{{\"block\":\"amp\",\"gate\":\"{s}\"}}",
            .{g},
        );
        return fx.call(tool, args);
    }

    fn gate(fx: *Fx, g: []const u8) ![]const u8 {
        return fx.rc("gate.check", g);
    }

    /// Saves run `name` of the bench: the jobs `select` expands, each with the raw file
    /// `raw(jobs, j)` (as the editor saves a run: results file, `bench` sidecar, `<j>/out.raw`).
    pub fn saveRun(fx: *Fx, name: []const u8, select: run_entity.Select, rawOf: Raw) !void {
        const a = fx.arena.allocator();
        const bench = try fx.tmp.dir.readFileAlloc(t.io, "amp_tb.shbench", a, .limited(1 << 20));
        var why: std.ArrayList(u8) = .empty;
        const d = try a.create(doc.Document);
        d.* = try doc.Document.fromText(a, bench, 7, &why);
        var perr: run_entity.PlanError = .{};
        const plan = try run_entity.plan.read(a, d, &perr);
        var jobs = Jobs.init(a);
        try run_entity.jobs.expand(a, a, &plan, select, &jobs, &perr);
        var results = try run_entity.Results.init(a, &plan, @splat(0));
        for (0..jobs.len()) |k| {
            const j: u32 = @intCast(k);
            const text = try rawOf(a, &jobs, j);
            try fx.write(
                try std.fmt.allocPrint(a, ".schemify/runs/{s}/{d}/out.raw", .{ name, j }),
                text,
            );
            try run_entity.record.record(&results, a, &plan, &jobs, j, text);
        }
        var out: std.ArrayList(u8) = .empty;
        try run_entity.results_file.write(a, &jobs, &results, &out);
        try fx.write(try std.fmt.allocPrint(a, ".schemify/runs/{s}/results", .{name}), out.items);
        try fx.write(try std.fmt.allocPrint(a, ".schemify/runs/{s}/bench", .{name}), "amp_tb\n");
    }
};

pub fn has(hay: []const u8, needle: []const u8) bool {
    const ok = std.mem.indexOf(u8, hay, needle) != null;
    if (!ok) std.debug.print("missing {s} in {s}\n", .{ needle, hay });
    return ok;
}

fn numOf(a: Allocator, text: []const u8, path: []const []const u8) !f64 {
    var tree: json.Tree = .empty;
    var n = (try json.parse(&tree, a, text)).ok;
    for (path) |k| {
        n = if (std.fmt.parseInt(usize, k, 10)) |i| tree.items(n)[i] else |_| tree.get(n, k).?;
    }
    return tree.asNum(n).?;
}

/// An ASCII raw file: a transient with `names` after `time`, one row per point.
pub fn raw(a: Allocator, names: []const []const u8, rows: []const []const f64) ![]const u8 {
    var s: std.ArrayList(u8) = .empty;
    try s.print(a, "Title: t\nPlotname: Transient Analysis\nFlags: real\nNo. Variables: {d}\n" ++
        "No. Points: {d}\nVariables:\n 0 time time\n", .{ names.len + 1, rows.len });
    for (names, 1..) |n, i| try s.print(
        a,
        " {d} {s} {s}\n",
        .{ i, n, if (std.mem.startsWith(u8, n, "i(")) "current" else "voltage" },
    );
    try s.appendSlice(a, "Values:\n");
    for (rows, 0..) |r, i| {
        try s.print(a, "{d} {d}\n", .{ i, r[0] });
        for (r[1..]) |x| try s.print(a, " {d}\n", .{x});
    }
    return s.items;
}

/// v(out) = `v1m` at 1 ms. Slack against [0.3, 0.9]: 0.45 → 0.5, 0.39 → 0.3, 0.6 → 1/3.
fn outAt(a: Allocator, v1m: f64) ![]const u8 {
    return raw(a, &.{"v(out)"}, &.{ &.{ 0, 0 }, &.{ 1e-3, v1m }, &.{ 2e-3, v1m } });
}

pub fn mc(record: []const u8) run_entity.Select {
    return .{ .corners = &CORNERS, .montecarlo = record };
}

pub fn constRaw(comptime v: f64) Raw {
    return struct {
        fn f(a: Allocator, _: *const Jobs, _: u32) anyerror![]const u8 {
            return outAt(a, v);
        }
    }.f;
}

/// Raw files at `other` except `at` for sample `s`.
fn sampleRaw(comptime s: u32, comptime at: f64, comptime other: f64) Raw {
    return struct {
        fn f(a: Allocator, jobs: *const Jobs, j: u32) anyerror![]const u8 {
            return outAt(a, if (jobs.sample.items[j] == s) at else other);
        }
    }.f;
}

test "recompute.bench: re-measured from the raw files" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try t.expect(has(try fx.rc("recompute.bench", "G1"), "\"verdict\":\"open\""));
    // Nominal only: corners without mismatch fail G1 (never nominal-only results).
    try fx.saveRun("r1", .{ .corners = &CORNERS }, constRaw(0.6));
    const g1 = try fx.rc("recompute.bench", "G1");
    try t.expect(has(g1, "\"verdict\":\"fail\""));
    try t.expect(has(g1, "no mismatch Monte Carlo"));
    try t.expect(has(try fx.rc("recompute.bench", "G0"), "\"verdict\":\"pass\""));
    // Corners × mismatch, every spec inside: pass; the worst slack is the hand value.
    try fx.saveRun("r2", mc("mc"), sampleRaw(7, 0.39, 0.45));
    const ok = try fx.rc("recompute.bench", "G1");
    try t.expect(has(ok, "\"verdict\":\"pass\""));
    const w = try numOf(fx.arena.allocator(), ok, &.{ "specs", "0", "worst_slack" });
    try t.expectApproxEqAbs(@as(f64, 0.3), w, 1e-12);
    // One sample outside the spec: the slack is negative from the raw file.
    try fx.saveRun("r3", mc("mc"), sampleRaw(3, 0.95, 0.6));
    const bad = try fx.rc("recompute.bench", "G1");
    try t.expect(has(bad, "\"verdict\":\"fail\""));
    try t.expect(has(bad, "v1m fails"));
}

test "recompute.yield: the bound needs enough fresh samples" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    // 30 zero-fail samples: 0.05^(1/30) = 0.9050 ≥ 0.9.
    try fx.saveRun("r1", mc("mc"), constRaw(0.6));
    const ok = try fx.rc("recompute.yield", "G1");
    try t.expect(has(ok, "\"verdict\":\"pass\""));
    const low = try numOf(fx.arena.allocator(), ok, &.{ "benches", "0", "yield_low" });
    try t.expectApproxEqAbs(std.math.pow(f64, 0.05, 1.0 / 30.0), low, 1e-12);
    // At G2 the same seeds again are no verify.
    try fx.saveRun("r2", mc("mc"), constRaw(0.6));
    const again = try fx.rc("recompute.yield", "G2");
    try t.expect(has(again, "\"verdict\":\"fail\""));
    try t.expect(has(again, "reuses seeds"));
    try fx.saveRun("r3", mc("fresh"), constRaw(0.6));
    try t.expect(has(try fx.rc("recompute.yield", "G2"), "\"verdict\":\"pass\""));
    // 20 zero-fail samples: 0.05^(1/20) = 0.861 < 0.9.
    try fx.saveRun("r4", mc("few"), constRaw(0.6));
    try t.expect(has(try fx.rc("recompute.yield", "G2"), "29 zero-fail samples are needed"));
}

test "recompute.center: slack and binding set from the raw files" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.saveRun("r1", mc("mc"), sampleRaw(2, 0.39, 0.45));
    const ok = try fx.rc("recompute.center", "G2");
    try t.expectApproxEqAbs(@as(f64, 0.3), try numOf(fx.arena.allocator(), ok, &.{"t"}), 1e-12);
    try t.expect(has(ok, "\"verdict\":\"pass\""));
    // The optimizer's report claims a better t than the raw files give.
    try fx.write(".schemify/tools/centering/amp/outputs/center.json", "{\"t\":0.7}");
    const bad = try fx.rc("recompute.center", "G2");
    try t.expect(has(bad, "\"verdict\":\"fail\""));
    try t.expect(has(bad, "center.json reports t = 0.7"));
}

fn configRaw(comptime post: f64) Raw {
    return struct {
        fn f(a: Allocator, jobs: *const Jobs, j: u32) anyerror![]const u8 {
            const c = jobs.configOf(j) orelse "";
            return outAt(a, if (std.mem.eql(u8, c, "post")) post else 0.6);
        }
    }.f;
}

test "recompute.equivalence: the configs compared job for job" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const both: run_entity.Select = .{ .configs = &.{ "sch", "post" }, .corners = &CORNERS };
    try fx.saveRun("r1", both, configRaw(0.62));
    try t.expect(has(try fx.rc("recompute.equivalence", "hierarchy"), "\"verdict\":\"pass\""));
    try fx.saveRun("r2", both, configRaw(0.7));
    const bad = try fx.rc("recompute.equivalence", "hierarchy");
    try t.expect(has(bad, "\"verdict\":\"fail\""));
    try t.expect(has(bad, "14.3 %"));
}

/// The output only in the `sch` jobs' raw files.
fn oneConfig(a: Allocator, jobs: *const Jobs, j: u32) anyerror![]const u8 {
    const sch = std.mem.eql(u8, jobs.configOf(j) orelse "", "sch");
    const rows = [_][]const f64{ &.{ 0, 0 }, &.{ 1e-3, 0.6 }, &.{ 2e-3, 0.6 } };
    return raw(a, &.{if (sch) "v(out)" else "v(x)"}, &rows);
}

test "recompute.equivalence: a value in one config only is no comparison" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const both: run_entity.Select = .{ .configs = &.{ "sch", "post" }, .corners = &CORNERS };
    try fx.saveRun("r1", both, oneConfig);
    const r = try fx.rc("recompute.equivalence", "hierarchy");
    try t.expect(has(r, "\"verdict\":\"open\"") and has(r, "has no value in some config"));
}

test "recompute.widths: a cell with no width traces nothing" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const none = try std.mem.replaceOwned(u8, fx.arena.allocator(), AMP, "  W wn\n", "");
    try fx.write("amp.shcomp", none);
    try t.expect(has(try fx.rc("recompute.widths", "G1"), "\"verdict\":\"open\""));
}

fn gain(_: ?*anyopaque, name: []const u8, args: []const expr.Value) ?elab.values.FuncResult {
    if (!std.mem.eql(u8, name, "gmid.gain")) return null;
    const known = std.mem.eql(u8, args[0].str, "nch");
    if (!known) return .{ .err = .{ .code = .X004, .msg = "no such device" } };
    return .{ .value = .{ .num = 41.6 } };
}

test "recompute.lookups: the table against the loaded functions" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const md = "research/amp-topology.md";
    try fx.write(md, "| gmid.gain(\"nch\", 12, 5e-7) = 41.5 |\n");
    const none = try fx.rc("recompute.lookups", "topology");
    try t.expect(has(none, "\"verdict\":\"open\"") and has(none, "turn on the gm/Id plugin"));
    fx.h.ports.funcs = .{ .callFn = gain };
    try t.expect(has(try fx.rc("recompute.lookups", "topology"), "\"verdict\":\"pass\""));
    try fx.write(md, "| gmid.gain(\"nch\", 12, 5e-7) = 45 |\n");
    try t.expect(has(try fx.rc("recompute.lookups", "topology"), "\"verdict\":\"fail\""));
    try fx.write(md, "| gmid.gain(\"pch\", 12, 5e-7) = 45 |\n");
    try t.expect(has(try fx.rc("recompute.lookups", "topology"), "\"verdict\":\"open\""));
}

/// Sets the modification time of `rel` `s` seconds from now.
fn touch(fx: *Fx, rel: []const u8, s: i96) !void {
    const now = std.Io.Timestamp.now(t.io, .real).nanoseconds;
    try fx.tmp.dir.setTimestamps(t.io, rel, .{
        .modify_timestamp = .{ .new = .{ .nanoseconds = now + s * std.time.ns_per_s } },
    });
}

test "a run is the bench's whatever its spelling, and stale when a child cell changed" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    try fx.write("schemify.project", "schemify 1 project\n\nlib mine path mine\n");
    try fx.write("amp.shcomp", AMP ++ "inst m00002 ./leaf\n  at 0 0 R0\n  name X1\n");
    try fx.write("leaf.shcomp", "schemify 1 shcomp\n");
    try fx.saveRun("r1", .{ .corners = &CORNERS }, constRaw(0.6));
    for ([_][]const u8{ "amp_tb", "./amp_tb", "amp_tb.shbench" }) |side| {
        try fx.write(".schemify/runs/r1/bench", side);
        try t.expect(has(try fx.rc("recompute.bench", "G0"), "\"verdict\":\"pass\""));
    }
    const rc_ = @import("recompute.zig").of(&fx.h, a, "amp", "amp.shcomp", "G0");
    const runs = @import("runs.zig");
    try t.expectEqual(@as(usize, 1), (try runs.runDirs(&rc_, "./x/../amp_tb.shbench")).len);
    try fx.write(".schemify/runs/r1/bench", "mine:ota/tb\n");
    try t.expectEqual(@as(usize, 1), (try runs.runDirs(&rc_, "mine/ota/tb.shbench")).len);
    try t.expectEqual(@as(usize, 0), (try runs.runDirs(&rc_, "ota/tb.shbench")).len);
    try fx.write(".schemify/runs/r1/bench", "amp_tb\n");
    try touch(&fx, "leaf.shcomp", 60);
    const stale = try fx.rc("recompute.bench", "G0");
    try t.expect(has(stale, "\"verdict\":\"open\"") and has(stale, "a cell it reaches changed"));
}

test "a job whose raw file does not parse is lost, not done" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.saveRun("r1", .{ .corners = &CORNERS }, constRaw(0.6));
    try fx.write(".schemify/runs/r1/1/out.raw", "junk");
    const r = try fx.rc("recompute.bench", "G0");
    try t.expect(has(r, "\"verdict\":\"fail\"") and has(r, "job 1 has no readable raw file"));
}

fn chkRaw(comptime fall: ?u32) Raw {
    return struct {
        fn f(a: Allocator, _: *const Jobs, j: u32) anyerror![]const u8 {
            const ok: f64 = if (fall != null and j == fall.?) 0 else 1;
            return raw(
                a,
                &.{ "v(out)", "v(chk_pol)" },
                &.{ &.{ 0, 0, 1 }, &.{ 1e-3, 0.6, ok }, &.{ 2e-3, 0.6, 1 } },
            );
        }
    }.f;
}

test "recompute.assertions: checks and mode coverage" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const tb = try std.mem.replaceOwned(
        u8,
        fx.arena.allocator(),
        TB,
        "output v1m",
        "sweep code\n  var R\n  values 1 2 3\n\noutput v1m",
    );
    try fx.write("amp_tb.shbench", tb);
    // Code 3 never ran: a mode the bench does not exercise.
    try fx.saveRun("r1", .{ .corners = &CORNERS }, chkRaw(null));
    const some = try fx.rc("recompute.assertions", "G1f");
    try t.expect(has(some, "\"verdict\":\"fail\""));
    try t.expect(has(some, "mode never exercised"));
    const all: run_entity.Select = .{ .corners = &CORNERS, .sweeps = &.{"code"} };
    try fx.saveRun("r2", all, chkRaw(null));
    try t.expect(has(try fx.rc("recompute.assertions", "G1f"), "\"verdict\":\"pass\""));
    try fx.saveRun("r3", all, chkRaw(4));
    const bad = try fx.rc("recompute.assertions", "G1f");
    try t.expect(has(bad, "\"verdict\":\"fail\""));
    try t.expect(has(bad, "job 4: v(chk_pol) fell to 0.000"));
}

fn emRaw(comptime peak: f64) Raw {
    return struct {
        fn f(a: Allocator, _: *const Jobs, _: u32) anyerror![]const u8 {
            return raw(
                a,
                &.{ "v(out)", "i(vdd)" },
                &.{ &.{ 0, 0, 1e-4 }, &.{ 1e-3, 0.6, peak }, &.{ 2e-3, 0.6, 1e-4 } },
            );
        }
    }.f;
}

test "recompute.em: simulated currents with margin, written into the intent" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const base = ".schemify/tools/pex/amp/reports/base.json";
    try fx.write(base, "{\"supplies\":[{\"net\":\"VDD\"}]," ++
        "\"limits\":[{\"net\":\"VDD\",\"em_limit_ua\":1000,\"max_drop_mv\":90}]}");
    try fx.saveRun("r1", mc("mc"), emRaw(-8e-4));
    try t.expect(has(try fx.rc("recompute.em", "G6"), "\"verdict\":\"pass\"")); // 800 µA ≤ 900
    const a = fx.arena.allocator();
    const intent = try fx.tmp.dir.readFileAlloc(
        t.io,
        ".schemify/tools/pex/amp/reports/intent.json",
        a,
        .limited(1 << 20),
    );
    try t.expect(has(intent, "peak_current_ua") and has(intent, "max_drop_mv"));
    try fx.saveRun("r2", mc("mc"), emRaw(9.5e-4));
    const bad = try fx.rc("recompute.em", "G6");
    try t.expect(has(bad, "\"verdict\":\"fail\""));
    try t.expect(has(bad, "over 90 %"));
}

test "recompute.em: no run, a NaN current or a base.json that is no object is open" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const base = ".schemify/tools/pex/amp/reports/base.json";
    try fx.write(base, "{\"limits\":[{\"net\":\"VDD\",\"em_limit_ua\":1000}]}");
    try t.expect(has(try fx.rc("recompute.em", "G6"), "no saved run"));
    try fx.saveRun("r1", mc("mc"), emRaw(std.math.nan(f64)));
    const nan = try fx.rc("recompute.em", "G6");
    try t.expect(has(nan, "samples that are no number") and !has2(nan, "\"verdict\":\"pass\""));
    try fx.saveRun("r2", mc("mc"), emRaw(-8e-4));
    try fx.write(base, "[1]");
    const list = try fx.rc("recompute.em", "G6");
    try t.expect(has(list, "\"verdict\":\"open\"") and has(list, "is no object"));
}

fn has2(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "a gate goes green only on honest raw data" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.saveRun("r1", mc("mc"), constRaw(0.6));
    // G1: bench, yield (30 samples against 0.9), widths (one gmid.w), sndr (none: n/a).
    try t.expect(has(try fx.gate("G1"), "\"verdict\":\"green\""));
    // A typed width turns it red.
    const typed = try std.mem.replaceOwned(u8, fx.arena.allocator(), AMP, "W wn", "W 2u");
    try fx.write("amp.shcomp", typed);
    try fx.saveRun("r2", mc("mc"), constRaw(0.6));
    try t.expect(has(try fx.gate("G1"), "\"verdict\":\"red\""));
    try t.expect(has(try fx.rc("recompute.widths", "G1"), "M1: W = 2u"));
}

test "a recompute never reads a kit file" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write(".schemify/pdks/fake/1/cell.shcomp", "SECRETPARAM toxe=1\nW 1u\n");
    try fx.write(
        ".schemify/tools/flow/gates.records",
        "gates 1\nblock amp .schemify/pdks/fake/1/cell.shcomp\n",
    );
    for ([_][]const u8{ "recompute.widths", "recompute.labels", "recompute.burndown" }) |tool| {
        const s = try fx.rc(tool, "G1");
        try t.expect(
            std.mem.indexOf(u8, s, "SECRETPARAM") == null and
                std.mem.indexOf(u8, s, "toxe") == null,
        );
    }
    const w = try fx.rc("recompute.widths", "G1");
    try t.expect(has(w, "\"verdict\":\"open\""));
    try t.expect(has(w, "a PDK file"));
}
