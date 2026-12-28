//! The `runs reads` rows beyond `doc.read` through the tool door, on a copy of
//! tests/fixtures/cli/verbs/inv (an inverter cell, a two-inverter buffer, two devices) plus a
//! bench, in a temporary directory whose `PATH` holds only the programs a case plants. Each case
//! pins the reply shape the model reads.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures, built once per case

const std = @import("std");
const t = std.testing;
const platform = @import("../../platform/platform.zig");
const run_mod = @import("../../run/run.zig");
const config = @import("../../../entity/config/config.zig");
const elab = @import("../../../entity/elab/elab.zig");
const expr = @import("../../../entity/expr/expr.zig");
const wave = @import("../../../entity/wave/wave.zig");
const call = @import("call.zig");
const ports = @import("ports.zig");
const waves = @import("waves.zig");

const FIXTURE = "tests/fixtures/cli/verbs/inv/";
const FILES = [_][]const u8{
    "schemify.project", "top.shcomp", "inv.shcomp", "dev/pmos.shprim", "dev/nmos.shprim",
};

const BENCH = "schemify 1 shbench\n  corner tt\n\ninst b00001 ./top\n  at 0 0 R0\n  name X1\n\n" ++
    "label b00002 -40 0 R0 in\nlabel b00003 40 0 R0 out\n\ncorner tt\n\n" ++
    "output v1 \"at(v(out), 1m)\"\n\ncode tran spice\n  | .tran 1u 1m\n";

const Opts = struct {
    /// Executables planted on the case's `PATH` (which holds nothing else).
    programs: []const []const u8 = &.{},
    /// The run uses the built-in ngspice row.
    sim: bool = false,
    /// Keep the real `PATH` (a case that starts `python3`).
    real_path: bool = false,
};

const Fx = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    root: []const u8,
    h: call.Harness,

    fn init(fx: *Fx, o: Opts) !void {
        fx.arena = .init(t.allocator);
        const a = fx.arena.allocator();
        fx.tmp = t.tmpDir(.{});
        try fx.tmp.dir.createDirPath(t.io, "dev");
        try fx.tmp.dir.createDirPath(t.io, "bin");
        for (FILES) |name| {
            const from = try std.fmt.allocPrint(a, FIXTURE ++ "{s}", .{name});
            const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, from, a, .limited(1 << 20));
            try fx.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = bytes });
        }
        try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "tb.shbench", .data = BENCH });
        for (o.programs) |p| {
            const sub = try std.fmt.allocPrint(a, "bin/{s}", .{p});
            const f = try fx.tmp.dir.createFile(t.io, sub, .{ .permissions = .fromMode(0o755) });
            defer f.close(t.io);
            try f.writeStreamingAll(t.io, "#!/bin/sh\n");
        }
        fx.root = try fx.tmp.dir.realPathFileAlloc(t.io, ".", a);
        fx.env = try t.environ.createMap(a);
        if (!o.real_path) try fx.env.put("PATH", try std.fmt.allocPrint(a, "{s}/bin", .{fx.root}));
        fx.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &fx.env };
        const sim: @FieldType(call.Ports, "sim") = if (o.sim) .{
            .desc = run_mod.tools.builtin("ngspice").?,
            .python_path = &.{},
        } else null;
        const ports_: call.Ports = .{ .root = fx.root, .ctx = &fx.ctx, .sim = sim };
        fx.h = call.Harness.init(t.allocator, ports_, .{});
    }

    fn deinit(fx: *Fx) void {
        fx.h.deinit();
        fx.tmp.cleanup();
        fx.arena.deinit();
    }

    /// The reply of `name`, which must be a success.
    fn ok(fx: *Fx, name: []const u8, args: []const u8) ![]const u8 {
        const r = try fx.h.call(fx.arena.allocator(), name, args);
        if (r == .done) return r.done;
        std.debug.print("{s} failed: {s}\n", .{ name, if (r == .err) r.err else "not done" });
        return error.TestUnexpectedResult;
    }

    /// `name`'s reply must be exactly `want`.
    fn eq(fx: *Fx, want: []const u8, name: []const u8, args: []const u8) !void {
        try t.expectEqualStrings(want, try fx.ok(name, args));
    }

    /// `name`'s reply must hold `part`.
    fn holds(fx: *Fx, part: []const u8, name: []const u8, args: []const u8) !void {
        try has(try fx.ok(name, args), part);
    }

    /// The error text of `name`, which must be refused.
    fn bad(fx: *Fx, name: []const u8, args: []const u8) ![]const u8 {
        const r = try fx.h.call(fx.arena.allocator(), name, args);
        if (r == .err) return r.err;
        std.debug.print("{s} should have failed: {s}\n", .{ name, r.done });
        return error.TestUnexpectedResult;
    }
};

fn has(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) != null) return;
    std.debug.print("missing `{s}` in:\n{s}\n", .{ part, text });
    return error.TestExpectedEqual;
}

test "sim.active: the run's simulator, the editor's dialect, what it loads" {
    var f: Fx = undefined;
    try f.init(.{ .sim = true });
    defer f.deinit();
    // Nothing on PATH: ngspice is the fallback dialect; no compiler, so no Verilog-A.
    try f.eq("{\"simulator\":\"ngspice\",\"dialect\":\"ngspice\",\"veriloga\":false," ++
        "\"verilog\":false}", "sim.active", "{}");
}

test "sim.active: found programs turn Verilog-A and Verilog on" {
    var f: Fx = undefined;
    try f.init(.{ .sim = true, .programs = &.{ "ngspice", "openvaf", "iverilog" } });
    defer f.deinit();
    try f.eq("{\"simulator\":\"ngspice\",\"dialect\":\"ngspice\",\"veriloga\":true," ++
        "\"verilog\":true}", "sim.active", "{}");
}

test "sim.list: only the built-ins installed here, where they run" {
    var f: Fx = undefined;
    try f.init(.{ .programs = &.{"Xyce"} });
    defer f.deinit();
    const r = try f.ok("sim.list", "{}");
    try has(r, "{\"name\":\"xyce\",\"kind\":\"builtin\",\"program\":\"Xyce\",\"found\":true,");
    try t.expect(std.mem.indexOf(u8, r, "\"name\":\"ngspice\"") == null);
    try t.expect(std.mem.indexOf(u8, r, "\"name\":\"hspice\"") == null);
}

test "sim.list: nothing installed lists ngspice with its install command" {
    var f: Fx = undefined;
    try f.init(.{});
    defer f.deinit();
    const r = try f.ok("sim.list", "{}");
    try has(r, "{\"simulators\":[{\"name\":\"ngspice\",\"kind\":\"builtin\",\"program\":" ++
        "\"ngspice\",\"found\":false,\"veriloga\":\"osdi\",\"verilog\":\"d_cosim\",\"runs\":" ++
        "\"here\",\"install\":\"sim.install ngspice\"}]");
}

test "sim.active and sim.list: a catalogue simulator and a user grammar" {
    var f: Fx = undefined;
    try f.init(.{ .programs = &.{"vacask"} });
    defer f.deinit();
    var reqs: std.ArrayList(config.Request) = .empty;
    const src: config.Sources = .{ .init = "schemify.opt.simulator = 'vacask'\n" ++
        "schemify.sim('mini', { grammar = '/k/mini.spgrammar', path = 'mini', " ++
        "args = { '{netlist}' }, raw = { 'out.raw' } })\n" };
    var cfg = try config.Config.load(t.allocator, .user, &src, .{}, f.arena.allocator(), &reqs);
    defer cfg.deinit();
    f.h.ports.config = &cfg;
    try f.holds("{\"simulator\":\"vacask\",\"dialect\":\"ngspice\"", "sim.active", "{}");
    const r = try f.ok("sim.list", "{}");
    try has(r, "{\"name\":\"vacask\",\"kind\":\"builtin\",\"program\":\"vacask\",\"found\":true,");
    try has(r, "{\"name\":\"mini\",\"kind\":\"grammar\",\"program\":\"mini\",\"found\":false,");
}

test "python.env: the interpreter, its version and the bundle's modules" {
    var f: Fx = undefined;
    try f.init(.{ .real_path = true });
    defer f.deinit();
    const r = try f.ok("python.env", "{}");
    try has(r, "{\"interpreter\":\"python3\",\"version\":\"3.");
    try has(r, if (platform.sandbox.available()) "\"sandbox\":true}" else "\"sandbox\":false}");
}

test "doc.list: cells with kind, path and views; filters and a limit" {
    var f: Fx = undefined;
    try f.init(.{});
    defer f.deinit();
    const all = try f.ok("doc.list", "{}");
    try has(all, "{\"lib\":\"\",\"name\":\"top\",\"kind\":\"shcomp\",\"path\":\"top.shcomp\"," ++
        "\"views\":[\"sch\"]}");
    try has(all, "{\"lib\":\"dev\",\"name\":\"pmos\",\"kind\":\"shprim\"," ++
        "\"path\":\"dev/pmos.shprim\"");
    try f.holds(
        "\"total\":2,\"more\":\"1 more cells: offset 1\"",
        "doc.list",
        "{\"lib\":\"dev\",\"kind\":\"shprim\",\"limit\":1}",
    );
    const one = try f.ok("doc.list", "{\"lib\":\"dev\",\"query\":\"nm\"}");
    try has(one, "\"name\":\"nmos\"");
    try t.expect(std.mem.indexOf(u8, one, "pmos") == null);
}

test "project.info: libraries, kit, lock, trust and the flags" {
    var f: Fx = undefined;
    try f.init(.{});
    defer f.deinit();
    try f.eq("{\"libraries\":[{\"name\":\"\",\"source\":\"project\"},{\"name\":\"dev\"," ++
        "\"source\":\"path\",\"path\":\"dev\"},{\"name\":\"core\",\"source\":\"builtin\"}]," ++
        "\"kit\":null,\"lock_rows\":0,\"trust\":\"no lockfile\",\"private\":false," ++
        "\"nda\":false}", "project.info", "{}");
}

test "doc.tree: a bench's and a cell's hierarchy with the burn-down count" {
    var f: Fx = undefined;
    try f.init(.{});
    defer f.deinit();
    const bench = try f.ok("doc.tree", "{\"cell\":\"tb.shbench\"}");
    try has(bench, "{\"cell\":\"tb.shbench\",\"burn_down\":0,\"tree\":{\"roots\":[" ++
        "{\"path\":\"/X1\"");
    try has(bench, "\"cell\":\"top\"");
    try t.expect(std.mem.indexOf(u8, bench, "\"config\"") == null);
    const cell = try f.ok("doc.tree", "{\"cell\":\"top.shcomp\",\"response_format\":\"detailed\"}");
    try has(cell, "\"tree\":{\"config\":null,\"roots\":[{\"path\":\"\",\"cell\":\"top\"");
    try has(cell, "\"children\":[{\"path\":\"/x1\",\"cell\":\"inv\",\"impl\":\"sch\"");
    try t.expectEqualStrings(
        "dev/pmos.shprim: doc.tree takes a .shcomp or a .shbench",
        try f.bad("doc.tree", "{\"cell\":\"dev/pmos.shprim\"}"),
    );
}

test "check: a clean cell is ok; a cell naming a missing one lists the error" {
    var f: Fx = undefined;
    try f.init(.{});
    defer f.deinit();
    const ok = try f.ok("check", "{\"cell\":\"top.shcomp\"}");
    try has(ok, "{\"cell\":\"top.shcomp\",\"view\":\"saved\",\"digest\":\"");
    try has(ok, "\"ok\":true,\"errors\":[],\"warnings\":[],\"freeze_mismatches\":[]}");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "broken.shcomp", .data = "schemify 1 shcomp\n\n" ++
        "impl sch schematic\n\ninst x00001 ./nowhere\n  at 0 0 R0\n  name X1\n" });
    try f.holds("\"ok\":false,\"errors\":[\"E", "check", "{\"cell\":\"broken.shcomp\"}");
    // A model whose ports come in another order than the pins is a warning: nothing stops.
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "amp.shprim", .data = "schemify 1 shprim\n\n" ++
        "pin a in 0 0\npin b out 20 0\n\nimpl va veriloga\n\nbody va\n" ++
        "  | module amp(b, a); endmodule\n" });
    const tb = "schemify 1 shbench\n\ninst x00001 ./amp\n  at 0 0 R0\n  name X1\n" ++
        "wire x00002 0 0 0 20\nwire x00003 0 20 20 20\nwire x00004 20 20 20 0\n";
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "amp_tb.shbench", .data = tb });
    const swapped = "\"ok\":true,\"errors\":[],\"warnings\":[\"W040 amp va: model `va`: line 1: " ++
        "port `b` stands where the instance line passes `a`\"]";
    try f.holds(swapped, "check", "{\"cell\":\"amp_tb.shbench\"}");
    // The cell itself is only a model: no schematic's ports are asked for.
    try f.holds(swapped, "check", "{\"cell\":\"amp.shprim\"}");
}

test "netlist.emit: the deck, its lines, its errors; a bad dialect is refused" {
    var f: Fx = undefined;
    try f.init(.{});
    defer f.deinit();
    const r = try f.ok("netlist.emit", "{\"cell\":\"tb.shbench\",\"dialect\":\"ngspice\"}");
    try has(r, "{\"cell\":\"tb.shbench\",\"dialect\":\"ngspice\",\"errors\":[],\"warnings\":" ++
        "[\"W016 tb in: net `in` has a single connection\",");
    try has(r, "\"lines\":16,\"netlist\":\"* tb (schemify ngspice)\\nX1 in out top\\n.tran 1u 1m");
    try has(r, ".subckt top IN OUT");
    try has(
        try f.bad("netlist.emit", "{\"cell\":\"tb.shbench\",\"dialect\":\"pspice\"}"),
        "netlist.emit `dialect`: `pspice` is not one of `ngspice`",
    );
}

test "netlist.script: the builder script and its gap lines" {
    var f: Fx = undefined;
    try f.init(.{});
    defer f.deinit();
    const r = try f.ok("netlist.script", "{\"cell\":\"tb.shbench\"}");
    try has(r, "{\"cell\":\"tb.shbench\",\"script\":\"import sprack");
    try has(r, "c.write(\\\"tb.ngspice.cir\\\", \\\"ngspice\\\")");
    try has(r, "\"gaps\":[");
}

test "netlist.dialects: every dialect, whether it starts a simulator, and why not" {
    var f: Fx = undefined;
    try f.init(.{});
    defer f.deinit();
    const r = try f.ok("netlist.dialects", "{}");
    try has(r, "{\"word\":\"ngspice\",\"ext\":\"spice\",\"simulator\":true," ++
        "\"runs_on\":\"ngspice\"}");
    try has(r, "{\"word\":\"cdl\",\"ext\":\"cdl\",\"simulator\":false,\"runs_on\":\"ngspice\"}");
    try has(r, "{\"word\":\"verilog\",\"ext\":\"v\",\"simulator\":false,\"runs_on\":\"ngspice\"}");
}

test "pdk.devices: a library's devices with pins at R0 and parameter ranges" {
    var f: Fx = undefined;
    try f.init(.{});
    defer f.deinit();
    const r = try f.ok("pdk.devices", "{\"lib\":\"dev\"}");
    try has(r, "{\"lib\":\"dev\",\"devices\":[");
    try has(r, "{\"name\":\"D\",\"dir\":\"inout\",\"x\":20,\"y\":30}");
    try has(r, "{\"name\":\"W\",\"default\":\"2\",\"min\":null,\"max\":null,\"step\":null," ++
        "\"grid\":null}");
    try t.expectEqualStrings(
        "no library `nope`; the project has dev, core",
        try f.bad("pdk.devices", "{\"lib\":\"nope\"}"),
    );
}

test "pdk.info: no tech map, and the pinned one" {
    var f: Fx = undefined;
    try f.init(.{});
    defer f.deinit();
    try f.eq("{\"active\":false,\"note\":\"the project has no tech map\"}", "pdk.info", "{}");
    try f.tmp.dir.writeFile(t.io, .{
        .sub_path = "schemify.project",
        .data = "schemify 1 project\n\nlib dev path dev\nlib tech map tech.map\n",
    });
    try f.tmp.dir.writeFile(t.io, .{
        .sub_path = "tech.map",
        .data = "schemify 1 techmap\n  pdk demo\n  simulator xyce\n  vdd 1.8\n\n" ++
            "class nmos core\n  cell dev:nmos\n",
    });
    try f.holds(
        "{\"active\":true,\"pdk\":\"demo\",\"vdd\":\"1.8\",\"simulator\":\"xyce\"",
        "pdk.info",
        "{}",
    );
    try f.holds("\"recipe\":false,\"installs\":[],\"decks\":[]}", "pdk.info", "{}");
    // Each key once: `active` is the kit's, the versions are `installs`.
    const one = try f.ok("pdk.info", "{}");
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, one, "\"active\":"));
    // A family with a recipe: its corners, model files and (imported) device note.
    try f.tmp.dir.writeFile(t.io, .{
        .sub_path = "tech.map",
        .data = "schemify 1 techmap\n  pdk sky130\n  vdd 1.8\n\nclass nmos core\n  cell dev:nmos\n",
    });
    const r = try f.ok("pdk.info", "{}");
    try has(r, "\"recipe\":true,\"corners\":[\"tt\",\"ff\",\"ss\",\"sf\",\"fs\"],\"model_files\":" ++
        "[\"<kit>/sky130A/libs.tech/combined/sky130.lib.spice\"]");
    try has(r, "\"devices\":[],\"devices_note\":\"01v8 nfet and pfet");
}

test "settings.list: rows with value, default, layer and locks" {
    var f: Fx = undefined;
    try f.init(.{});
    defer f.deinit();
    try t.expectEqualStrings(
        "settings.list: no config in this run",
        try f.bad("settings.list", "{}"),
    );
    var reqs: std.ArrayList(config.Request) = .empty;
    const src: config.Sources = .{ .init = "schemify.opt.snap = 5\n" };
    var cfg = try config.Config.load(t.allocator, .user, &src, .{}, f.arena.allocator(), &reqs);
    defer cfg.deinit();
    f.h.ports.config = &cfg;
    const r = try f.ok("settings.list", "{\"query\":\"snap\"}");
    try has(r, "{\"settings\":[{\"key\":\"snap\"");
    try has(r, "\"value\":\"5\",\"default\":\"10\",\"layer\":\"User\",\"locked\":false," ++
        "\"user_only\":false}");
    try f.eq("{\"settings\":[],\"total\":0}", "settings.list", "{\"section\":\"nonesuch\"}");
}

test "keymap.list: the config's rows, filtered" {
    var f: Fx = undefined;
    try f.init(.{});
    defer f.deinit();
    var reqs: std.ArrayList(config.Request) = .empty;
    const src: config.Sources = .{ .init = "schemify.keymap.set('w', 'tools.insert_wire')\n" ++
        "schemify.keymap.set('x', 'edit.escape', { when = 'tool.wire' })\n" };
    var cfg = try config.Config.load(t.allocator, .user, &src, .{}, f.arena.allocator(), &reqs);
    defer cfg.deinit();
    f.h.ports.config = &cfg;
    try f.holds(
        "{\"keymaps\":[{\"chord\":\"x\",\"command\":\"edit.escape\",\"context\":" ++
            "\"tool.wire\",\"description\":\"\",\"set_by\":\"config\"}],\"total\":1}",
        "keymap.list",
        "{\"query\":\"escape\"}",
    );
    try f.holds("\"chord\":\"w\"", "keymap.list", "{}");
    // The composed UI's rows follow, unless a config row binds the chord in that context.
    f.h.ports.ui = .{
        .ctx = undefined,
        .select_get = noUi,
        .select_set = noUiSet,
        .state = noUi,
        .edit_show = noUiShow,
        .waves_show = noUiWaves,
        .keymap_rows = keyRows,
    };
    const all = try f.ok("keymap.list", "{}");
    try has(all, "{\"chord\":\"Ctrl+A\",\"command\":\"edit.select_all\",\"context\":\"\"," ++
        "\"description\":\"\",\"set_by\":\"built-in\"}");
    try has(all, "\"total\":3}");
    try t.expect(std.mem.indexOf(u8, all, "tools.old_wire") == null); // `w` is the config's
    try f.holds("\"total\":1}", "keymap.list", "{\"query\":\"select_all\"}");
}

const Res = platform.Res([]const u8);

fn noUi(_: *anyopaque, _: std.mem.Allocator) std.mem.Allocator.Error!Res {
    return .{ .err = "no ui" };
}
fn noUiSet(_: *anyopaque, _: std.mem.Allocator, _: ports.Ui.Pick) std.mem.Allocator.Error!Res {
    return .{ .err = "no ui" };
}
fn noUiShow(_: *anyopaque, _: std.mem.Allocator, _: []const u8) std.mem.Allocator.Error!Res {
    return .{ .err = "no ui" };
}
fn noUiWaves(_: *anyopaque, _: std.mem.Allocator, _: ports.Ui.Waves) std.mem.Allocator.Error!Res {
    return .{ .err = "no ui" };
}
fn keyRows(_: *anyopaque, _: std.mem.Allocator) std.mem.Allocator.Error![]const ports.Ui.KeyRow {
    const rows = [_]ports.Ui.KeyRow{
        .{ .chord = "Ctrl+A", .command = "edit.select_all", .context = "always" },
        .{ .chord = "W", .command = "tools.old_wire", .context = "always" },
    };
    return &rows;
}

test "file.search: lines of project files, with path and line; globs and limits" {
    var f: Fx = undefined;
    try f.init(.{});
    defer f.deinit();
    const r = try f.ok("file.search", "{\"query\":\"inst\",\"glob\":\"top.*\"}");
    try has(r, "{\"matches\":[{\"path\":\"top.shcomp\",\"line\":");
    try has(r, "\"text\":\"inst x00001 ./inv\"");
    try t.expect(std.mem.indexOf(u8, r, "inv.shcomp") == null);
    try f.holds("\"more\":\"", "file.search", "{\"query\":\"pin\",\"limit\":2}");
    try has(try f.bad("file.search", "{\"query\":\"\"}"), "file.search `query`: is empty");
}

test "doc.find: objects with their ids, by kind, name and net" {
    var f: Fx = undefined;
    try f.init(.{});
    defer f.deinit();
    const r = try f.ok("doc.find", "{\"path\":\"top.shcomp\",\"kind\":\"inst\"}");
    try has(r, "{\"id\":\"x00001\",\"kind\":\"inst\",\"name\":\"x1\",\"cell\":\"./inv\"," ++
        "\"pins\":[");
    try has(r, "\"total\":2}");
    const mid = try f.ok("doc.find", "{\"path\":\"top.shcomp\",\"net\":\"mid\"}");
    try has(mid, "{\"id\":\"n00001\",\"kind\":\"label\",\"text\":\"mid\"}");
    try has(mid, "\"name\":\"x2\"");
    try t.expectEqualStrings(
        "doc.find: no objects of kind `net` here (inst, wire, label, port)",
        try f.bad("doc.find", "{\"path\":\"top.shcomp\",\"kind\":\"net\"}"),
    );
    // A cell that is not there is refused by every read of one, not read as a new empty cell.
    for ([_][2][]const u8{
        .{ "doc.find", "{\"path\":\"gone.shcomp\"}" },
        .{ "netlist.read", "{\"cell\":\"gone.shcomp\"}" },
        .{ "elab.nets", "{\"cell\":\"gone.shcomp\"}" },
    }) |c| try has(try f.bad(c[0], c[1]), "gone.shcomp: no such cell");
    // No `path`: the project's cells, each object naming its cell.
    const all = try f.ok("doc.find", "{\"kind\":\"inst\",\"query\":\"x1\"}");
    try has(all, "{\"path\":\"top.shcomp\",\"id\":\"x00001\",\"kind\":\"inst\"");
    try has(all, "\"cells\":");
}

test "elab.nets: each net's ports, instance pins and labels, with flags" {
    var f: Fx = undefined;
    try f.init(.{});
    defer f.deinit();
    const r = try f.ok("elab.nets", "{\"cell\":\"top.shcomp\"}");
    try has(r, "{\"net\":\"IN\",\"ports\":[\"IN\"],\"instances\":[\"x1.A\"],\"labels\":0,");
    try has(r, "{\"net\":\"mid\",\"ports\":[],\"instances\":[\"x1.Y\",\"x2.A\"],\"labels\":1,");
    try f.holds("\"total\":1", "elab.nets", "{\"cell\":\"top.shcomp\",\"net\":\"mid\"}");
}

test "doc.diff: two files, or the saved file against the open document" {
    var f: Fx = undefined;
    try f.init(.{});
    defer f.deinit();
    const a = f.arena.allocator();
    const path = FIXTURE ++ "top.shcomp";
    const top = try std.Io.Dir.cwd().readFileAlloc(t.io, path, a, .limited(1 << 20));
    const edited = try std.mem.replaceOwned(u8, a, top, "wp 4", "wp 8");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "top2.shcomp", .data = edited });
    try f.holds(
        "{\"a\":\"top.shcomp\",\"b\":\"top2.shcomp\",\"same\":false,\"changes\":[\"~ inst",
        "doc.diff",
        "{\"a\":\"top.shcomp\",\"b\":\"top2.shcomp\"}",
    );
    try f.eq(
        "{\"a\":\"top.shcomp\",\"b\":\"top.shcomp\",\"same\":true,\"changes\":[]}",
        "doc.diff",
        "{\"a\":\"top.shcomp\",\"b\":\"top.shcomp\"}",
    );
    try t.expectEqualStrings(
        "doc.diff: no editor in this run: name `b`",
        try f.bad("doc.diff", "{\"a\":\"top.shcomp\"}"),
    );
}

const FuncResult = elab.values.FuncResult;
const Alloc = std.mem.Allocator;
const Reads = Alloc.Error!platform.Res([]const u8);

/// A store door that answers each read with a fixed JSON text and notes what it was asked.
const FakeStore = struct {
    asked: std.ArrayList(u8) = .empty,
    a: Alloc,

    fn port(s: *FakeStore) ports.Store {
        return .{
            .ctx = s,
            .run = run,
            .list = list,
            .info = info,
            .installed = installed,
            .kits = kits,
        };
    }

    fn run(
        _: *anyopaque,
        _: Alloc,
        _: ports.Store.Verb,
        _: []const u8,
        _: []const u8,
        _: []const u8,
    ) Reads {
        return .{ .err = "unused" };
    }

    fn note(ctx: *anyopaque, what: []const u8) Alloc.Error!void {
        const s: *FakeStore = @ptrCast(@alignCast(ctx));
        try s.asked.print(s.a, "{s};", .{what});
    }

    fn list(ctx: *anyopaque, _: Alloc) Reads {
        try note(ctx, "list");
        return .{ .ok = "{\"rows\":[{\"kind\":\"pdk\",\"name\":\"sky130\",\"installed\":false}]}" };
    }

    fn info(ctx: *anyopaque, a: Alloc, kind: []const u8, name: []const u8) Reads {
        try note(ctx, try std.fmt.allocPrint(a, "info {s} {s}", .{ kind, name }));
        if (std.mem.eql(u8, name, "nope")) return .{ .err = "no pdk `nope` in the store" };
        return .{ .ok = "{\"name\":\"sky130\",\"publisher\":\"skywater\"}" };
    }

    fn installed(ctx: *anyopaque, a: Alloc, kind: []const u8) Reads {
        try note(ctx, try std.fmt.allocPrint(a, "installed [{s}]", .{kind}));
        return .{ .ok = "{\"packages\":[]}" };
    }

    fn kits(ctx: *anyopaque, _: Alloc) Reads {
        try note(ctx, "kits");
        return .{ .ok = "{\"kits\":[],\"families\":[\"sky130\"]}" };
    }
};

test "store.list, store.info, packages.list and pdk.list go through the store's read door" {
    var f: Fx = undefined;
    try f.init(.{});
    defer f.deinit();
    try t.expectEqualStrings(
        "store.list: the store is not reachable from this run",
        try f.bad("store.list", "{}"),
    );
    try t.expectEqualStrings(
        "pdk.list: the store is not reachable from this run",
        try f.bad("pdk.list", "{}"),
    );
    var store: FakeStore = .{ .a = f.arena.allocator() };
    f.h.ports.store = store.port();
    try f.eq(
        "{\"rows\":[{\"kind\":\"pdk\",\"name\":\"sky130\",\"installed\":false}]}",
        "store.list",
        "{}",
    );
    try f.eq(
        "{\"name\":\"sky130\",\"publisher\":\"skywater\"}",
        "store.info",
        "{\"kind\":\"pdk\",\"name\":\"sky130\"}",
    );
    try t.expectEqualStrings(
        "store.info: no pdk `nope` in the store",
        try f.bad("store.info", "{\"kind\":\"pdk\",\"name\":\"nope\"}"),
    );
    try f.eq("{\"packages\":[]}", "packages.list", "{\"kind\":\"theme\"}");
    _ = try f.ok("packages.list", "{}");
    try f.eq("{\"kits\":[],\"families\":[\"sky130\"]}", "pdk.list", "{}");
    try t.expectEqualStrings(
        "list;info pdk sky130;info pdk nope;installed [theme];installed [];kits;",
        store.asked.items,
    );
}

test "expr.eval: an expression, in a bench's scope" {
    var f: Fx = undefined;
    try f.init(.{});
    defer f.deinit();
    try f.eq(
        "{\"expr\":\"2*3k\",\"value\":6000,\"text\":\"6000\"}",
        "expr.eval",
        "{\"expr\":\"2*3k\"}",
    );
    try f.tmp.dir.writeFile(t.io, .{
        .sub_path = "vars.shbench",
        .data = "schemify 1 shbench\n\nvar R 3.3k\n",
    });
    try f.eq(
        "{\"expr\":\"2*R\",\"value\":6600,\"text\":\"6600\"}",
        "expr.eval",
        "{\"expr\":\"2*R\",\"cell\":\"vars.shbench\"}",
    );
    try has(try f.bad("expr.eval", "{\"expr\":\"2*R\"}"), "name a bench with `cell`");
    try has(try f.bad("expr.eval", "{\"expr\":\"plug.vgs(1)\"}"), "X006");
    // A cell's own parameters, and the plugin functions of the run.
    try f.eq(
        "{\"expr\":\"wp+wn\",\"value\":3,\"text\":\"3\"}",
        "expr.eval",
        "{\"expr\":\"wp+wn\",\"cell\":\"inv.shcomp\"}",
    );
    f.h.ports.funcs = .{ .callFn = twice };
    try f.eq(
        "{\"expr\":\"plug.twice(wp)\",\"value\":4,\"text\":\"4\"}",
        "expr.eval",
        "{\"expr\":\"plug.twice(wp)\",\"cell\":\"inv.shcomp\"}",
    );
}

fn twice(_: ?*anyopaque, name: []const u8, args: []const expr.Value) ?elab.values.FuncResult {
    if (!std.mem.eql(u8, name, "plug.twice")) return null;
    return .{ .value = .{ .num = args[0].num * 2 } };
}

test "results.list and sim.log: saved runs, and a job's output and error lines" {
    var f: Fx = undefined;
    try f.init(.{});
    defer f.deinit();
    const bench = "{\"bench\":\"tb.shbench\"}";
    try f.eq("{\"bench\":\"tb.shbench\",\"runs\":[]}", "results.list", bench);
    try has(try f.bad("sim.log", bench), "no saved run");
    const dir = ".schemify/runs/0123456789abcdef";
    try f.tmp.dir.createDirPath(t.io, dir ++ "/0");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = dir ++ "/bench", .data = "tb\n" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = dir ++ "/results", .data = "x\n" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = dir ++ "/0/stdout.log", .data = "a\nb\nc\n" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = dir ++ "/0/deck.log", .data = "deck failed\n" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = dir ++ "/0/stderr.log", .data = "no model\n" });
    try f.holds(
        "{\"bench\":\"tb.shbench\",\"runs\":[{\"run\":\"0123456789abcdef\"," ++
            "\"dir\":\".schemify/runs/0123456789abcdef\"," ++
            "\"jobs\":1,\"saved\":",
        "results.list",
        bench,
    );
    // The bench changed after the run: put the run's results file in the past.
    try f.tmp.dir.setTimestamps(t.io, dir ++ "/results", .{
        .modify_timestamp = .{ .new = .fromNanoseconds(1_000_000_000) },
    });
    try f.holds("\"stale\":true}]}", "results.list", bench);
    try f.eq(
        "{\"bench\":\"tb.shbench\",\"job\":0,\"file\":\"log\",\"lines_total\":3,\"offset\":1," ++
            "\"text\":\"b\\nc\"}",
        "sim.log",
        "{\"bench\":\"tb.shbench\",\"offset\":1}",
    );
    try f.eq(
        "{\"bench\":\"tb.shbench\",\"job\":0,\"file\":\"errors\",\"lines_total\":2," ++
            "\"offset\":0,\"text\":\"deck failed\\nno model\"}",
        "sim.log",
        "{\"bench\":\"tb.shbench\",\"file\":\"errors\"}",
    );
    try f.holds(
        "\"text\":\"a\",\"more\":\"2 more lines: offset 1\"",
        "sim.log",
        "{\"bench\":\"tb.shbench\",\"limit\":1}",
    );
}
