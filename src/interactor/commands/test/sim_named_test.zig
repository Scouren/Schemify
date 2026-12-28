//! Choosing a simulator by name (`schemify.opt.simulator`), through the editor's Simulate:
//! VACASK (a SPRack simulator that is no netlist dialect) runs the Verilog-A op-amp bench;
//! a simulator the user defines with a `.spgrammar` (SPRack's `mini` example and a stand-in
//! program) is listed, selected and run; a wrapper package that was not consented and a name
//! nobody defined are refused with their reason. The VACASK run needs `vacask`, OpenVAF and
//! SPRack and skips without them unless `SCHEMIFY_REQUIRE_SIMULATORS` is set.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const t = std.testing;
const config = @import("../../../entity/config/config.zig");
const platform = @import("../../platform/platform.zig");
const run = @import("../../run/run.zig");
const run_entity = @import("../../../entity/run/run.zig");
const sim = @import("sim_test.zig");
const va = @import("sim_va_test.zig");
const sim_pick = @import("../sim_pick.zig");

const gpa = t.allocator;

/// Reads `lua` into `cfg` and makes it the table of `b`'s rig.
fn use(b: *sim.Bed, cfg: *config.Config, lua: []const u8) !void {
    var out: std.ArrayList(config.Request) = .empty;
    cfg.* = try config.Config.fromSource(gpa, lua, null, &.{}, b.arena.allocator(), &out);
    b.e.sim.rig.table = &cfg.table;
}

test "VACASK is chosen by name and runs the Verilog-A op-amp bench" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try b.init(try sim.fixtures(arena.allocator(), "va_opamp", &va.FILES), "ac.shbench");
    defer b.deinit();
    if ((try sim.haveNgspice(&b)) == null or !try va.haveOpenvaf(&b) or !try va.have(&b, "vacask")) return;
    var cfg: config.Config = undefined;
    try use(&b, &cfg, "schemify.opt.simulator = 'vacask'");
    defer cfg.deinit();
    try b.command("sim.simulate", "");
    try b.drive();
    try va.expectOpamp(&b, 6);
    const r = &b.e.sim.run.?;
    try t.expectEqualStrings("vacask", r.runner.cfg.sim.name);
}

test "a simulator the user defines with a grammar is listed, selected and run" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const files = [_][]const u8{ "res.shprim", "cap.shprim", "tb.shbench" };
    try b.init(try sim.fixtures(a, "mini", &files), "tb.shbench");
    defer b.deinit();
    if ((try sim.haveNgspice(&b)) == null) return; // SPRack is where the grammar compiles
    const here = try std.process.currentPathAlloc(t.io, a);
    const lua = try std.fmt.allocPrint(a,
        \\schemify.sim("mini", {{ grammar = "{s}/builtin/sprack/docs/src/examples/mini.spgrammar",
        \\  path = "sh", args = {{ "{s}/tests/fixtures/run/fake_mini.sh", "{{netlist}}", "{{raw}}" }},
        \\  raw = {{ "out.raw" }} }})
        \\schemify.opt.simulator = "mini"
    , .{ here, here });
    var cfg: config.Config = undefined;
    try use(&b, &cfg, lua);
    defer cfg.deinit();
    const cat = try sim_pick.catalogue(a, &b.e.sim.rig);
    try t.expectEqual(run.catalogue.Origin.user, run.catalogue.find(cat, "mini").?.origin);
    try t.expect(run.catalogue.find(cat, "vacask") != null);
    try b.command("sim.simulate", "");
    try b.drive();
    const r = &b.e.sim.run.?;
    try t.expectEqualStrings("mini", r.runner.cfg.sim.name);
    try t.expectEqual(run_entity.State.done, r.jobs.state.items[0]);
    try t.expectApproxEqAbs(@as(f64, 0.5), r.results.valueOf(0, 0).?, 1e-9);
    try t.expectEqual(run_entity.Pass.pass, r.results.passOf(0, 0));
}

test "an unconsented wrapper and an unknown name are refused with their reason" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const files = [_][]const u8{ "res.shprim", "cap.shprim", "tb.shbench" };
    try b.init(try sim.fixtures(a, "mini", &files), "tb.shbench");
    defer b.deinit();
    const here = try std.process.currentPathAlloc(t.io, a);
    const dir = try std.fmt.allocPrint(a, "{s}/tests/fixtures/run/wrapper_mini", .{here});
    b.e.sim.rig.wrappers = try run.wrappers.discover(
        t.io,
        a,
        &.{.{ .name = "minisim", .dir = dir }},
        &.{},
    );
    var cfg: config.Config = undefined;
    try use(&b, &cfg, "schemify.opt.simulator = 'minisim'");
    try b.command("sim.simulate", "");
    try t.expectEqualStrings(
        "simulate: minisim: not consented (a simulator wrapper runs Python)",
        b.e.status(),
    );
    cfg.deinit();
    try use(&b, &cfg, "schemify.opt.simulator = 'nope'");
    defer cfg.deinit();
    try b.command("sim.simulate", "");
    try t.expect(std.mem.startsWith(u8, b.e.status(), "simulate: unknown simulator `nope` (ngspice, xyce"));
    try t.expect(!b.e.sim.running);
    const consented = try run.wrappers.discover(t.io, a, &.{.{ .name = "minisim", .dir = dir }}, &.{"minisim"});
    b.e.sim.rig.wrappers = consented;
    cfg.deinit();
    try use(&b, &cfg, "schemify.opt.simulator = 'minisim'");
    try b.command("sim.simulate", "");
    try t.expect(b.e.sim.running or b.e.sim.run != null); // resolved: the run starts
}

test "pkg.use_sim writes the default simulator and refuses what is not in the catalogue" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const files = [_][]const u8{ "res.shprim", "cap.shprim", "tb.shbench" };
    try b.init(try sim.fixtures(arena.allocator(), "mini", &files), "tb.shbench");
    defer b.deinit();
    var cfg: config.Config = undefined;
    try use(&b, &cfg, "");
    defer cfg.deinit();
    @import("../settings_cmd.zig").attach(&b.e, &cfg);
    try b.command("pkg.use_sim", "nope");
    try t.expect(std.mem.startsWith(u8, b.e.status(), "pkg.use_sim: unknown simulator `nope`"));
    try b.command("pkg.use_sim", "vacask");
    try t.expectEqualStrings("vacask is the default simulator", b.e.status());
    try t.expectEqualStrings("vacask", cfg.table.opts.simulator);
    // A dialect simulator moves the menu too.
    try b.command("pkg.use_sim", "hspice");
    try t.expectEqualStrings("hspice", cfg.table.opts.simulator);
    try t.expectEqualStrings("hspice", @import("../editor.zig").DIALECTS[b.e.dialect]);
    // sim.install is the store's Install: the store opens on the Simulators tab at it.
    try b.command("sim.install", "ngspice");
    try t.expect(std.mem.startsWith(u8, b.e.status(), "sim.install: ngspice: its store page"));
    try t.expect(b.e.dialogs.open == .store);
    try t.expectEqualStrings("ngspice", b.e.store.view.pick);
}
