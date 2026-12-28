//! A run's results as the agent reads them (harness plan T2, T3, T5, T11), through the tool door
//! on ngspice: the five-transistor OTA of the evals at three corners, with a spec that passes,
//! one that fails, one nothing measures, and a tail device in triode at the slow corner.
//! Needs SPRack (`SCHEMIFY_SPRACK`) and `ngspice`; skips without them.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const elab = @import("../../../entity/elab/elab.zig");
const expr = @import("../../../entity/expr/expr.zig");
const jobs = @import("test_jobs.zig");
const has = jobs.has;

const ANALOG = "src/interactor/harness/data/evals/analog/";
const TB = ".shbench";

/// The bench: open loop, with the analyses and records a question needs. `{s}`: code lines.
const BENCH = "schemify 1 shbench\n  corner tt\n\ninst 0aaaaa ./ota\n  at 0 0 R0\n  name X1\n\n" ++
    "label 0bbbba -80 0 R0 inp\nlabel 0bbbbb 80 0 R0 inn\nlabel 0bbbbc -80 40 R0 out\n" ++
    "label 0bbbbd 80 40 R0 ib\nlabel 0bbbbe -80 80 R0 vdd\nlabel 0bbbbf 80 80 R0 0\n\n" ++
    "var CL 1p\n\ncorner ff\n  lib models.lib ff\ncorner ss\n  lib models.lib ss\n" ++
    "corner tt\n  lib models.lib tt\n\noutput gain_db \"db(at(v(out), 10))\"\n" ++
    "output never \"cross(db(v(out)), 500)\"\noutput pm \"phase_margin(v(out))\"\n  unit deg\n" ++
    "output ugb \"ugf(v(out))\"\n\nspec gain_db\n  min 20\nspec never\n  min 1\n" ++
    "spec ugb\n  min 500meg\n\ncode ac spice\n  | VS vdd 0 1.8\n" ++
    "  | VIP inp 0 dc 0.9 ac 1 pulse(0.9 0.95 1n 1n 1n 5u 10u)\n  | VIN inn 0 dc 0.9\n" ++
    "  | IB vdd ib 10u\n  | CLOAD out 0 {{CL}}\n{s}  | .op\n  | .ac dec 20 10 10G\n";

/// The code line of a bench that has two analyses with the same vectors.
const TRAN = "  | .tran 1n 1u\n";

fn ngspice(fx: *jobs.Fx) !void {
    const a = fx.arena.allocator();
    const prog = std.process.run(a, t.io, .{ .argv = &.{ "ngspice", "--version" } }) catch
        return error.SkipZigTest;
    try t.expect(prog.term == .exited);
    fx.h.ports.sim.?.command = .{};
}

fn put(fx: *jobs.Fx, name: []const u8, text: []const u8) !void {
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = text });
}

/// The project: the OTA (edited by `swap`), its models and the bench with `code` lines.
fn ota(fx: *jobs.Fx, swap: [2][]const u8, code: []const u8) !void {
    try jobs.sprackOrSkip();
    try fx.init("1.0", jobs.GAIN_SIM);
    errdefer fx.deinit();
    const a = fx.arena.allocator();
    try ngspice(fx);
    const cwd = std.Io.Dir.cwd();
    const max: std.Io.Limit = .limited(1 << 16);
    const cell = try cwd.readFileAlloc(t.io, ANALOG ++ "size_ota/start/ota.shcomp", a, max);
    const same = swap[0].len == 0;
    const text = if (same) cell else try std.mem.replaceOwned(u8, a, cell, swap[0], swap[1]);
    try put(fx, "ota.shcomp", text);
    try put(fx, "models.lib", try cwd.readFileAlloc(t.io, ANALOG ++ "models.lib", a, max));
    try put(fx, "ota_tb" ++ TB, try std.fmt.allocPrint(a, BENCH, .{code}));
}

fn want(hay: []const u8, needle: []const u8) !void {
    if (!has(hay, needle)) std.debug.print("no {s} in {s}\n", .{ needle, hay });
    try t.expect(has(hay, needle));
}

/// Calls `tool` and expects an answer, which `SCHEMIFY_SHOW_RESULTS` prints.
fn done(fx: *jobs.Fx, tool: []const u8, args: []const u8) ![]const u8 {
    const r = try fx.go(tool, args);
    if (r != .done) std.debug.print("{s} {s}: {s}\n", .{ tool, args, r.err });
    if (r != .done) return error.TestUnexpectedResult;
    if (t.environ.getPosix("SCHEMIFY_SHOW_RESULTS") != null) {
        std.debug.print("{s} {s}\n  {s}\n", .{ tool, args, r.done });
    }
    return r.done;
}

fn refused(fx: *jobs.Fx, tool: []const u8, args: []const u8) ![]const u8 {
    const r = try fx.go(tool, args);
    if (r != .err) std.debug.print("{s} {s}: {s}\n", .{ tool, args, r.done });
    if (r != .err) return error.TestUnexpectedResult;
    return r.err;
}

/// Runs the bench and waits: the settled task's status.
fn simulate(fx: *jobs.Fx, args: []const u8) ![]const u8 {
    const s = try fx.wait(jobs.taskOf(.{ .done = try done(fx, "sim.run", args) }));
    if (t.environ.getPosix("SCHEMIFY_SHOW_RESULTS") != null) std.debug.print("{s}\n", .{s});
    return s;
}

/// The `{"spec":"<name>"...}` object of `text`.
fn row(text: []const u8, name: []const u8) ![]const u8 {
    var buf: [64]u8 = undefined;
    const head = try std.fmt.bufPrint(&buf, "{{\"spec\":\"{s}\"", .{name});
    const at = std.mem.indexOf(u8, text, head) orelse text.len;
    if (at == text.len) std.debug.print("no spec {s} in {s}\n", .{ name, text });
    if (at == text.len) return error.TestUnexpectedResult;
    return text[at .. at + std.mem.indexOfScalar(u8, text[at..], '}').? + 1];
}

const AT = "{\"bench\":\"ota_tb.shbench\",";
const ARGS = "{\"bench\":\"ota_tb.shbench\"}";

test "a run settles with the spec table results.read carries: pass, fail, unmeasured" {
    var fx: jobs.Fx = undefined;
    try ota(&fx, .{ "", "" }, "");
    defer fx.deinit();
    const settled = try simulate(&fx, ARGS);
    try want(settled, "\"jobs\":3,\"done\":3");
    const read = try done(&fx, "results.read", ARGS);
    const a = fx.arena.allocator();
    // The status is JSON text inside the task's answer: the quotes are escaped there or not.
    const plain = try std.mem.replaceOwned(u8, a, settled, "\\\"", "\"");
    for ([_][]const u8{ read, plain }) |text| {
        // The tail device is in triode at ss: the region check fails beside the ugb spec.
        try want(text, "\"verdicts\":{\"pass\":1,\"fail\":2,\"unmeasured\":1}");
        const gain = try row(text, "gain_db");
        try want(gain, "\"unit\":\"dB\",\"min\":20,\"max\":null,\"nominal\":");
        try want(gain, "\"verdict\":\"pass\"");
        const ugb = try row(text, "ugb");
        try want(ugb, "\"unit\":\"Hz\",\"min\":500000000,");
        try want(ugb, "\"corner\":\"ss\"");
        try want(ugb, "\"margin\":-4");
        try want(ugb, "\"verdict\":\"fail\"");
        const never = try row(text, "never");
        try want(never, "\"nominal\":null,\"worst\":null");
        try want(never, "\"verdict\":\"unmeasured\"");
        try want(never, "no answer");
        const region = try row(text, "op.region");
        try want(region, "\"unit\":\"V\"");
        try want(region, "\"corner\":\"ss\"");
        try want(region, "\"verdict\":\"fail\"");
        try want(region, "X1/M5");
    }
    try t.expect(!has(read, "not_run"));
    try want(read, "\"units\":{\"gain_db\":\"dB\",\"never\":\"Hz\",\"pm\":\"deg\",\"ugb\":\"Hz\"}");
}

test "a corner that did not run or did not finish is said, never a pass" {
    var fx: jobs.Fx = undefined;
    try ota(&fx, .{ "", "" }, "");
    defer fx.deinit();
    const one = try simulate(&fx, AT ++ "\"corners\":[\"tt\"]}");
    try want(one, "not_run");
    const read = try done(&fx, "results.read", ARGS);
    try want(read, "\"not_run\":[\"ff\",\"ss\"]");
    // The slow corner's models are gone: its job fails, so a spec that passes elsewhere does not.
    const a = fx.arena.allocator();
    const lib = try fx.tmp.dir.readFileAlloc(t.io, "models.lib", a, .limited(1 << 16));
    const ss = std.mem.indexOf(u8, lib, ".lib ss").?;
    const ff = std.mem.indexOf(u8, lib, ".lib ff").?;
    const broken = try std.mem.concat(a, u8, &.{ lib[0..ss], lib[ff..] });
    try put(&fx, "models.lib", broken);
    // Another design hash, so another run directory.
    const tb = try fx.tmp.dir.readFileAlloc(t.io, "ota_tb.shbench", a, .limited(1 << 16));
    try put(&fx, "ota_tb.shbench", try std.mem.replaceOwned(u8, a, tb, "CL 1p", "CL 2p"));
    _ = try simulate(&fx, ARGS);
    const gain = try row(try done(&fx, "results.read", ARGS), "gain_db");
    try want(gain, "\"corner\":\"ss\"");
    try want(gain, "\"unmeasured\":1");
    try want(gain, "\"verdict\":\"unmeasured\"");
}

test "waves.op at every corner: worst margin first, the region check with its exceptions" {
    var fx: jobs.Fx = undefined;
    try ota(&fx, .{ "", "" }, "");
    defer fx.deinit();
    _ = try simulate(&fx, ARGS);
    const all = try done(&fx, "waves.op", AT ++ "\"corners\":[\"all\"]}");
    try want(all, "\"total\":18,");
    // Smallest margin over all corners first: the slow corner's tail device.
    try want(all, "\"devices\":[{\"inst\":\"X1/M5\",\"corner\":\"ss\",");
    const spec = try row(all, "op.region");
    try want(spec, "\"verdict\":\"fail\"");
    try want(all, "\"units\":{\"id\":\"A\",\"gm\":\"S\"");
    const tt = try done(&fx, "waves.op", AT ++ "\"corners\":[\"tt\"]}");
    try want(tt, "\"total\":6,");
    try want(try row(tt, "op.region"), "\"verdict\":\"pass\"");
    const none = try refused(&fx, "waves.op", AT ++ "\"corners\":[\"fast\"]}");
    try want(none, "no corner `fast`");
    try want(none, "ff ss tt");
    // Declared in the bench, the tail may be in triode; a name that is no device is said.
    const a = fx.arena.allocator();
    const code = "  | *@ triode X1/M5 X1/M77\n";
    try put(&fx, "ota_tb.shbench", try std.fmt.allocPrint(a, BENCH, .{code}));
    _ = try simulate(&fx, ARGS);
    const ok = try done(&fx, "waves.op", AT ++ "\"corners\":[\"all\"]}");
    try want(try row(ok, "op.region"), "\"verdict\":\"pass\"");
    try want(ok, "\"exceptions\":[\"X1/M5\"]");
    try want(ok, "\"no_device\":[\"X1/M77\"]");
}

/// `gmid.w(...)` is 1 um whatever it is asked.
const Fixed = struct {
    fn call(_: ?*anyopaque, name: []const u8, _: []const expr.Value) ?elab.values.FuncResult {
        if (!std.mem.eql(u8, name, "gmid.w")) return null;
        return .{ .value = .{ .num = 1e-6 } };
    }
};

test "waves.op gives the declared intent beside the value" {
    var fx: jobs.Fx = undefined;
    const call = "gmid.w(\\\"nmos\\\", 12, 1u, 5u)";
    const swap = [2][]const u8{ "name M1\n  w 1u", "name M1\n  w \"" ++ call ++ "\"" };
    try ota(&fx, swap, "");
    defer fx.deinit();
    fx.h.ports.funcs = .{ .ctx = null, .callFn = Fixed.call };
    _ = try simulate(&fx, ARGS);
    const op = try done(&fx, "waves.op", AT ++ "\"devices\":[\"M1\"],\"corners\":[\"tt\"]}");
    try want(op, "\"intent\":{\"w\":\"" ++ call ++ "\",\"gm_id\":12,\"id\":5e-6}");
    const m2 = try done(&fx, "waves.op", AT ++ "\"devices\":[\"M2\"],\"corners\":[\"tt\"]}");
    try t.expect(!has(m2, "\"intent\""));
}

test "waves.measure: many expressions in one call, each a value with its unit or a typed error" {
    var fx: jobs.Fx = undefined;
    try ota(&fx, .{ "", "" }, TRAN);
    defer fx.deinit();
    _ = try simulate(&fx, ARGS);
    const many = try done(&fx, "waves.measure", AT ++ "\"plot\":\"ac\"," ++
        "\"exprs\":[\"ugf(v(out))\",\"bw3db(v(out))\",\"phase_margin(v(out))\"," ++
        "\"op(X1/M5, gm)\",\"op(\\\"X1/M5\\\", \\\"gm\\\")\",\"ugf(v(nope))\",\"rise(v(out))\"," ++
        "\"cross(db(v(out)), 500)\"]}");
    try want(many, "\"plot\":\"AC Analysis\"");
    try want(many, "{\"expr\":\"ugf(v(out))\",\"value\":");
    try want(many, "\"unit\":\"Hz\"}");
    try want(many, "\"unit\":\"deg\"}");
    try want(many, "\"unit\":\"S\"}");
    try want(many, "{\"expr\":\"ugf(v(nope))\",\"error\":{\"kind\":\"not_found\"");
    try want(many, "{\"expr\":\"rise(v(out))\",\"error\":{\"kind\":\"bad_args\"");
    try want(many, "{\"expr\":\"cross(db(v(out)), 500)\",\"error\":{\"kind\":\"no_value\"");
    // An ambiguous name without a plot is an error that names the plots, for one or for many.
    const one = try refused(&fx, "waves.measure", AT ++ "\"expr\":\"ymax(v(out))\"}");
    try want(one, "v(out)");
    try want(one, "AC Analysis");
    try want(one, "Transient Analysis");
    const tran = try done(&fx, "waves.measure", AT ++ "\"plot\":\"tran\"," ++
        "\"exprs\":[\"slew(v(inp))\",\"settle(v(inp), 1m)\"]}");
    try want(tran, "\"unit\":\"V/s\"}");
    try want(tran, "\"unit\":\"s\"}");
    // The old form, and what only one plot has, need none.
    const old = try done(&fx, "waves.measure", AT ++ "" ++
        "\"expr\":\"op(\\\"X1/M5\\\", \\\"id\\\")\"}");
    try want(old, "\"job\":0,\"value\":");
    try want(old, "\"unit\":\"A\"}");
    const nope = try refused(&fx, "waves.measure", AT ++ "" ++
        "\"plot\":\"noise\",\"expr\":\"ymax(v(out))\"}");
    try want(nope, "no plot `noise`");
    try want(nope, "Transient Analysis");
    const both = try refused(&fx, "waves.measure", ARGS);
    try want(both, "expr");
}

test "a run is named by its id, and results.read compares two" {
    var fx: jobs.Fx = undefined;
    try ota(&fx, .{ "", "" }, "");
    defer fx.deinit();
    _ = try simulate(&fx, ARGS);
    const a = fx.arena.allocator();
    const first = try done(&fx, "results.read", ARGS);
    const at = std.mem.indexOf(u8, first, "\"run\":\"").? + 7;
    const id = first[at .. at + std.mem.indexOfScalar(u8, first[at..], '"').?];
    // The second run: a slower amplifier, so another design and another directory.
    const tb = try fx.tmp.dir.readFileAlloc(t.io, "ota_tb.shbench", a, .limited(1 << 16));
    try put(&fx, "ota_tb.shbench", try std.mem.replaceOwned(u8, a, tb, "CL 1p", "CL 2p"));
    _ = try simulate(&fx, ARGS);
    const args = try std.mem.concat(a, u8, &.{ AT, "\"compare\":\"", id, "\"}" });
    const both = try done(&fx, "results.read", args);
    const ugb = both[std.mem.indexOf(u8, both, "\"compared\":").?..];
    const head = try std.fmt.allocPrint(a, "\"compared\":{{\"run\":\"{s}\"", .{id});
    try want(ugb, head);
    try want(try row(ugb, "ugb"), "\"delta\":-");
    try want(try row(ugb, "never"), "\"delta\":null");
    // Every read takes the id, or enough of it; `latest` is the default.
    const old = try std.mem.concat(a, u8, &.{ AT, "\"run\":\"", try dirOf(&fx, id), "\"}" });
    const again = try done(&fx, "results.read", old);
    try want(again, try std.fmt.allocPrint(a, "\"run\":\"{s}\"", .{id}));
    const list = try done(&fx, "waves.list", old);
    try want(list, "\"plot\":\"AC Analysis\"");
    _ = try done(&fx, "sim.log", old);
    _ = try done(&fx, "waves.op", old);
    const latest = try done(&fx, "results.read", AT ++ "\"run\":\"latest\"}");
    try want(latest, "\"run\":\"r2\"");
    const bad = try refused(&fx, "results.read", AT ++ "\"run\":\"r99\"}");
    try want(bad, "no run `r99`");
    // `sim.run` names them; results.list says so.
    try t.expectEqualStrings("r1", id);
    try want(try done(&fx, "results.read", AT ++ "\"run\":\"r1\"}"), "\"run\":\"r1\"");
    try want(try done(&fx, "results.list", ARGS), "\"run\":\"r1\"");
}

/// The first letters of the directory of run `id`.
fn dirOf(fx: *jobs.Fx, id: []const u8) ![]const u8 {
    const a = fx.arena.allocator();
    var runs = try fx.tmp.dir.openDir(t.io, ".schemify/runs", .{ .iterate = true });
    defer runs.close(t.io);
    var it = runs.iterate();
    while (try it.next(t.io)) |d| {
        const file = try std.fmt.allocPrint(a, "{s}/id", .{d.name});
        const word = runs.readFileAlloc(t.io, file, a, .limited(64)) catch continue;
        if (std.mem.eql(u8, std.mem.trim(u8, word, "\n"), id)) return a.dupe(u8, d.name[0..6]);
    }
    return error.NoRun;
}

test "waves.read takes SPICE numbers and says what it read them as" {
    var fx: jobs.Fx = undefined;
    try ota(&fx, .{ "", "" }, TRAN);
    defer fx.deinit();
    _ = try simulate(&fx, ARGS);
    const r = try done(&fx, "waves.read", AT ++ "\"vectors\":[\"v(out)\"]," ++
        "\"plot\":\"tran\",\"from\":\"0.1u\",\"to\":5e-7,\"points\":4}");
    try want(r, "\"from\":1e-7");
    try want(r, "\"to\":5e-7");
    try want(r, "\"scale_unit\":\"s\"");
    try want(r, "\"unit\":\"V\"");
    const m = try done(&fx, "waves.read", AT ++ "\"vectors\":[\"v(out)\"]," ++
        "\"plot\":\"ac\",\"from\":10,\"to\":\"1M\",\"points\":4}");
    // Capital M is milli, as in SPICE: the echo and a note say so.
    try want(m, "\"to\":0.001");
    try want(m, "M is milli");
    const bad = try refused(&fx, "waves.read", AT ++ "\"vectors\":[\"v(out)\"]," ++
        "\"plot\":\"ac\",\"from\":\"1 kHz\"}");
    try want(bad, "`from`");
}
