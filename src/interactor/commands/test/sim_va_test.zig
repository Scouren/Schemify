//! Simulate on a Verilog-A project (`tests/fixtures/run/va_opamp`): the behavioral op-amp
//! `opamp_beh` is a `veriloga` body cell, the testbench `tb_opamp` is a Verilog-A module,
//! both compiled by OpenVAF into OSDI and loaded by the simulator, through the editor's
//! frame-polled runner: ngspice here, VACASK through its built-in wrapper in
//! `sim_va_vacask_test.zig`. Needs `ngspice`, `openvaf` or `openvaf-r` (the run cache tries
//! both) and SPRack; skipped unless `SCHEMIFY_REQUIRE_SIMULATORS` is set (then a missing tool
//! is an error).
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const t = std.testing;
const platform = @import("../../platform/platform.zig");
const run_entity = @import("../../../entity/run/run.zig");
const sim = @import("sim_test.zig");

/// The fixture's cells; the bench is last.
pub const FILES = [_][]const u8{
    "opamp_beh.shprim", "tb_opamp.shprim", "vin.shprim", "ac.shbench",
};

/// Whether OpenVAF is here (`openvaf`, else `openvaf-r`); a missing one is an error only
/// under `SCHEMIFY_REQUIRE_SIMULATORS`, else the caller skips.
pub fn haveOpenvaf(b: *sim.Bed) !bool {
    for ([_][]const u8{ "command -v openvaf", "command -v openvaf-r" }) |cmd| {
        var out = try platform.process.spawn(&b.ctx, ".", &.{ "sh", "-c", cmd }, "", &.{});
        defer out.deinit(t.allocator);
        if (out.status == 0) return true;
    }
    return if (b.env.get("SCHEMIFY_REQUIRE_SIMULATORS") != null) error.OpenvafMissing else false;
}

/// Whether program `prog` is on `PATH`; a missing one is an error only under
/// `SCHEMIFY_REQUIRE_SIMULATORS`, else the caller skips.
pub fn have(b: *sim.Bed, prog: []const u8) !bool {
    const cmd = try std.fmt.allocPrint(t.allocator, "command -v {s}", .{prog});
    defer t.allocator.free(cmd);
    var out = try platform.process.spawn(&b.ctx, ".", &.{ "sh", "-c", cmd }, "", &.{});
    defer out.deinit(t.allocator);
    if (out.status == 0) return true;
    return if (b.env.get("SCHEMIFY_REQUIRE_SIMULATORS") != null) error.ProgramMissing else false;
}

/// Every job of the open run is done with its outputs and specs evaluated: `A0_dB` ≈ 80
/// (a0 = 1e4) and a unity-gain frequency 1 to 8 % under the `gbw` the job drew.
pub fn expectOpamp(b: *sim.Bed, jobs: u32) !void {
    const r = &b.e.sim.run.?;
    try t.expectEqual(jobs, r.jobs.len());
    try t.expectEqual(@as(usize, 0), r.results.error_message.items.len);
    for (0..jobs) |j| {
        try t.expectEqual(run_entity.State.done, r.jobs.state.items[j]);
        try t.expectApproxEqAbs(@as(f64, 80), r.results.valueOf(@intCast(j), 0).?, 0.1);
        const ugf = r.results.valueOf(@intCast(j), 1).?;
        const gbw = r.results.varValue(@intCast(j), 0).?;
        try t.expect(ugf > 0.92 * gbw and ugf < 0.99 * gbw);
        for (0..2) |s| {
            try t.expectEqual(run_entity.Pass.pass, r.results.passOf(@intCast(j), @intCast(s)));
        }
    }
}

test "Simulate runs the Verilog-A op-amp and its Verilog-A testbench on ngspice" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try b.init(try sim.fixtures(arena.allocator(), "va_opamp", &FILES), "ac.shbench");
    defer b.deinit();
    if ((try sim.haveNgspice(&b)) == null or !try haveOpenvaf(&b)) return;
    // The bench's default selection: corners fast and slow, three Monte Carlo samples each.
    try b.command("sim.simulate", "");
    try t.expectEqualStrings("simulate: 6 job(s) queued", b.e.status());
    try b.drive();
    try expectOpamp(&b, 6);
    try t.expectEqualStrings("simulate: 6/6 done, 0 failed, 0 running", b.e.status());
}

test "one corner and the Monte Carlo record each run on the Verilog-A bench" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try b.init(try sim.fixtures(arena.allocator(), "va_opamp", &FILES), "ac.shbench");
    defer b.deinit();
    if ((try sim.haveNgspice(&b)) == null or !try haveOpenvaf(&b)) return;
    try b.command("sim.simulate", "corner=slow");
    try b.drive();
    try expectOpamp(&b, 1);
    // Each sample fixes the seed (a code block of ngspice's own, not an option); the
    // compiled models are the run's cached ones.
    try b.command("sim.simulate", "corner=fast mc=mc");
    try b.drive();
    try expectOpamp(&b, 3);
}
