//! The Verilog-A op-amp bench (`tests/fixtures/run/va_opamp`: a `veriloga` body cell and a
//! Verilog-A testbench module) through the run spine on each simulator that loads OSDI:
//! ngspice, and VACASK (a built-in row).
//! Specs, corners and Monte Carlo are evaluated on both. And `va_two`, a cell with two models of
//! one module name: each config has its own, and a netlist that takes both is refused. Needs the
//! simulators, `openvaf` or `openvaf-r`, and `$SCHEMIFY_SPRACK`; skipped otherwise unless
//! `SCHEMIFY_REQUIRE_SIMULATORS` is set. Run from the repo root.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const platform = @import("../platform/platform.zig");
const run_entity = @import("../../entity/run/run.zig");
const run = @import("run.zig");
const base = @import("test_run.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;

const CELLS = [_][]const u8{ "opamp_beh.shprim", "tb_opamp.shprim", "vin.shprim", "ac.shbench" };

/// Whether any of `progs` is on `PATH`; none is an error only under
/// `SCHEMIFY_REQUIRE_SIMULATORS`, else the caller skips.
fn haveAny(ctx: *const platform.Context, progs: []const []const u8) !bool {
    for (progs) |p| {
        const cmd = try std.fmt.allocPrint(gpa, "command -v {s}", .{p});
        defer gpa.free(cmd);
        var out = try platform.process.spawn(ctx, ".", &.{ "sh", "-c", cmd }, "", &.{});
        defer out.deinit(gpa);
        if (out.status == 0) return true;
    }
    if (ctx.environ.get("SCHEMIFY_REQUIRE_SIMULATORS") != null) return error.SimulatorMissing;
    return false;
}

/// A finished run's numbers per job: `A0_dB`, `UGF` and the `gbw` the job drew.
const Out = struct { a0: f64, ugf: f64, gbw: f64, fast: bool };

/// Runs the bench on simulator `name` (a built-in row) with `select`; every
/// job must be done with both specs passing, no error row. The numbers per job, in `a`.
fn runBench(a: std.mem.Allocator, name: []const u8, select: run_entity.Select) ![]const Out {
    var env = try std.testing.environ.createMap(a);
    const sprack = (try base.have(&env, a)) orelse return &.{};
    const ctx: platform.Context = .{ .io = io, .gpa = gpa, .environ = &env };
    if (!try haveAny(&ctx, &.{ "openvaf", "openvaf-r" }) or !try haveAny(&ctx, &.{name}))
        return &.{};
    var pr = try base.Proj.initFrom(a, "va_opamp", &CELLS);
    defer pr.p.deinit(gpa);
    const found = try run.wrappers.discover(io, a, &.{}, &.{});
    const sim = run.wrappers.find(&found, name) orelse return error.NoSimulator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: std.ArrayList([]const u8) = .empty;
    try path.append(a, sprack);
    const s: run.spine.Start = .{
        .design = .{ .project = &pr.p, .top = pr.top },
        .select = select,
        .cfg = .{ .sim = sim, .python_path = path.items, .dir = "", .workers = 3 },
        .root = try base.tmpPath(a, &tmp),
    };
    var r = (try run.Run.start(&ctx, a, s)).ok;
    defer r.deinit(gpa);
    try finish(&r, s.design);
    const res = &r.results;
    for (res.error_message.items) |m| std.debug.print("error: {s}\n", .{m});
    try std.testing.expectEqual(@as(usize, 0), res.error_message.items.len);
    const out = try a.alloc(Out, r.jobs.len());
    for (out, 0..) |*o, jj| {
        const j: u32 = @intCast(jj);
        try std.testing.expectEqual(run_entity.State.done, r.jobs.state.items[j]);
        try std.testing.expectEqual(run_entity.Pass.pass, res.passOf(j, 0));
        try std.testing.expectEqual(run_entity.Pass.pass, res.passOf(j, 1));
        const c = r.jobs.corner.items[j];
        o.* = .{
            .a0 = res.valueOf(j, 0).?,
            .ugf = res.valueOf(j, 1).?,
            .gbw = res.varValue(j, 0).?,
            .fast = c != std.math.maxInt(u16) and std.mem.eql(u8, r.jobs.corners.items[c], "fast"),
        };
    }
    return out;
}

/// Drives `r` until every job ended.
fn finish(r: *run.Run, design: run.prepare.Design) !void {
    // Bounded: three jobs per call, then the children exit or time out.
    var spins: u32 = 0;
    while (!r.idle()) : (spins += 1) {
        _ = try r.submitNext(gpa, design, 3);
        try r.poll();
        try io.sleep(.fromMilliseconds(5), .awake);
        if (spins > 20_000) return error.RunNeverFinished;
    }
}

/// `A0_dB` is 20 log10(a0) = 80 dB; the unity-gain frequency sits 2 to 8 % under the gbw the
/// job drew (the second pole at 400 MHz pulls it down).
fn expectOpamp(out: []const Out) !void {
    try std.testing.expect(out.len > 0);
    for (out) |o| {
        try std.testing.expectApproxEqAbs(@as(f64, 80), o.a0, 0.01);
        try std.testing.expect(o.ugf > 0.92 * o.gbw and o.ugf < 0.99 * o.gbw);
    }
}

fn same(x: []const Out, y: []const Out) !void {
    try std.testing.expectEqual(x.len, y.len);
    for (x, y) |p, q| {
        try std.testing.expectApproxEqRel(p.a0, q.a0, 1e-6);
        try std.testing.expectApproxEqRel(p.ugf, q.ugf, 1e-6);
    }
}

test "corners on the Verilog-A op-amp bench: ngspice and VACASK agree" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const sel: run_entity.Select = .{ .corners = &.{ "fast", "slow" } };
    const ng = try runBench(a, "ngspice", sel);
    const vk = try runBench(a, "vacask", sel);
    try expectOpamp(ng);
    try expectOpamp(vk);
    try same(ng, vk);
    if (ng.len == 0) return;
    try std.testing.expect(ng[0].fast and !ng[1].fast);
    try std.testing.expectApproxEqRel(@as(f64, 139.57e6), ng[0].ugf, 1e-3);
    try std.testing.expectApproxEqRel(@as(f64, 68.81e6), ng[1].ugf, 1e-3);
}

test "Monte Carlo on the Verilog-A op-amp bench: each sample draws its own gbw, on both" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const sel: run_entity.Select = .{ .montecarlo = "mc" };
    const ng = try runBench(a, "ngspice", sel);
    const vk = try runBench(a, "vacask", sel);
    try expectOpamp(ng);
    try expectOpamp(vk);
    try same(ng, vk);
    if (ng.len == 0) return;
    try std.testing.expectEqual(@as(usize, 3), ng.len);
    try std.testing.expect(ng[0].gbw != ng[1].gbw and ng[1].gbw != ng[2].gbw);
}

test "two models of one cell in one run give their own numbers; both in one netlist are refused" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try std.testing.environ.createMap(a);
    const sprack = (try base.have(&env, a)) orelse return;
    const ctx: platform.Context = .{ .io = io, .gpa = gpa, .environ = &env };
    if (!try haveAny(&ctx, &.{ "openvaf", "openvaf-r" })) return;
    var pr = try base.Proj.initFrom(a, "va_two", &.{ "amp.shprim", "vin.shprim", "ac.shbench" });
    defer pr.p.deinit(gpa);
    const found = try run.wrappers.discover(io, a, &.{}, &.{});
    for ([_]u16{ 1, 3 }) |workers| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try a.dupe([]const u8, &.{sprack});
        const s: run.spine.Start = .{
            .design = .{ .project = &pr.p, .top = pr.top },
            .select = .{ .configs = &.{ "low", "high", "both" } },
            .cfg = .{
                .sim = run.wrappers.find(&found, "ngspice").?,
                .python_path = path,
                .dir = "",
                .workers = workers,
            },
            .root = try base.tmpPath(a, &tmp),
        };
        var r = (try run.Run.start(&ctx, a, s)).ok;
        defer r.deinit(gpa);
        try finish(&r, s.design);
        const res = &r.results;
        for ([_]f64{ 2, 5 }, 0..) |gain, j| for ([_]u16{ 0, 1 }) |out| {
            try std.testing.expectApproxEqRel(gain, res.valueOf(@intCast(j), out).?, 1e-6);
        };
        try std.testing.expectEqual(run_entity.State.failed, r.jobs.state.items[2]);
        const why = for (res.error_job.items, res.error_message.items) |j, m| {
            if (j == 2) break m;
        } else "";
        try std.testing.expect(std.mem.indexOf(u8, why, "`amp`") != null);
    }
}
