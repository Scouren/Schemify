//! What an agent asks a circuit beyond one run, through the tool door and real ngspice: the
//! optimizer's constraint and answer (T8), loop gain (T6), sensitivity (T7), noise (T6), and the
//! best candidate kept (T12). They need `ngspice` and SPRack (`SCHEMIFY_SPRACK`) and skip without.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const jobs = @import("test_jobs.zig");
const staged = @import("test_staged.zig");
const has = jobs.has;

const NMOS = "schemify 1 shprim\n\npin d inout 0 0\npin g in 0 20\npin s inout 0 40\n" ++
    "pin b inout 0 60\n\nparam W 1\n\nimpl spice spice\n" ++
    "  format spice \"M{name} {d} {g} {s} {b} nch w={W}u l=1u\"\n";

/// A common-source stage: 4 uA a micron into 20 k, so `out` is 1.8 - 0.08 W and the device goes
/// into triode past W = 20.
const CS = "schemify 1 shbench\n\ninst 000001 ./nmos\n  at 0 0 R0\n  name M1\n  W W\n\n" ++
    "label 100001 0 0 R0 out\nlabel 100002 0 20 R0 in\nlabel 100003 0 40 R0 0\n" ++
    "label 100004 0 60 R0 0\n\nvar W 2\n  min 1\n  max 100\n\n" ++
    "optimize low\n  goal vout min\n  vary W\n  budget 40\n\noutput vout \"v(out)\"\n\n";
const CS_CODE = "code op spice\n  | VDD vdd 0 1.8\n  | VIN in 0 0.6\n  | RD vdd out 20k\n" ++
    "  | .model nch nmos level=1 vto=0.4 kp=200u\n  | .op\n";
const CS_ARGS = "{\"bench\":\"cs_tb.shbench\"}";

fn open(fx: *jobs.Fx) !void {
    try jobs.sprackOrSkip();
    try staged.ngspiceOrSkip();
    try fx.init("1.0", jobs.GAIN_SIM);
    fx.h.ports.sim.?.command = .{};
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "nmos.shprim", .data = NMOS });
}

fn write(fx: *jobs.Fx, name: []const u8, parts: []const []const u8) !void {
    const text = try std.mem.concat(fx.arena.allocator(), u8, parts);
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = text });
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

/// The number after `"key":` in `text`.
fn number(text: []const u8, key: []const u8) !f64 {
    const found = std.mem.indexOf(u8, text, key);
    if (found == null) std.debug.print("no {s} in {s}\n", .{ key, text });
    const at = found orelse return error.TestUnexpectedResult;
    const from = text[at + key.len ..];
    const end = std.mem.indexOfAny(u8, from, ",}]\"") orelse from.len;
    return std.fmt.parseFloat(f64, from[0..end]) catch |e| {
        const odd = "{s} is no number in {s}\n";
        if (e == error.InvalidCharacter) std.debug.print(odd, .{ key, text });
        return e;
    };
}

test "sim.optimize on ngspice: triode stops the search, an exception lifts it, infeasible is said" {
    var fx: jobs.Fx = undefined;
    try open(&fx);
    defer fx.deinit();
    try write(&fx, "cs_tb.shbench", &.{ CS, CS_CODE });
    const best = try run(&fx, "sim.optimize", CS_ARGS);
    try want(best, "\"feasible\":true");
    const w = try number(best, "\"vars\":{\"W\":\"");
    try t.expect(w > 18 and w <= 20.001);
    try want(best, "\"bound_hits\":{}");
    try want(best, "\"binding\":null");
    try want(best, "\"impact\":[{\"var\":\"W\",\"score_rank_corr\":-");
    try t.expect(try number(best, "\"region\":{\"triode\":") > 0);
    // The bench says M1 is meant to be in triode: the search goes to the bound.
    try write(&fx, "cs_tb.shbench", &.{ CS, CS_CODE, "  | *@ triode M1\n" });
    const free = try run(&fx, "sim.optimize", CS_ARGS);
    try t.expectEqual(@as(f64, 100), try number(free, "\"vars\":{\"W\":\""));
    try want(free, "\"bound_hits\":{\"W\":\"max\"}");
    // A spec no size outside triode meets.
    try write(&fx, "cs_tb.shbench", &.{ CS, "spec vout\n  max 0.15\n\n", CS_CODE });
    const none = try run(&fx, "sim.optimize", CS_ARGS);
    try want(none, "\"feasible\":false");
    try want(none, "\"binding\":{\"spec\":\"vout\",\"slack\":-");
    try want(none, "infeasible: none of 40 candidates met every constraint");
    try want(none, "\"staged\":false");
}

/// A loop of three stages a bench can check by hand: T = 1000 / ((1 + jf/1k) (1 + jf/1meg)) closed
/// through a wire, and a common-mode loop of one pole, T = 100 / (1 + jf/10k), through a divider
/// that loads its driver (1 k into 1 k halves 200).
const LOOPS = "schemify 1 shbench\n\nvar K 1000\nvar LGI_cm 0\nvar LGI_fb 0\n" ++
    "var LGV_cm 0\nvar LGV_fb 0\n\noutput top \"ymax(mag(v(a)))\"\n\ncode ana spice\n" ++
    "  | G1 0 a 0 fb {K*1u}\n  | RA a 0 1meg\n  | CA a 0 159.155p\n" ++
    "  | E2 b 0 a 0 1\n  | RB b out 1k\n  | CB out 0 159.155p\n  | E3 d 0 out 0 1\n" ++
    "  | VLG_fb d fb dc 0 ac {LGV_fb}\n  | ILG_fb 0 d dc 0 ac {LGI_fb}\n" ++
    "  | GC 0 c 0 cf 200u\n  | RC c 0 1meg\n  | CC c 0 15.9155p\n" ++
    "  | EC e 0 c 0 1\n  | RE e f 1k\n  | VLG_cm f cf dc 0 ac {LGV_cm}\n" ++
    "  | ILG_cm 0 f dc 0 ac {LGI_cm}\n  | RL cf 0 1k\n  | .ac dec 50 10 100meg\n";

test "sim.stability on ngspice: two loops of known margin, the run stays out of the bench's" {
    var fx: jobs.Fx = undefined;
    try open(&fx);
    defer fx.deinit();
    try write(&fx, "loop_tb.shbench", &.{LOOPS});
    const r = try fx.go("sim.stability", "{\"bench\":\"loop_tb.shbench\"}");
    if (r != .done) std.debug.print("{s}\n", .{r.err});
    try want(r.done, "\"runs\":4");
    const got = try fx.wait(jobs.taskOf(r));
    try want(got, "\"loops\":[{\"loop\":\"fb\",\"corner\":null,");
    try t.expectApproxEqAbs(@as(f64, 51.8), try number(got, "\"pm_deg\":"), 0.3);
    try t.expectApproxEqRel(@as(f64, 786e3), try number(got, "\"ugf_hz\":"), 0.01);
    try t.expectApproxEqAbs(@as(f64, 60), try number(got, "\"dc_db\":"), 0.05);
    // A two-pole loop never reaches -180 degrees: no gain margin, never a made-up one.
    try want(got, "\"gm_db\":null");
    const cm = got[std.mem.indexOf(u8, got, "\"loop\":\"cm\"").?..];
    try t.expectApproxEqAbs(@as(f64, 90.6), try number(cm, "\"pm_deg\":"), 0.3);
    try t.expectApproxEqAbs(@as(f64, 40), try number(cm, "\"dc_db\":"), 0.05);
    try t.expectApproxEqRel(@as(f64, 1e6), try number(cm, "\"ugf_hz\":"), 0.01);
    // No run of the bench: nothing for a read or a gate to take.
    const list = (try fx.go("results.list", "{\"bench\":\"loop_tb.shbench\"}")).done;
    try want(list, "\"runs\":[]");
    const none = try fx.go("sim.stability", "{\"bench\":\"loop_tb.shbench\",\"loops\":[\"x\"]}");
    try want(none.err, "declares fb, cm");
}

test "sim.sensitivity on ngspice: ranked, a matched group moves together, too many is refused" {
    var fx: jobs.Fx = undefined;
    try open(&fx);
    defer fx.deinit();
    // v(out) = 1.8 R2 / (R1 + R2) * K: each of R1 and R2 moves it by half as much, together not.
    try write(&fx, "div_tb.shbench", &.{"schemify 1 shbench\n\nvar K 1\nvar R1 1k\nvar R2 1k\n" ++
        "var TWICE 2*R1\n\noutput vout \"v(out)\"\n\ncode op spice\n  | V1 a 0 {1.8*K}\n" ++
        "  | RA a out {R1}\n  | RB out 0 {R2}\n  | .op\n"});
    const args = "{\"bench\":\"div_tb.shbench\",\"spec\":\"vout\",\"params\":" ++
        "[\"R1\",\"R1+R2\",\"K\",\"R2\"]}";
    const r = try fx.go("sim.sensitivity", args);
    if (r != .done) std.debug.print("{s}\n", .{r.err});
    try want(r.done, "\"runs\":9");
    const got = try fx.wait(jobs.taskOf(r));
    try want(got, "\"nominal\":0.9");
    const Want = struct { []const u8, f64, f64 };
    for ([_]Want{
        .{ "\"ranked\":[{\"params\":\"K\",", 1, 1e-4 },
        .{ "\"params\":\"R1\",", -0.5, 1e-3 },
        .{ "\"params\":\"R2\",", 0.5, 1e-3 },
    }) |x| {
        const key = try std.mem.concat(fx.arena.allocator(), u8, &.{ x[0], "\"sensitivity\":" });
        try t.expectApproxEqRel(x[1], try number(got, key), x[2]);
    }
    const both = try number(got, "\"params\":\"R1+R2\",\"sensitivity\":");
    try t.expect(@abs(both) < 1e-6);
    try want((try fx.go("sim.sensitivity", "{\"bench\":\"div_tb.shbench\",\"spec\":\"vout\"," ++
        "\"params\":[\"TWICE\"]}")).err, "is an expression");
    var many: std.ArrayList(u8) = .empty;
    const a = fx.arena.allocator();
    try many.appendSlice(a, "{\"bench\":\"div_tb.shbench\",\"spec\":\"vout\",\"params\":[\"K\"");
    for (0..40) |_| try many.appendSlice(a, ",\"K\"");
    try many.appendSlice(a, "]}");
    try want((try fx.go("sim.sensitivity", many.items)).err, "83 simulations, at most 64");
}

test "waves.noise on ngspice: ranked by share, flicker against thermal, schematic names" {
    var fx: jobs.Fx = undefined;
    try open(&fx);
    defer fx.deinit();
    const code = "code op spice\n  | VDD vdd 0 1.8\n  | VIN in 0 dc 0.6 ac 1\n" ++
        "  | RD vdd out 20k\n" ++
        "  | .model nch nmos level=1 vto=0.4 kp=200u kf=1e-25 af=1 tox=10n\n  | .op\n" ++
        "  | .noise out VIN dec 10 10 10meg";
    try write(&fx, "cs_tb.shbench", &.{ CS, code, " interval=1\n" });
    try want(try run(&fx, "sim.run", CS_ARGS), "\"done\":1");
    const r = try fx.go("waves.noise", CS_ARGS);
    if (r != .done) std.debug.print("{s}\n", .{r.err});
    if (t.environ.getPosix("SCHEMIFY_SHOW_OP") != null) std.debug.print("{s}\n", .{r.done});
    try want(r.done, "\"rows\":[{\"inst\":");
    try want(r.done, "\"inst\":\"M1\"");
    const share = try number(r.done, "\"share_pct\":");
    try t.expect(share > 0 and share <= 100);
    try t.expectApproxEqAbs(@as(f64, 100), try number(r.done, "\"thermal_pct\":") +
        try number(r.done, "\"flicker_pct\":"), 2.5);
    // At 10 Hz the flicker part is larger than over the band.
    const low = (try fx.go("waves.noise", "{\"bench\":\"cs_tb.shbench\",\"at\":\"10\"}")).done;
    try t.expect(try number(low, "\"flicker_pct\":") > try number(r.done, "\"flicker_pct\":"));
    // Without a point count the run has no contributors: a probe of its own simulates them, the
    // bench stays as it is and the probe is no run of it.
    const plain = [_][]const u8{ CS, code, "\n" };
    try write(&fx, "cs_tb.shbench", &plain);
    _ = try run(&fx, "sim.run", CS_ARGS);
    const probe = try run(&fx, "waves.noise", CS_ARGS);
    try want(probe, "\"state\":\"done\"");
    try want(probe, "\"inst\":\"M1\"");
    try want(probe, "no gate evidence");
    try t.expectApproxEqRel(share, try number(probe, "\"share_pct\":"), 1e-3);
    const a = fx.arena.allocator();
    const now = try fx.tmp.dir.readFileAlloc(t.io, "cs_tb.shbench", a, .limited(1 << 16));
    try t.expectEqualStrings(try std.mem.concat(a, u8, &plain), now);
    const list = (try fx.go("results.list", CS_ARGS)).done;
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, list, "\"run\":"));
    // Ask mode starts no simulation, whichever tool asks for it.
    fx.h.ports.ask_mode = true;
    try want((try fx.go("waves.noise", CS_ARGS)).err, "sim.run");
}

test "waves.op of a run without an operating point simulates one, and edits nothing" {
    var fx: jobs.Fx = undefined;
    try open(&fx);
    defer fx.deinit();
    const text = [_][]const u8{ CS, "code dc spice\n  | VDD vdd 0 1.8\n  | VIN in 0 0.6\n" ++
        "  | RD vdd out 20k\n  | .model nch nmos level=1 vto=0.4 kp=200u\n" ++
        "  | .dc VDD 1.7 1.9 0.1\n" };
    try write(&fx, "cs_tb.shbench", &text);
    _ = try run(&fx, "sim.run", CS_ARGS);
    const op = try run(&fx, "waves.op", CS_ARGS);
    try want(op, "\"inst\":\"M1\",");
    try want(op, "\"id\":8e-6,");
    try want(op, "\"region\":\"sat\"");
    try want(op, "no gate evidence");
    try t.expect(!has(op, "op.region"));
    const a = fx.arena.allocator();
    const now = try fx.tmp.dir.readFileAlloc(t.io, "cs_tb.shbench", a, .limited(1 << 16));
    try t.expectEqualStrings(try std.mem.concat(a, u8, &text), now);
    const list = (try fx.go("results.list", CS_ARGS)).done;
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, list, "\"run\":"));
    // A saved run older than its design is not answered with another design's point.
    try write(&fx, "nmos.shprim", &.{NMOS ++ "\n"});
    try want((try fx.go("waves.op", CS_ARGS)).err, "run it again");
}

test "SPICE's own .noise and .tf cards run: v(), a pair, the point count, a source's current" {
    var fx: jobs.Fx = undefined;
    try open(&fx);
    defer fx.deinit();
    const head = "code op spice\n  | VDD vdd 0 1.8\n  | VIN in 0 dc 0.6 ac 1\n" ++
        "  | RD vdd out 20k\n  | .model nch nmos level=1 vto=0.4 kp=200u\n  | .op\n";
    for ([_][]const u8{
        "  | .noise v(out) VIN dec 10 1 1g 1\n",     "  | .noise V(out, 0) VIN dec 10 1 1g 1\n",
        "  | .noise v(vdd,out) VIN dec 10 1 1g 1\n", "  | .noise out VIN dec 10 1 1g interval=1\n",
    }) |card| {
        try write(&fx, "cs_tb.shbench", &.{ CS, head, card });
        try want(try run(&fx, "sim.run", CS_ARGS), "\"done\":1");
        const r = try fx.go("waves.noise", CS_ARGS);
        if (r != .done) std.debug.print("{s}: {s}\n", .{ card, r.err });
        try want(r.done, "\"inst\":\"M1\"");
    }
    for ([_][]const u8{ "  | .tf v(out) VIN\n", "  | .tf i(VDD) VIN\n" }) |card| {
        try write(&fx, "cs_tb.shbench", &.{ CS, head, card });
        try want(try run(&fx, "sim.run", CS_ARGS), "\"done\":1");
    }
}

test "waves.op on an AC bench: the run adds an operating point, the bench and its specs do not" {
    var fx: jobs.Fx = undefined;
    try open(&fx);
    defer fx.deinit();
    const text = [_][]const u8{ CS, "code ac spice\n  | VDD vdd 0 1.8\n" ++
        "  | VIN in 0 dc 0.6 ac 1\n  | RD vdd out 20k\n" ++
        "  | .model nch nmos level=1 vto=0.4 kp=200u\n  | .ac dec 5 1 1k\n" };
    try write(&fx, "cs_tb.shbench", &text);
    const s = try run(&fx, "sim.run", CS_ARGS);
    try want(s, "\"done\":1");
    const op = (try fx.go("waves.op", CS_ARGS)).done;
    // W 2: vov 0.2, 8 uA, 1.64 V; vdsat 0.2.
    try want(op, "\"inst\":\"M1\",\"id\":8e-6,");
    try want(op, "\"region\":\"sat\"");
    // It asked for no operating point: no region spec judges it.
    try t.expect(!has(op, "op.region"));
    try t.expect(!has(s, "op.region"));
    const a = fx.arena.allocator();
    const now = try fx.tmp.dir.readFileAlloc(t.io, "cs_tb.shbench", a, .limited(1 << 16));
    try t.expectEqualStrings(try std.mem.concat(a, u8, &text), now);
    // The same request is the same run: what the run adds is in no hash.
    try want((try fx.go("sim.run", CS_ARGS)).done, "already run as r1");
    // Where the bench asks, nothing is added twice.
    try write(&fx, "cs_tb.shbench", &.{ text[0], text[1], "  | .op\n" });
    try want(try run(&fx, "sim.run", CS_ARGS), "\"spec\":\"op.region\"");
}

const NMOS2 = "schemify 1 shprim\n\npin d inout 0 0\npin g in 0 20\npin s inout 0 40\n" ++
    "pin b inout 0 60\n\nparam L 1\nparam W 1\n\nimpl spice spice\n" ++
    "  format spice \"M{name} {d} {g} {s} {b} nch w={W}u l={L}u\"\n";

/// The stage with two sizes, `out` = 1.8 - 0.08 W / L in saturation, and one spec on it.
fn sized(fx: *jobs.Fx, w: []const u8, l: []const u8, max: []const u8, rd: []const u8) !void {
    const a = fx.arena.allocator();
    try write(fx, "nmos2.shprim", &.{NMOS2});
    try write(fx, "two_tb.shbench", &.{try std.fmt.allocPrint(a, "schemify 1 shbench\n\n" ++
        "inst 000001 ./nmos2\n  at 0 0 R0\n  name M1\n  L L\n  W W\n\n" ++
        "label 100001 0 0 R0 out\nlabel 100002 0 20 R0 in\nlabel 100003 0 40 R0 0\n" ++
        "label 100004 0 60 R0 0\n\nvar L {s}\n  min 0.5\n  max 4\nvar W {s}\n  min 1\n" ++
        "  max 100\n\noutput vout \"v(out)\"\n\nspec vout\n  max {s}\n\n" ++
        "code op spice\n  | VDD vdd 0 1.8\n  | VIN in 0 0.6\n  | RD vdd out {s}\n" ++
        "  | .model nch nmos level=1 vto=0.4 kp=200u\n  | .op\n  | *@ triode M1\n", .{
        l, w, max, rd,
    })});
}

const TWO_ARGS = "{\"bench\":\"two_tb.shbench\"}";

/// `gate.infeasible` of `vout` on those runs, with more arguments.
fn unmet(fx: *jobs.Fx, names: []const u8, more: []const u8) ![]const u8 {
    const a = fx.arena.allocator();
    const r = try fx.go("gate.infeasible", try std.fmt.allocPrint(a, "{{\"bench\":" ++
        "\"two_tb.shbench\",\"spec\":\"vout\",\"runs\":[{s}]{s}}}", .{ names, more }));
    return r.content(a);
}

test "waves.op's own run is of the design that was asked for, staged or saved" {
    try jobs.sprackOrSkip();
    try staged.ngspiceOrSkip();
    var f: staged.Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena();
    const at = std.mem.indexOf(u8, staged.TB, "output itail").?;
    const code = std.mem.indexOf(u8, staged.TB, "code op").?;
    const cards = staged.TB[code .. staged.TB.len - "  | .op\n".len];
    const tb = try std.mem.concat(a, u8, &.{
        staged.TB[0..at], "output vo \"v(out)\"\n\n", cards, "  | .dc VDD 1.7 1.9 0.1\n",
    });
    try f.j.tmp.dir.writeFile(t.io, .{ .sub_path = "ota_tb.shbench", .data = tb });
    const BENCH = "{\"bench\":\"ota_tb.shbench\"}";
    const before = try f.run("sim.run", BENCH);
    try t.expect(!has(before, "original_not_run"));
    _ = try f.width("M5", "4");
    try want(try f.run("sim.run", BENCH), "\"view\":\"staged\"");
    for ([_][]const u8{ "r1", "r2" }, [_]f64{ 10e-6, 20e-6 }) |id, amps| {
        const head = "{{\"bench\":\"ota_tb.shbench\",\"run\":\"{s}\"," ++
            "\"devices\":[\"XOTA/M5\"]}}";
        const args = try std.fmt.allocPrint(a, head, .{id});
        const op = try f.run("waves.op", args);
        try t.expectApproxEqRel(amps, try number(op, "\"inst\":\"XOTA/M5\",\"id\":"), 0.05);
        try want(op, try std.fmt.allocPrint(a, "beside {s}", .{id}));
    }
}

test "a staged design that was changed before any run says so" {
    try jobs.sprackOrSkip();
    try staged.ngspiceOrSkip();
    var f: staged.Fx = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.width("M5", "3");
    const got = try f.run("sim.run", "{\"bench\":\"ota_tb.shbench\"}");
    try want(got, "\"original_not_run\":\"before this change: any run\"");
}

test "gate.infeasible: three designs and two knobs that were really tried, or it is refused" {
    var fx: jobs.Fx = undefined;
    try open(&fx);
    defer fx.deinit();
    const a = fx.arena.allocator();
    try sized(&fx, "2", "1", "1.5", "20k");
    try want(try run(&fx, "sim.run", TWO_ARGS), "\"fail\":1"); // 1.64 V
    // The live run that filed a false verdict had one run behind it.
    const one = try unmet(&fx, "\"r1\"", "");
    try want(one, "1 of 3 designs");
    try want(one, "Never moved: MM1 w, MM1 l");
    try want(try unmet(&fx, "\"r1\",\"r1\",\"latest\"", ""), "1 of 3 designs");
    for ([_][]const u8{ "2.5", "3" }) |w| {
        try sized(&fx, w, "1", "1.5", "20k");
        _ = try run(&fx, "sim.run", TWO_ARGS);
    }
    const line = try unmet(&fx, "\"r1\",\"r2\",\"r3\"", "");
    try want(line, "one knob moved (MM1 w)");
    try want(line, "Never moved: MM1 l");
    try sized(&fx, "3", "2", "1.5", "20k");
    _ = try run(&fx, "sim.run", TWO_ARGS); // r4, 1.68 V
    // The first two are older than the bench: what they simulated is kept, so they count.
    const got = try unmet(&fx, "\"r1\",\"r3\",\"r4\"", "");
    try want(got, "\"verdict\":\"not met by what was tried\"");
    try want(got, "\"side\":\"max\",\"unit\":\"V\",\"bound\":1.5,\"closest\":1.56," ++
        "\"run\":\"r3\",\"smallest_relaxation\":1.56");
    try t.expectApproxEqAbs(@as(f64, 4), try number(got, "\"relax_pct\":"), 0.01);
    try want(got, "\"rows\":[{\"run\":\"r3\",");
    try want(got, "\"sizes\":\"MM1 w=3e-6, MM1 l=1e-6\"");
    for ([_][]const u8{ "impossible", "\"infeasible\"", "cannot" }) |x| {
        try t.expect(!has(got, x));
    }
    const log = ".schemify/tools/flow/events.log";
    const events = try fx.tmp.dir.readFileAlloc(t.io, log, a, .limited(1 << 16));
    try want(events, " unmet two_tb.shbench vout r3");
    // Nothing but that line is written.
    const now = try fx.tmp.dir.readFileAlloc(t.io, "two_tb.shbench", a, .limited(1 << 16));
    try want(now, "max 1.5");
    // A stale run that keeps no record of what it simulated is no evidence.
    try fx.tmp.dir.deleteTree(t.io, ".schemify/tools/tasks");
    const dirs = (try fx.go("results.list", TWO_ARGS)).done;
    const at = std.mem.indexOf(u8, dirs, "\"run\":\"r1\",\"dir\":\"").? + 18;
    const dir = dirs[at..][0..std.mem.indexOfScalar(u8, dirs[at..], '"').?];
    const id = try std.fmt.allocPrint(a, "{s}/request", .{dir});
    try fx.tmp.dir.deleteFile(t.io, id);
    try want(try unmet(&fx, "\"r1\",\"r3\",\"r4\"", ""), "r1 is older than the bench");
}

test "gate.infeasible: a run that meets it, another question, and the relaxation as it is written" {
    var fx: jobs.Fx = undefined;
    try open(&fx);
    defer fx.deinit();
    const a = fx.arena.allocator();
    for ([_][2][]const u8{ .{ "2", "1" }, .{ "3", "1" }, .{ "3", "2" } }) |x| {
        try sized(&fx, x[0], x[1], "1.5", "20k");
        _ = try run(&fx, "sim.run", TWO_ARGS);
    }
    const RUNS = "\"r1\",\"r2\",\"r3\"";
    for ([_]struct { []const u8, []const u8 }{
        .{ "1.6", "\"smallest_relaxation\":1.6," },
        .{ "1.6 V", "\"smallest_relaxation\":1.6," },
        .{ "1600mV", "\"smallest_relaxation\":1.6," },
        .{ "vout max 1.6 V (at 20k)", "\"smallest_relaxation\":1.6," },
        .{ "<= 1.6", "\"smallest_relaxation\":1.6," },
        .{ "1.52 V", "no run named meets 1.52 either" },
        // Words, or a number of something else: the closest run's value, and it says so.
        .{ "allow about 60 uA of supply", "\"smallest_relaxation\":1.56," },
        .{ "60 uA", "\"smallest_relaxation\":1.56," },
        .{ "1.6M", "\"smallest_relaxation\":1.56," },
        .{ "60 uA", "is no number in V" },
    }) |x| {
        const more = try std.fmt.allocPrint(a, ",\"smallest_relaxation\":\"{s}\"", .{x[0]});
        try want(try unmet(&fx, RUNS, more), x[1]);
    }
    // Every field is in the error of a wrong one, and in its example.
    const wrong = (try fx.go("gate.infeasible", "{\"block\":\"ota\",\"reason\":\"x\"}")).err;
    for ([_][]const u8{ "bench", "spec", "runs", "smallest_relaxation", "why" }) |f| {
        try t.expect(std.mem.count(u8, wrong, f) >= 2);
    }
    // Another load: what the older runs were asked is not what the bench asks now.
    try sized(&fx, "2", "1", "1.5", "10k");
    _ = try run(&fx, "sim.run", TWO_ARGS);
    const other = try unmet(&fx, RUNS ++ ",\"r4\"", "");
    try want(other, "asked something else");
    try want(other, "RD vdd out 20k");
    try want(try unmet(&fx, RUNS, ""), "as the bench is now");
    try sized(&fx, "3", "1", "1.7", "20k");
    _ = try run(&fx, "sim.run", TWO_ARGS);
    try want(try unmet(&fx, "\"latest\"", ""), "it is feasible");
}

test "gate.infeasible: a slope that was not followed to its bound is named" {
    var fx: jobs.Fx = undefined;
    try open(&fx);
    defer fx.deinit();
    for ([_][2][]const u8{ .{ "2", "1" }, .{ "3", "1" }, .{ "3", "2" } }) |x| {
        try sized(&fx, x[0], x[1], "1m", "20k");
        _ = try run(&fx, "sim.run", TWO_ARGS);
    }
    const RUNS = "\"r1\",\"r2\",\"r3\"";
    try want(try unmet(&fx, RUNS, ""), "not met by what was tried");
    const slope = "{\"bench\":\"two_tb.shbench\",\"spec\":\"vout\",\"corner\":null}";
    _ = try run(&fx, "sim.sensitivity", slope);
    // Both sizes move it as much: each is named until a run is at its bound.
    const l = try unmet(&fx, RUNS, "");
    try want(l, "sim.sensitivity says `L` still moves `vout`");
    try want(l, "its min 0.5");
    try sized(&fx, "3", "0.5", "1m", "20k");
    _ = try run(&fx, "sim.run", TWO_ARGS);
    const w = try unmet(&fx, RUNS ++ ",\"r4\"", "");
    try want(w, "sim.sensitivity says `W` still moves `vout`");
    try want(w, "its max 100");
    try sized(&fx, "100", "0.5", "1m", "20k");
    _ = try run(&fx, "sim.run", TWO_ARGS);
    try want(try unmet(&fx, RUNS ++ ",\"r4\",\"r5\"", ""), "not met by what was tried");
    // A search that was still getting better when its budget ended, with a var at no bound.
    const id = (try fx.h.tasks.start(t.allocator, "sim.optimize")).?;
    try fx.h.tasks.finish(t.allocator, id, .done, "{\"run\":\"r5\",\"record\":\"low\"," ++
        "\"evaluations\":40,\"best\":{\"score\":1,\"vars\":{\"W\":\"70\"}},\"feasible\":" ++
        "false,\"bound_hits\":{},\"binding\":{\"spec\":\"vout\",\"slack\":-1}," ++
        "\"improved_at\":40,\"impact\":[{\"var\":\"W\",\"score_rank_corr\":-0.9}]}");
    const search = try unmet(&fx, RUNS ++ ",\"r4\",\"r5\"", "");
    try want(search, "sim.optimize `low`");
    try want(search, "`W`");
    try want(search, "40 of 40");
}

test "gate.infeasible: a search that stopped at every bound is the app's own proof" {
    var fx: jobs.Fx = undefined;
    try open(&fx);
    defer fx.deinit();
    const tb = [_][]const u8{ CS, "spec vout\n  max 1m\n\n", CS_CODE, "  | *@ triode M1\n" };
    try write(&fx, "cs_tb.shbench", &tb);
    const none = try run(&fx, "sim.optimize", CS_ARGS);
    try want(none, "\"bound_hits\":{\"W\":\"max\"}");
    const args = "{\"bench\":\"cs_tb.shbench\",\"spec\":\"vout\",\"runs\":[\"r1\"]}";
    const got = try (try fx.go("gate.infeasible", args)).content(fx.arena.allocator());
    try want(got, "\"verdict\":\"not met within the bounds of sim.optimize `low`");
    try t.expect(!has(got, "impossible"));
}

test "gate.infeasible: a bound that only a staged edit of the bench asks for is no evidence" {
    try staged.ngspiceOrSkip();
    var f: staged.Fx = undefined;
    try f.init();
    defer f.deinit();
    try f.record("insert spec itail\\n  min 12u\\n  max 100u");
    _ = try f.run("sim.run", "{\"bench\":\"ota_tb.shbench\"}");
    const args = "{\"bench\":\"ota_tb.shbench\",\"spec\":\"itail\",\"runs\":[\"r1\"]}";
    try want(try f.err("gate.infeasible", args), "as the bench is now and saved");
}

test "sim.sensitivity without a corner is at every corner of the bench, each row with its own" {
    var fx: jobs.Fx = undefined;
    try open(&fx);
    defer fx.deinit();
    try write(&fx, "div_tb.shbench", &.{"schemify 1 shbench\n  corner hi\n\nvar K 1\nvar R1 1k\n" ++
        "\ncorner hi\n  set K 2\ncorner lo\n  set K 1\n\noutput vout \"v(out)\"\n\n" ++
        "code op spice\n  | V1 a 0 {1.8*K}\n  | RA a out {R1}\n  | RB out 0 1k\n  | .op\n"});
    const args = "{\"bench\":\"div_tb.shbench\",\"spec\":\"vout\",\"params\":[\"R1\"]";
    const r = try fx.go("sim.sensitivity", args ++ "}");
    if (r != .done) std.debug.print("{s}\n", .{r.err});
    try want(r.done, "\"runs\":6");
    const got = try fx.wait(jobs.taskOf(r));
    try want(got, "\"nominal\":[{\"corner\":\"hi\",\"value\":1.8}," ++
        "{\"corner\":\"lo\",\"value\":0.9}]");
    for ([_][]const u8{ "hi", "lo" }) |c| {
        const key = try std.fmt.allocPrint(fx.arena.allocator(), "\"params\":\"R1\",\"corner\":" ++
            "\"{s}\",\"sensitivity\":", .{c});
        try t.expectApproxEqRel(@as(f64, -0.5), try number(got, key), 1e-3);
    }
    const one = try fx.go("sim.sensitivity", args ++ ",\"corner\":\"lo\"}");
    try want(one.done, "\"runs\":3");
    try want(try fx.wait(jobs.taskOf(one)), "\"nominal\":0.9");
}

test "the best run is kept; a worse one names it; best.restore stages its text, writes nothing" {
    try staged.ngspiceOrSkip();
    var f: staged.Fx = undefined;
    try f.init();
    defer f.deinit();
    const best = @import("best.zig");
    const BENCH = "{\"bench\":\"ota_tb.shbench\"}";
    try want(try f.err("best.restore", BENCH), "no best run");
    try f.record("insert spec itail\\n  min 12u\\n  max 100u");
    const r1 = "\"best\":{\"run\":\"r1\",\"all_pass\":false,\"this\":true}";
    try want(try f.run("sim.run", BENCH), r1);
    _ = try f.width("M5", "3"); // 15 uA: inside
    const r2 = "\"best\":{\"run\":\"r2\",\"all_pass\":true,\"this\":true}";
    try want(try f.run("sim.run", BENCH), r2);
    try t.expect(best.note(&f.j.h) == null);
    const text = try f.ok("netlist.read", staged.READ);
    try want(text, "W=3");
    _ = try f.width("M5", "1");
    const worse = try f.run("sim.run", BENCH);
    try want(worse, "\"best\":{\"run\":\"r2\",\"all_pass\":true,");
    try want(worse, "\"restore\":\"best.restore\"}");
    const said = best.note(&f.j.h).?;
    defer t.allocator.free(said);
    try want(said, "Best so far on ota_tb.shbench: r2 (every spec passes");
    try t.expect(best.note(&f.j.h) == null); // said once
    const disk = try f.file("ota.shcomp");
    const back = "\"run\":\"r2\",\"all_pass\":true,\"staged\":[\"ota.shcomp\"]";
    try want(try f.ok("best.restore", BENCH), back);
    try want(try f.ok("netlist.read", staged.READ), "W=3");
    try t.expectEqualStrings(disk, try f.file("ota.shcomp"));
    try want(try f.ok("best.restore", BENCH), "is that run's already");
}

test "gate.check names the specs with no measurement, the bounds and the specs that are missing" {
    var fx: jobs.Fx = undefined;
    try open(&fx);
    defer fx.deinit();
    const outs = "output top \"ymax(v(out))\"\noutput extra \"v(in)\"\n" ++
        "output lost \"v(nowhere)\"\n\nspec lost\n  min 1\nspec top\nspec vout\n  max 1.7\n\n";
    const tb = [_][]const u8{ CS, outs, CS_CODE };
    try write(&fx, "cs_tb.shbench", &tb);
    try write(&fx, ".schemify/tools/flow/gates.records", &.{"gates 1\nblock cs cs_tb.shbench\n"});
    const G0 = "{\"block\":\"cs\",\"gate\":\"G0\"}";
    const none = (try fx.go("gate.check", G0)).done;
    try want(none, "\"coverage\":[{\"bench\":\"cs_tb.shbench\",\"unmeasured\":[\"lost\",\"top\"," ++
        "\"vout\"],\"no_bound\":[\"top\"],\"no_spec\":[\"extra\"]}]");
    _ = try run(&fx, "sim.run", CS_ARGS);
    try want((try fx.go("gate.check", G0)).done, "\"unmeasured\":[\"lost\",\"top\"]");
}
