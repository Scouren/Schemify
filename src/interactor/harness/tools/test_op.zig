//! Runs an agent reads an operating point from, through the tool door: a width that is a plugin
//! function is simulated and follows a sweep, `waves.op` answers in schematic names with every MOS
//! device's point, `waves.measure` names its functions, and the `sim.*` and `waves.*` examples
//! work. The runs need SPRack (`SCHEMIFY_SPRACK`), the operating points also `ngspice`; those cases
//! skip without them.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const elab = @import("../../../entity/elab/elab.zig");
const expr = @import("../../../entity/expr/expr.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const run_entity = @import("../../../entity/run/run.zig");
const waves_measure = @import("waves_measure.zig");
const jobs = @import("test_jobs.zig");
const has = jobs.has;

/// `gmid.w(x)` = 2 x while it is on; then it gives no answer.
const Gmid = struct {
    on: bool = true,

    fn funcs(g: *Gmid) elab.Funcs {
        return .{ .ctx = g, .callFn = twice };
    }

    fn twice(ctx: ?*anyopaque, name: []const u8, args: []const expr.Value) ?elab.values.FuncResult {
        const g: *Gmid = @ptrCast(@alignCast(ctx.?));
        if (!g.on or !std.mem.eql(u8, name, "gmid.w")) return null;
        const x: f64 = switch (args[0]) {
            .int => |i| @floatFromInt(i),
            .num => |x| x,
            else => return null,
        };
        return .{ .value = .{ .num = 2 * x } };
    }
};

const AMP = "schemify 1 shprim\n\npin a inout 0 0\npin b inout 0 20\n\nparam W 1\n\n" ++
    "impl spice spice\n  format spice \"R{name} {a} {b} 1k tc1={W}\"\n";

/// The bench: the amp's width is `W`, the function of the swept `X` (with `cached` lines).
fn bench(a: std.mem.Allocator, cached: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "schemify 1 shbench\n\ninst 0aaaaa ./amp\n  at 0 0 R0\n" ++
        "  name X1\n  W W\n\nlabel 0bbbba 0 0 R0 out\nlabel 0bbbbb 0 20 R0 0\n\nvar X 1\n" ++
        "var W \"gmid.w(X)\"\n{s}\nsweep sx\n  var X\n  values 1 2 4\n\n" ++
        "output gain \"at(v(out), 1m)\"\n\ncode tran spice\n  | .tran 1u 1m\n", .{cached});
}

const ARGS = "{\"bench\":\"eq_tb.shbench\"}";
const SWEEP = "{\"bench\":\"eq_tb.shbench\",\"sweeps\":[\"sx\"]}";
const DETAILED = "{\"bench\":\"eq_tb.shbench\",\"response_format\":\"detailed\"}";

fn widthBench(fx: *jobs.Fx, cached: []const u8) !void {
    try fx.init("1.0", jobs.GAIN_SIM);
    errdefer fx.deinit();
    const tb = try bench(fx.arena.allocator(), cached);
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "amp.shprim", .data = AMP });
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "eq_tb.shbench", .data = tb });
}

/// Starts `tool` and waits for its task; the refusal is shown.
fn run(fx: *jobs.Fx, tool: []const u8, args: []const u8) ![]const u8 {
    const r = try fx.go(tool, args);
    if (r != .done) std.debug.print("{s}: {s}\n", .{ tool, r.err });
    if (r != .done) return error.TestUnexpectedResult;
    return fx.wait(jobs.taskOf(r));
}

fn want(hay: []const u8, needle: []const u8) !void {
    if (!has(hay, needle)) std.debug.print("no {s} in {s}\n", .{ needle, hay });
    try t.expect(has(hay, needle));
}

test "a width that is a plugin function runs, and follows the sweep" {
    try jobs.sprackOrSkip();
    var fx: jobs.Fx = undefined;
    try widthBench(&fx, "  cached 7 0123456789abcdef\n");
    defer fx.deinit();
    var g: Gmid = .{};
    fx.h.ports.funcs = g.funcs();
    try want(try run(&fx, "sim.sweep", SWEEP), "\"jobs\":3,\"done\":3");
    const res = (try fx.go("results.read", DETAILED)).done;
    // Never the cached 7.
    for ([_][]const u8{ "{\"gain\":2}", "{\"gain\":4}", "{\"gain\":8}" }) |x| try want(res, x);
}

test "without the function a run is refused by its name, whether or not a value is cached" {
    for ([_][]const u8{ "", "  cached 7 0123456789abcdef\n" }) |cached| {
        var fx: jobs.Fx = undefined;
        try widthBench(&fx, cached);
        defer fx.deinit();
        const r = try fx.go("sim.run", ARGS);
        try t.expect(r == .err);
        try want(r.err, "plugin function `gmid.w`");
    }
}

test "a function that stops answering fails the jobs it was for, never runs a cached value" {
    try jobs.sprackOrSkip();
    var fx: jobs.Fx = undefined;
    try widthBench(&fx, "  cached 7 0123456789abcdef\n");
    defer fx.deinit();
    var g: Gmid = .{};
    fx.h.ports.funcs = g.funcs();
    const r = try fx.go("sim.sweep", SWEEP);
    try t.expect(r == .done);
    g.on = false; // the bench was opened and gated; the jobs' own elaborations find it gone
    const settled = try fx.wait(jobs.taskOf(r));
    try want(settled, "\"jobs\":3,\"done\":0,\"failed\":3");
    try want(settled, "plugin function `gmid.w`");
    try t.expect(!has(settled, "job 1:")); // one reason, said once
}

const OP_TB = "schemify 1 shbench\n\n" ++
    "inst 0aaaaa ./nmos\n  at 0 0 R0\n  name M1\n  W W\n" ++
    "inst 0aaaab ./xfet\n  at 200 0 R0\n  name M3\n" ++
    "inst 0aaaac ./stage\n  at 400 0 R0\n  name X1\n" ++
    "inst 0aaaad ./pmos\n  at 600 0 R0\n  name M4\n" ++
    "inst 0aaaae ./kit\n  at 800 0 R0\n  name M5\n" ++
    "inst 0aaaaf ./odd\n  at 1000 0 R0\n  name M6\n\n" ++
    "label 0b0001 0 0 R0 out\nlabel 0b0002 0 20 R0 in\nlabel 0b0003 0 40 R0 0\n" ++
    "label 0b0004 0 60 R0 0\nlabel 0b0005 200 0 R0 out\nlabel 0b0006 200 20 R0 in\n" ++
    "label 0b0007 200 40 R0 0\nlabel 0b0008 200 60 R0 0\nlabel 0b0009 360 0 R0 out\n" ++
    "label 0b000a 360 20 R0 in\nlabel 0b000b 600 0 R0 low\nlabel 0b000c 600 20 R0 in\n" ++
    "label 0b000d 600 40 R0 out\nlabel 0b000e 600 60 R0 out\n" ++
    "label 0b000f 800 0 R0 out\nlabel 0b000g 800 20 R0 in\nlabel 0b000h 800 40 R0 0\n" ++
    "label 0b000p 800 60 R0 0\nlabel 0b000j 1000 0 R0 out\nlabel 0b000k 1000 20 R0 in\n" ++
    "label 0b000q 1000 40 R0 0\nlabel 0b000m 1000 60 R0 0\n\n" ++
    "var X 1\nvar W \"gmid.w(X)\"\n\n" ++
    "code op spice\n  | V1 in 0 0.9\n  | VD out 0 1.8\n  | RL low 0 400k\n" ++
    "  | .model nch nmos level=1 vto=0.5 kp=200u\n  | .model pch pmos level=1 vto=-0.5 kp=80u\n" ++
    "  | .subckt sky130_fd_pr__nfet_01v8 d g s b\n" ++
    "  | msky130_fd_pr__nfet_01v8 d g s b nch w=1u l=1u\n  | .ends\n" ++
    "  | .subckt nch_mac d g s b\n  | main d g s b nch w=1u l=1u\n  | .ends\n" ++
    "  | .subckt odd_nmos d g s b\n  | mq d g s b nch w=1u l=1u\n  | .ends\n  | .op\n";

/// The cells of `OP_TB`: the run fixtures' NMOS, wrapped device and stage, and variants.
fn opCells(fx: *jobs.Fx) !void {
    const a = fx.arena.allocator();
    const Variant = struct { []const u8, []const u8, []const u8, []const u8 };
    for ([_]Variant{
        .{ "nmos.shprim", "nmos.shprim", "w=1u l=1u", "w={W}u l=1u" },
        .{ "nmos.shprim", "pmos.shprim", "nch", "pch" },
        .{ "nmos.shprim", "plain.shprim", "", "" },
        .{ "xfet.shprim", "xfet.shprim", "", "" },
        .{ "xfet.shprim", "kit.shprim", "sky130_fd_pr__nfet_01v8", "nch_mac" },
        .{ "xfet.shprim", "odd.shprim", "sky130_fd_pr__nfet_01v8", "odd_nmos" },
        .{ "amp.shcomp", "stage.shcomp", "./nmos", "./plain" },
    }) |v| {
        const from = try std.fmt.allocPrint(a, "tests/fixtures/run/op/{s}", .{v[0]});
        var text: []const u8 = try std.Io.Dir.cwd().readFileAlloc(t.io, from, a, .limited(1 << 16));
        if (v[2].len > 0) text = try std.mem.replaceOwned(u8, a, text, v[2], v[3]);
        // A parameter row goes before the impl.
        if (std.mem.eql(u8, v[1], "nmos.shprim")) {
            text = try std.mem.replaceOwned(u8, a, text, "impl spice", "param W 1\n\nimpl spice");
        }
        try fx.tmp.dir.writeFile(t.io, .{ .sub_path = v[1], .data = text });
    }
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "op_tb.shbench", .data = OP_TB });
    fx.h.ports.sim.?.command = .{};
}

test "waves.op on ngspice: every MOS device by its schematic name, a gmid.w width simulated" {
    try jobs.sprackOrSkip();
    var fx: jobs.Fx = undefined;
    try fx.init("1.0", jobs.GAIN_SIM);
    defer fx.deinit();
    const a = fx.arena.allocator();
    const prog = std.process.run(a, t.io, .{ .argv = &.{ "ngspice", "--version" } }) catch
        return error.SkipZigTest;
    try t.expect(prog.term == .exited);
    try opCells(&fx);
    var g: Gmid = .{};
    fx.h.ports.funcs = g.funcs();
    const s = try run(&fx, "sim.run", "{\"bench\":\"op_tb.shbench\"}");
    try want(s, "\"done\":1");
    const all = (try fx.go("waves.op", "{\"bench\":\"op_tb.shbench\"}")).done;
    if (t.environ.getPosix("SCHEMIFY_SHOW_OP") != null) std.debug.print("{s}\n", .{all});
    // The square law: vgs 0.9, vth 0.5, kp 200u, W/L 1: id 16 uA, gm 80 uS, vdsat 0.4.
    for ([_][]const u8{ "M3", "M5", "X1/M2" }) |i| {
        const point = "\"id\":1.6e-5,\"gm\":8e-5,";
        const head = try std.fmt.allocPrint(a, "{{\"inst\":\"{s}\",{s}", .{ i, point });
        try want(all, head);
    }
    // M1's width is gmid.w(1) = 2 um: twice the current.
    try want(all, "{\"inst\":\"M1\",\"id\":3.2e-5,\"gm\":0.00016,");
    try want(all, "\"gm_id\":5,\"vgs\":0.9,\"vds\":1.8,\"vdsat\":0.4,\"margin\":1.4," ++
        "\"region\":\"sat\"");
    // Re-measured, the bench is netlisted again: with the same functions.
    const id = "{\"bench\":\"op_tb.shbench\",\"expr\":\"op(M1, id)\"}";
    const measured = try fx.go("waves.measure", id);
    if (measured == .err) std.debug.print("{s}\n", .{measured.err});
    try want(measured.done, "\"value\":3.2");
    // The PMOS (vsg 0.9, kp 80u, 6.4 uA into 400k) is in triode: the smallest margin, first.
    try want(all, "\"devices\":[{\"inst\":\"M4\",\"id\":4.");
    const one = (try fx.go("waves.op", "{\"bench\":\"op_tb.shbench\",\"devices\":[\"M4\"]}")).done;
    try want(one, "\"region\":\"triode\"");
    try want(one, "\"vth\":0.5");
    // A kit whose inner device has another name is said to be missing, never listed as zeros.
    try t.expect(!has(all, "\"inst\":\"M6\""));
    try want(all, "\"missing\":[\"M6\"]");
    // The wrapped device asked for no `von`, so its threshold is not known: null, never 0.
    const m3 = (try fx.go("waves.op", "{\"bench\":\"op_tb.shbench\",\"devices\":[\"M3\"]}")).done;
    try want(m3, "\"vth\":null");
    const log = (try fx.go("sim.log", "{\"bench\":\"op_tb.shbench\",\"file\":\"errors\"}")).done;
    try t.expect(!has(log, "unrecognized variable"));
}

test "a bench with a .tran saves a bounded number of devices" {
    try jobs.sprackOrSkip();
    var fx: jobs.Fx = undefined;
    try fx.init("1.0", jobs.GAIN_SIM);
    defer fx.deinit();
    const a = fx.arena.allocator();
    try opCells(&fx);
    fx.h.ports.sim.?.command = .{ .path = "sh", .args = &fx.sim_args };
    var tb: std.ArrayList(u8) = .empty;
    try tb.appendSlice(a, "schemify 1 shbench\n\n");
    // Crockford base32 has every digit, so a decimal number is an id.
    for (0..70) |k| try tb.print(a, "inst {d:0>6} ./plain\n  at {d} 0 R0\n  name M{d}\n", .{
        k + 1, k * 100, k,
    });
    try tb.appendSlice(a, "\ncode a spice\n  | .op\n  | .tran 1u 1m\n");
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "many_tb.shbench", .data = tb.items });
    _ = try run(&fx, "sim.run", "{\"bench\":\"many_tb.shbench\"}");
    var dirs = try fx.tmp.dir.openDir(t.io, ".schemify/runs", .{ .iterate = true });
    defer dirs.close(t.io);
    var it = dirs.iterate();
    const name = try a.dupe(u8, (try it.next(t.io)).?.name);
    const at = try std.fmt.allocPrint(a, "{s}/0/netlist.cir", .{name});
    const deck = try dirs.readFileAlloc(t.io, at, a, .limited(1 << 20));
    try t.expectEqual(@as(usize, 64), std.mem.count(u8, deck, "[gm]"));
}

test "waves.op of a run without device data says what to do next" {
    try jobs.sprackOrSkip();
    var fx: jobs.Fx = undefined;
    const bare = "printf 'Title: f\\nPlotname: Operating Point\\nFlags: real\\n" ++
        "No. Variables: 1\\nNo. Points: 1\\nVariables:\\n 0 v(out) voltage\\nValues:\\n0 0.5\\n' > \"$2\"\n";
    try fx.init("1.0", bare);
    defer fx.deinit();
    _ = try run(&fx, "sim.run", "{\"bench\":\"eq_tb.shbench\",\"configs\":[\"golden\"]}");
    const op = (try fx.go("waves.op", ARGS)).done;
    try want(op, "\"v(out)\":0.5");
    try want(op, "\"next\":\"");
}

test "waves.measure: an unknown function is refused with the nearest and every signature" {
    var fx: jobs.Fx = undefined;
    try fx.init("1.0", jobs.GAIN_SIM);
    defer fx.deinit();
    try saveOta(&fx);
    const f = (try fx.go("waves.measure", "{\"bench\":\"ota/ota_tb.shbench\",\"expr\":" ++
        "\"cros(v(out), 0.5)\"}")).err;
    try want(f, "unknown function `cros`");
    try want(f, "nearest: cross(y,level,edge?,n?)");
    try want(f, "settle(y,tol)");
    const r = (try fx.go("waves.measure", "{\"bench\":\"ota/ota_tb.shbench\",\"expr\":" ++
        "\"rise(v(out), 0.1, 0.9)\"}")).err;
    try want(r, "unknown function `rise`");
}

/// A saved run of `ota/ota_tb.shbench`, as the examples name it: a ramp on `v(out)` and an
/// operating point with M1 and M2.
fn saveOta(fx: *jobs.Fx) !void {
    const tb = "schemify 1 shbench\n\ncode a spice\n  | .op\n  | .tran 1u 1m\n";
    const raw = "Title: t\nPlotname: Operating Point\nFlags: real\nNo. Variables: 4\n" ++
        "No. Points: 1\nVariables:\n 0 v(out) voltage\n 1 @m1[gm] admittance\n" ++
        " 2 @m2[gm] admittance\n 3 i(@m1[id]) current\nValues:\n0 0.9\n 1e-4\n 2e-4\n 1e-5\n" ++
        "Title: t\nPlotname: Transient Analysis\nFlags: real\nNo. Variables: 2\n" ++
        "No. Points: 3\nVariables:\n 0 time time\n 1 v(out) voltage\nValues:\n0 0\n 0\n" ++
        "1 0.5\n 0.5\n2 1\n 1\n";
    const a = fx.arena.allocator();
    var js = run_entity.Jobs.init(a);
    var err: run_entity.PlanError = .{};
    _ = try js.push(a, .{}, &err);
    js.state.items[0] = .done;
    const plan: run_entity.Plan = .{};
    var res = try run_entity.Results.init(a, &plan, @splat(0));
    try res.ensure(a, 0);
    var text: std.ArrayList(u8) = .empty;
    try run_entity.results_file.write(a, &js, &res, &text);
    const dir = fx.tmp.dir;
    try dir.createDirPath(t.io, "ota");
    try dir.createDirPath(t.io, ".schemify/runs/r/0");
    for ([_][2][]const u8{
        .{ "ota/ota_tb.shbench", tb },
        .{ ".schemify/runs/r/results", text.items },
        .{ ".schemify/runs/r/bench", "ota/ota_tb\n" },
        .{ ".schemify/runs/r/0/out.raw", raw },
        .{ ".schemify/runs/r/0/stdout.log", "ok\n" },
        .{ ".schemify/runs/r/0/stderr.log", "" },
    }) |f| try dir.writeFile(t.io, .{ .sub_path = f[0], .data = f[1] });
}

test "every example of the waves and sim reads answers on a saved run" {
    var fx: jobs.Fx = undefined;
    try fx.init("1.0", jobs.GAIN_SIM);
    defer fx.deinit();
    try saveOta(&fx);
    var ran: usize = 0;
    for (&toolcenter.table.CORE) |*tool| {
        if (tool.group != .sim and tool.group != .waves) continue;
        // The rows that start something, or need a window: parsed by toolcenter's own tests.
        if (tool.runs != .reads or std.mem.eql(u8, tool.name, "waves.show")) continue;
        if (std.mem.eql(u8, tool.name, "waves.noise")) continue; // test_analog.zig has a noise run
        const r = try fx.go(tool.name, tool.example);
        if (r == .err) std.debug.print("{s} {s}: {s}\n", .{ tool.name, tool.example, r.err });
        try t.expect(r == .done);
        ran += 1;
    }
    try t.expect(ran >= 6);
    const rise = toolcenter.table.lookup("waves.measure").?.example;
    try want((try fx.go("waves.measure", rise)).done, "\"value\":0.8");
}

test "waves.measure's doc lists exactly the evaluator's functions, each with its argument counts" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const listed = try waves_measure.signatures(a);
    // Each listed call compiles with the fewest and the most arguments its signature allows.
    for (listed) |s| {
        var names = std.mem.tokenizeAny(u8, s.args, "(),");
        var least: usize = 0;
        var most: usize = 0;
        var more = false;
        while (names.next()) |n| {
            if (std.mem.eql(u8, n, "...")) more = true else most += 1;
            if (n[n.len - 1] != '?' and n[0] != '.') least += 1;
        }
        for ([_]usize{ least, if (more) most + 4 else most }) |n| {
            try t.expectEqual(@as(?[]const u8, null), try arity(a, s.name, n));
        }
        // One fewer or one more is refused: the signature is not looser than the function.
        if (least > 0) try want((try arity(a, s.name, least - 1)) orelse "", "arguments");
        if (!more) try want((try arity(a, s.name, most + 1)) orelse "", "arguments");
    }
    // The table the evaluator has (its source: the module does not export it).
    const at = "src/entity/expr/builtin.zig";
    const src = try std.Io.Dir.cwd().readFileAlloc(t.io, at, a, .limited(1 << 20));
    var rows: usize = 0;
    var rest: []const u8 = src;
    while (std.mem.indexOf(u8, rest, "row(\"")) |i| {
        rest = rest[i + 5 ..];
        const n = rest[0..std.mem.indexOfScalar(u8, rest, '"').?];
        rows += 1;
        for (listed) |s| {
            if (std.mem.eql(u8, s.name, n)) break;
        } else try want("waves.measure's doc", n);
    }
    try t.expectEqual(rows, listed.len);
}

/// Null when `name` takes `n` arguments, else the refusal (a name where one is wanted).
fn arity(a: std.mem.Allocator, name: []const u8, n: usize) !?[]const u8 {
    var src: std.ArrayList(u8) = .empty;
    try src.print(a, "{s}(", .{name});
    for (0..n) |k| try src.appendSlice(a, if (k == 0) "out" else ",out");
    try src.append(a, ')');
    return switch (try run_entity.plan.compile(a, src.items, .calc)) {
        .ok => null,
        // Only the count is asked here: another refusal means the count was right.
        .err => |e| if (has(e, "arguments, got") or has(e, "unknown function")) e else null,
    };
}
