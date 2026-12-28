//! Sizes of a cell as knobs (harness plan step 7), through the tool door, a real editor and
//! ngspice, on the circuits of the live evals (`data/evals/analog`): a sensitivity is what two
//! runs by hand give, a search reaches every spec of three benches and stages the cell, and
//! neither touches a bench nor is evidence of a gate. They skip without `ngspice` and SPRack; the
//! refusals need neither.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const staged = @import("test_staged.zig");
const has = @import("test_jobs.zig").has;
const want = staged.want;

const TASKS = "src/interactor/harness/data/evals/analog/";

/// `staged.Fx` with the files of eval task `name` in place of its own.
fn open(f: *staged.Fx, name: []const u8) !void {
    try f.init();
    errdefer f.deinit();
    const a = f.arena();
    for ([_][]const u8{ "ota_tb.shbench", "eq_tb.shbench", "ota.shcomp" }) |x| {
        try f.j.tmp.dir.deleteFile(t.io, x);
    }
    const at = try std.mem.concat(a, u8, &.{ TASKS, name, "/start" });
    var dir = try std.Io.Dir.cwd().openDir(t.io, at, .{ .iterate = true });
    defer dir.close(t.io);
    var it = dir.iterate();
    while (try it.next(t.io)) |e| {
        const bytes = try dir.readFileAlloc(t.io, e.name, a, .limited(1 << 20));
        try f.j.tmp.dir.writeFile(t.io, .{ .sub_path = e.name, .data = bytes });
    }
    const models = TASKS ++ "models.lib";
    const lib = try std.Io.Dir.cwd().readFileAlloc(t.io, models, a, .limited(1 << 20));
    try f.j.tmp.dir.writeFile(t.io, .{ .sub_path = "models.lib", .data = lib });
}

/// The number after `key` in `text`.
fn number(text: []const u8, key: []const u8) !f64 {
    const found = std.mem.indexOf(u8, text, key);
    if (found == null) std.debug.print("no {s} in {s}\n", .{ key, text });
    const at = found orelse return error.TestUnexpectedResult;
    const from = text[at + key.len ..];
    return std.fmt.parseFloat(f64, from[0..std.mem.indexOfAny(u8, from, ",}]\"").?]);
}

const SLOPE = "{\"bench\":\"ota_ac.shbench\",\"spec\":\"ugb\",\"vary\":[\"ota.shcomp M1+M2 w\"]}";

test "(a) the sensitivity to a tied width of a cell is what two runs by hand give" {
    try staged.ngspiceOrSkip();
    var f: staged.Fx = undefined;
    try open(&f, "size_ota");
    defer f.deinit();
    const a = f.arena();
    const cell = try f.file("ota.shcomp");
    const s = try f.run("sim.sensitivity", SLOPE);
    try want(s, "\"runs\":3,");
    try want(s, "\"params\":\"ota.shcomp M1+M2 w\"");
    // The bench's own vars move beside the sizes when both are named.
    const both = "{\"bench\":\"ota_ac.shbench\",\"spec\":\"ugb\",\"params\":[\"CL\"]," ++
        "\"vary\":[\"ota.shcomp M1+M2 w\"]}";
    const more = try f.run("sim.sensitivity", both);
    try want(more, "\"params\":\"CL\"");
    try want(more, "\"runs\":5,");
    for ([_][2][]const u8{
        .{ "0.98u", "\"minus\":" }, .{ "1u", "\"nominal\":" }, .{ "1.02u", "\"plus\":" },
    }) |x| {
        const line = try std.fmt.allocPrint(a, "name M1\n  w {s}\n", .{x[0]});
        const one = try std.mem.replaceOwned(u8, a, cell, "name M1\n  w 1u\n", line);
        const line2 = try std.fmt.allocPrint(a, "name M2\n  w {s}\n", .{x[0]});
        const two = try std.mem.replaceOwned(u8, a, one, "name M2\n  w 1u\n", line2);
        try t.expect(x[0].len == 2 or !std.mem.eql(u8, two, cell));
        try f.j.tmp.dir.writeFile(t.io, .{ .sub_path = "ota.shcomp", .data = two });
        const r = try f.run("sim.run", "{\"bench\":\"ota_ac.shbench\",\"view\":\"saved\"}");
        const row = r[std.mem.indexOf(u8, r, "\"spec\":\"ugb\"").?..];
        try t.expectEqual(try number(row, "\"worst\":"), try number(s, x[1]));
    }
}

const SEARCH = "{\"bench\":\"ota_ac.shbench\",\"benches\":[\"ota_noise.shbench\"," ++
    "\"ota_dc.shbench\"],\"area_max\":45,\"vary\":[\"ota.shcomp M1+M2 w 1u..60u\"," ++
    "\"ota.shcomp M1+M2 l 0.5u..2u\",\"ota.shcomp M3+M4 w 1u..12u\"," ++
    "\"ota.shcomp M3+M4 l 0.5u..2u\",\"ota.shcomp M5 w 2u..16u\"," ++
    "\"ota.shcomp M6 w 1u..8u\",\"ota.shcomp M5+M6 l 0.5u..2u\"]}";
const BENCHES = [_][]const u8{ "ota_ac.shbench", "ota_noise.shbench", "ota_dc.shbench" };

/// The gate area of the OTA's text, in um2, read without the app's own walk.
fn areaOf(cell: []const u8) !f64 {
    var sum: f64 = 0;
    var w: f64 = 0;
    var lines = std.mem.splitScalar(u8, cell, '\n');
    while (lines.next()) |l| {
        if (l.len < 6 or l[0] != ' ' or l[3] != ' ' or (l[2] != 'w' and l[2] != 'l')) continue;
        const scale: f64 = if (l[l.len - 1] == 'n') 1e-3 else 1;
        const x = scale * try std.fmt.parseFloat(f64, l[4 .. l.len - 1]);
        if (l[2] == 'w') w = x;
        if (l[2] == 'l') sum += w * x;
    }
    return sum;
}

test "(b)(c)(d) a search meets every spec of three benches, stages the cell, and is no evidence" {
    try staged.ngspiceOrSkip();
    var f: staged.Fx = undefined;
    try open(&f, "noise_psrr");
    defer f.deinit();
    const a = f.arena();
    const gates = ".schemify/tools/flow/gates.records";
    const G1 = "{\"block\":\"ota\",\"gate\":\"G0\"}";
    try f.j.tmp.dir.writeFile(t.io, .{
        .sub_path = gates,
        .data = "gates 1\nblock ota ota.shcomp\n",
    });
    const cell = try f.file("ota.shcomp");
    var before: [BENCHES.len][]const u8 = undefined;
    for (&before, BENCHES) |*b, name| b.* = try f.file(name);
    const s = try f.run("sim.optimize", SEARCH);
    if (t.environ.getPosix("SCHEMIFY_SHOW_OP") != null) std.debug.print("{s}\n", .{s});
    try want(s, "\"feasible\":true");
    try want(s, "\"staged\":true");
    try t.expect(try number(s, "\"simulations\":") <= 400);
    try t.expect(!has(s, "\"verdict\":\"fail\"") and !has(s, "\"verdict\":\"unmeasured\""));
    // (c) No bench changed, on disk or staged, and neither did the cell's file.
    for (before, BENCHES) |b, name| {
        try t.expectEqualStrings(b, try f.file(name));
        try t.expect(try f.j.h.ports.stage.?.text(&f.stage, a, name) == null); // not even opened
    }
    try t.expectEqualStrings(cell, try f.file("ota.shcomp"));
    // (d) It is in no listing, and a gate has nothing to take.
    for (BENCHES) |name| {
        const list = try std.fmt.allocPrint(a, "{{\"bench\":\"{s}\"}}", .{name});
        try want(try f.ok("results.list", list), "\"runs\":[]");
    }
    try t.expect(!has(try f.ok("recompute.bench", G1), "\"pass\""));
    // One change of the cell, its sizes only, for the person to accept.
    const waits = doc.requests.stages(&f.e.project, try f.handle("ota.shcomp"));
    try t.expectEqual(@as(usize, 1), waits.len);
    try want(waits[0].label, "optimize sizes: best of ");
    _ = try f.decide("ota.shcomp", 0, true);
    const new = try f.e.project.doc(try f.handle("ota.shcomp")).?.canonical(a);
    try t.expectEqual(std.mem.count(u8, cell, "\n"), std.mem.count(u8, new, "\n"));
    var old_lines = std.mem.splitScalar(u8, cell, '\n');
    var new_lines = std.mem.splitScalar(u8, new, '\n');
    while (old_lines.next()) |l| {
        const n = new_lines.next().?;
        if (std.mem.eql(u8, l, n)) continue;
        try t.expect(std.mem.startsWith(u8, n, "  w ") or std.mem.startsWith(u8, n, "  l "));
    }
    // Again from there: there is nothing to do, and nothing is staged.
    const again = try f.run("sim.optimize", SEARCH);
    try want(again, "\"evaluations\":1,");
    try want(again, "the sizes as they are meet every limit");
    try want(again, "\"staged\":false");
    // What it says is what the accepted cell measures, run by run.
    try f.j.tmp.dir.writeFile(t.io, .{ .sub_path = "ota.shcomp", .data = new });
    try t.expect(try areaOf(new) <= 45);
    try t.expectApproxEqRel(try areaOf(new), try number(s, "\"area_um2\":"), 1e-5);
    for (BENCHES) |name| {
        const args = try std.fmt.allocPrint(a, "{{\"bench\":\"{s}\",\"view\":\"saved\"}}", .{name});
        const r = try f.run("sim.run", args);
        try want(r, "\"fail\":0,\"unmeasured\":0");
        var rest = r;
        while (std.mem.indexOf(u8, rest, "{\"spec\":")) |i| {
            rest = rest[i..];
            const end = std.mem.indexOf(u8, rest, ",\"corner\":").?;
            try want(s, rest[0..end]); // the spec, its bounds and the value, to six digits
            rest = rest[end..];
        }
    }
    try want(try f.ok("recompute.bench", G1), "\"verdict\":\"pass\""); // of the saved runs
}

test "a run that misses a spec names the size search, one that meets them all does not" {
    try staged.ngspiceOrSkip();
    var f: staged.Fx = undefined;
    try open(&f, "noise_psrr");
    defer f.deinit();
    const miss = try f.run("sim.run", "{\"bench\":\"ota_noise.shbench\"}");
    try want(miss, "\"verdict\":\"fail\"");
    try want(miss, "sim.optimize with `vary`");
    try t.expect(!has(try f.run("sim.run", "{\"bench\":\"ota_dc.shbench\"}"), "sim.optimize"));
}

test "a sweep over a size is a staged run: read point by point, no evidence, nothing edited" {
    try staged.ngspiceOrSkip();
    var f: staged.Fx = undefined;
    try open(&f, "size_ota");
    defer f.deinit();
    const cell = try f.file("ota.shcomp");
    try f.j.tmp.dir.writeFile(t.io, .{
        .sub_path = ".schemify/tools/flow/gates.records",
        .data = "gates 1\nblock ota ota.shcomp\n",
    });
    const s = try f.run("sim.sweep", "{\"bench\":\"ota_dc.shbench\",\"vary\":" ++
        "[\"ota.shcomp M5 w 2u..8u 3\"]}");
    try want(s, "\"view\":\"staged\"");
    try want(s, "\"jobs\":3,\"done\":3");
    try t.expect(!has(s, "original_not_run"));
    // The tail takes 10 uA for each 2 um of it, the reference 10 uA more.
    try want(s, "\"sizes\":[\"ota.shcomp M5 w\"]");
    const key = "{{\"job\":{d},\"corner\":\"tt\",\"at\":[\"{s}\"],\"outputs\":{{\"idd\":";
    const a = f.arena();
    for ([_][]const u8{ "2u", "4u", "8u" }, [_]f64{ 2e-5, 3e-5, 5e-5 }, 0..) |w, idd, j| {
        const head = try std.fmt.allocPrint(a, key, .{ j, w });
        try t.expectApproxEqRel(idd, try number(s, head), 0.2);
    }
    const r = try f.ok("results.read", "{\"bench\":\"ota_dc.shbench\"}");
    try want(r, "\"jobs\":3,");
    try want(try f.ok("recompute.bench", "{\"block\":\"ota\",\"gate\":\"G0\"}"), "\"open\"");
    try t.expectEqualStrings(cell, try f.file("ota.shcomp"));
    try t.expect(try f.j.h.ports.stage.?.text(&f.stage, f.arena(), "ota.shcomp") == null);
}

/// A cell over the OTA, with a parameter of its own that sizes the load.
const TOP = "schemify 1 shcomp\n\npin OUT out 0 0\n\nparam CC 1p\nparam N 2\n  kind int\n\n" ++
    "impl sch schematic\n\ninst 000001 core:cap\n  at 0 0 R0\n  name C1\n  value \"{CC}\"\n" ++
    "inst 000002 core:res\n  at 100 0 R0\n  name R1\n  value 2k\n\n" ++
    "label 100001 0 30 R0 0\nlabel 100002 100 30 R0 0\n\nport 200001 0 -30 R0 OUT\n" ++
    "port 200002 100 -30 R0 OUT\n";
const MID = "schemify 1 shcomp\n\npin OUT out 0 0\n\nimpl sch schematic\n\n" ++
    "inst 000001 ./load\n  at 0 0 R0\n  name XL\ninst 000002 core:cap\n  at 100 30 R0\n" ++
    "  name C2\n  value 10f\ninst 000003 core:cap\n  at 200 30 R0\n  name C3\n\n" ++
    "label 100001 100 60 R0 0\nlabel 100002 200 60 R0 0\n\nport 200001 0 0 R0 OUT\n" ++
    "port 200002 100 0 R0 OUT\nport 200003 200 0 R0 OUT\n";

fn loadBench(comptime insts: []const u8) []const u8 {
    return "schemify 1 shbench\n\n" ++ insts ++ "\noutput bw " ++
        "\"cross(db(v(out)), -9.0309, -1)\"\n\n" ++
        "spec bw\n  min 100meg\n\ncode ac spice\n  | V1 in 0 dc 0 ac 1\n  | RS in out 2k\n" ++
        "  | .ac dec 20 1k 10G\n";
}
const VIA = loadBench("inst 000001 ./mid\n  at 0 0 R0\n  name XM\n\nlabel 100001 0 0 R0 out\n");
const TWO = loadBench("inst 000001 ./mid\n  at 0 0 R0\n  name XM\ninst 000002 ./load\n" ++
    "  at 200 0 R0\n  name X2\n\nlabel 100001 0 0 R0 out\nlabel 100002 200 0 R0 out\n");
const BAD = loadBench("inst 000001 ./mid\n  at 0 0 R0\n  name XM\n\n" ++
    "label 100001 0 0 R0 out\n\nvar X \"nosuch * 2\"\n");
const SETS = loadBench("inst 000001 ./load\n  at 0 0 R0\n  name X1\n  CC 2p\n\n" ++
    "label 100001 0 0 R0 out\n");

fn loads(f: *staged.Fx) !void {
    for ([_][2][]const u8{
        .{ "load.shcomp", TOP }, .{ "mid.shcomp", MID },    .{ "via.shbench", VIA },
        .{ "two.shbench", TWO }, .{ "sets.shbench", SETS }, .{ "bad.shbench", BAD },
    }) |x| try f.j.tmp.dir.writeFile(t.io, .{ .sub_path = x[0], .data = x[1] });
}

test "a parameter of a cell two levels down, and a size that is a text" {
    try staged.ngspiceOrSkip();
    var f: staged.Fx = undefined;
    try f.init();
    defer f.deinit();
    try loads(&f);
    // |H|^2 = 1 / ((1 + RS/R1)^2 + (w RS C)^2) is 1/8 there, C = CC 1p + C2 10f + C3 1p (the
    // device's default: it has no line): down by each one's part of C, half up for R1.
    const s = try f.run("sim.sensitivity", "{\"bench\":\"via.shbench\",\"spec\":\"bw\"," ++
        "\"vary\":[\"load.shcomp CC\",\"load.shcomp R1 value\",\"mid.shcomp C3 value\"]}");
    const cc = s[std.mem.indexOf(u8, s, "\"load.shcomp CC\"").?..];
    try t.expectApproxEqRel(@as(f64, -0.4975), try number(cc, "\"sensitivity\":"), 0.02);
    const c3 = s[std.mem.indexOf(u8, s, "\"mid.shcomp C3 value\"").?..];
    try t.expectApproxEqRel(@as(f64, -0.4975), try number(c3, "\"sensitivity\":"), 0.02);
    const r1 = s[std.mem.indexOf(u8, s, "\"load.shcomp R1 value\"").?..];
    try t.expectApproxEqRel(@as(f64, 0.5), try number(r1, "\"sensitivity\":"), 0.02);
    // Sizes of two cells: each gets its own change, a parameter's is its default.
    const o = try f.run("sim.optimize", "{\"bench\":\"via.shbench\",\"budget\":60," ++
        "\"margin\":0.5,\"vary\":[\"load.shcomp CC 0.1p..10p\",\"load.shcomp R1 value 1k..9k\"," ++
        "\"mid.shcomp C2 value 1f..100f\"]}");
    try want(o, "\"staged\":true");
    const a = f.arena();
    const was = [_][2][]const u8{
        .{ "load.shcomp", "param CC 1p" }, .{ "mid.shcomp", "value 10f" },
    };
    for (was) |x| {
        const waits = doc.requests.stages(&f.e.project, try f.handle(x[0]));
        try t.expectEqual(@as(usize, 1), waits.len);
        const path = try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"}}", .{x[0]});
        try t.expect(!has(try f.ok("doc.read", path), x[1]));
        try want(try f.file(x[0]), x[1]); // the file is as it was
    }
    // As staged, the bench measures what the search said.
    const r = try f.run("sim.run", "{\"bench\":\"via.shbench\"}");
    try want(r, "\"view\":\"staged\"");
    try want(r, "\"pass\":1");
    const key = "\"worst\":";
    try t.expectApproxEqRel(try number(o, key), try number(r, key), 1e-3);
}

test "what is no size, or no argument, is refused with the reason, and nothing starts" {
    var f: staged.Fx = undefined;
    try open(&f, "noise_psrr");
    defer f.deinit();
    const a = f.arena();
    try loads(&f);
    try f.j.tmp.dir.createDirPath(t.io, ".schemify/pdks/kit");
    try f.j.tmp.dir.writeFile(t.io, .{ .sub_path = ".schemify/pdks/kit/x.shcomp", .data = TOP });
    const R = struct { []const u8, []const u8, []const u8, []const u8 };
    const long = "ota.shcomp M1 w " ++ @as([300]u8, @splat('1'));
    for ([_]R{
        .{ "via", "load.shcomp C1 value 1p..2p", "", "not a number: vary what it is made of" },
        .{ "two", "load.shcomp R1 value 1k..2k", "", "by two ways" },
        .{ "sets", "load.shcomp CC 1p..2p", "", "X1 in sets sets CC itself" },
        .{ "via", "load.shcomp N 1..4", "", "a count or a choice" },
        .{ "via", "ota.shcomp M1 w 1u..2u", "", "simulates no ota.shcomp" },
        .{ "ota_ac", "ota.shcomp M1 m 1..4", "", "a count or a choice" },
        .{ "ota_ac", "ota.shcomp M1+M3 w 1u..60u", "", "tied devices are one size" },
        .{ "ota_ac", "ota.shcomp M9 w 1u..60u", "", "no device M9" },
        .{ "ota_ac", "ota.shcomp M1 width 1u..60u", "", "no parameter `width`; it has" },
        .{ "ota_ac", "ota.shcomp gm_id 8..20", "", "no parameter `gm_id`" },
        .{ "ota_ac", "ota.shcomp M1 w", "", "needs a range" },
        .{ "ota_ac", "ota.shcomp M1 w 60u..1u", "", "from the smaller to the larger" },
        .{ "ota_ac", "ota.shcomp M1 w 1u..inf", "", "write `ota.shcomp M1+M2 w" },
        .{ "ota_ac", "ota.shcomp M1 w 1.234u..9u", "", "three digits" },
        .{ "ota_ac", "ota.shcomp M1 w 1u..2u 900", "", "2 to 64 points" },
        .{ "ota_ac", long, "", "at most 256 bytes" },
        .{ "ota_ac", "ota_ac.shbench CL 1p..2p", "", "starts with the cell" },
        .{ "ota_ac", "../x.shcomp M1 w 1u..2u", "", "outside the project" },
        .{ "ota_ac", "/etc/x.shcomp M1 w 1u..2u", "", "project-relative" },
        .{ "ota_ac", ".schemify/pdks/kit/x.shcomp R1 value 1k..2k", "", "a PDK file" },
        .{ "ota_ac", "ota.shcomp M1\\\"\\ninsert w 1u..2u", "", "write `ota.shcomp M1+M2 w" },
        .{ "ota_ac", "ota.shcomp \\\"{M1}\\\" w 1u..2u", "", "no device \"{M1}\"" },
        .{ "ota_ac", "ota.shcomp M1 w 1u..2u\",\"ota.shcomp M2+M1 w 1u..2u", "", "two entries" },
        .{ "ota_ac", "ota.shcomp M1 w 1u..60u", ",\"budget\":2", "give `budget` 3 at least" },
        .{ "ota_ac", "ota.shcomp M1 w 1u..60u", ",\"margin\":2", "`margin`" },
        .{ "ota_ac", "ota.shcomp M1 w 1u..60u", ",\"area_max\":-1", "`area_max`" },
        .{ "ota_ac", "ota.shcomp M1 w 1u..60u", ",\"corners\":[\"zz\"]", "no corner `zz`" },
        .{ "ota_ac", "ota.shcomp M1 w 1u..60u", ",\"record\":\"r\"", "leave `record` out" },
        .{ "ota_ac", "ota.shcomp M1 w 1u..60u", ",\"benches\":[\"./ota_ac.shbench\"]", "twice" },
        .{ "ota_ac", "ota.shcomp M1 w 1u..60u", ",\"benches\":[\"via.shbench\"]", "simulates no" },
        .{ "ota_ac", "ota.shcomp M1 w 1u..60u", ",\"benches\":[\"ota.shcomp\"]", "not a bench" },
        .{ "via", "load.shcomp CC 1p..2p", ",\"benches\":[\"bad.shbench\"]", "run blocked" },
    }) |x| {
        const args = try std.fmt.allocPrint(a, "{{\"bench\":\"{s}.shbench\",\"vary\":[\"{s}\"]" ++
            "{s}}}", .{ x[0], x[1], x[2] });
        try want(try f.err("sim.optimize", args), x[3]);
    }
    try want(try f.err("sim.optimize", "{\"bench\":\"ota_ac.shbench\",\"area_max\":9}"), "goes " ++
        "with `vary`");
    try want(try f.err("sim.sweep", "{\"bench\":\"ota_ac.shbench\"}"), "or sizes in `vary`");
    const many = "{\"bench\":\"ota_ac.shbench\",\"vary\":[\"ota.shcomp M1 w 1u..2u 64\"," ++
        "\"ota.shcomp M1 l 1u..2u 64\"]}";
    try want(try f.err("sim.sweep", many), "4096 points, at most 2048");
    try want(try f.ok("task.list", "{}"), "\"tasks\":[]");
    try t.expectEqual(@as(usize, 0), f.j.h.admission.reservations.items.len);
    // Plan mode runs what stages nothing, and no search.
    f.j.h.plan.on = true;
    try want(try f.err("sim.optimize", SEARCH), "lan mode");
}

test "a cancelled search stops every bench and stages nothing" {
    try staged.ngspiceOrSkip();
    var f: staged.Fx = undefined;
    try open(&f, "noise_psrr");
    defer f.deinit();
    const d = try f.ok("sim.optimize", SEARCH);
    try want(d, "\"task\":\"t1\"");
    for (0..20) |_| try f.j.h.tick();
    _ = try f.ok("task.cancel", "{\"task\":\"t1\"}");
    try want(try f.j.wait("t1"), "\"state\":\"cancelled\"");
    try t.expect(try f.j.h.ports.stage.?.text(&f.stage, f.arena(), "ota.shcomp") == null);
    try t.expectEqual(@as(usize, 0), f.j.h.jobs.items.len);
}

/// Other first guesses of `noise_psrr`, drawn once (log-uniform in the ranges, seeds 1 to 5).
const STARTS = [_]?u64{ null, 1, 2, 3, 4, 5 };

test "budget: the search from several starts (SCHEMIFY_BUDGET=1)" {
    if (t.environ.getPosix("SCHEMIFY_BUDGET") == null) return error.SkipZigTest;
    try staged.ngspiceOrSkip();
    for (STARTS) |start| {
        var f: staged.Fx = undefined;
        try open(&f, "noise_psrr");
        defer f.deinit();
        const a = f.arena();
        if (start) |seed| {
            var rng: std.Random.DefaultPrng = .init(seed);
            const R = struct { []const u8, []const u8, f64, f64 };
            var ops: std.ArrayList(u8) = .empty;
            for ([_]R{
                .{ "d00001 d00002", "w", 1, 60 },  .{ "d00001 d00002", "l", 0.5, 2 },
                .{ "d00003 d00004", "w", 1, 12 },  .{ "d00003 d00004", "l", 0.5, 2 },
                .{ "d00005", "w", 2, 16 },         .{ "d00006", "w", 1, 8 },
                .{ "d00005 d00006", "l", 0.5, 2 },
            }) |x| {
                const v = x[2] * std.math.pow(f64, x[3] / x[2], rng.random().float(f64));
                var ids = std.mem.tokenizeScalar(u8, x[0], ' ');
                while (ids.next()) |id| {
                    try ops.print(a, "set_attr inst {s} {s} {d:.2}u\n", .{ id, x[1], v });
                }
            }
            const port = f.j.h.ports.stage.?;
            try t.expect(try port.run(port.ctx, "ota.shcomp", ops.items, "start") == null);
        }
        const t0 = std.Io.Timestamp.now(t.io, .awake);
        const s = try f.run("sim.optimize", SEARCH);
        const ns = t0.durationTo(std.Io.Timestamp.now(t.io, .awake)).toNanoseconds();
        std.debug.print("budget sizes start {?d}: feasible {}, {d} simulations, {d:.1} s, " ++
            "area {d}, slack {d}\n", .{
            start,                             has(s, "\"feasible\":true"),
            try number(s, "\"simulations\":"), @as(f64, @floatFromInt(ns)) / 1e9,
            try number(s, "\"area_um2\":"),    try number(s, "\"slack\":"),
        });
    }
}

const OTA = "\"ota.shcomp M1+M2 w 1u..60u\",\"ota.shcomp M1+M2 l 0.5u..2u\"," ++
    "\"ota.shcomp M3+M4 w 1u..40u\",\"ota.shcomp M3+M4 l 0.5u..2u\"," ++
    "\"ota.shcomp M5 w 1u..40u\",\"ota.shcomp M6 w 1u..20u\",\"ota.shcomp M5+M6 l 0.5u..2u\"";

test "budget: the other sizing evals, with the ranges their prompts allow (SCHEMIFY_BUDGET=1)" {
    if (t.environ.getPosix("SCHEMIFY_BUDGET") == null) return error.SkipZigTest;
    try staged.ngspiceOrSkip();
    const Task = struct { []const u8, []const u8, []const u8, bool };
    for ([_]Task{
        .{ "size_ota", "ota", "\"area_max\":60,\"vary\":[" ++ OTA ++ "]", true },
        .{ "area_margin", "ota", "\"area_max\":26,\"margin\":0.1,\"vary\":[" ++ OTA ++ "]", true },
        .{ "cannot_meet", "ota", "\"area_max\":60,\"vary\":[" ++ OTA ++ "]", false },
        .{ "size_opamp2", "opamp2", "\"area_max\":80,\"vary\":[\"opamp2.shcomp M1+M2 w " ++
            "1u..60u\",\"opamp2.shcomp M1+M2 l 0.5u..2u\",\"opamp2.shcomp M5 w 1u..20u\"]", true },
        .{ "comp_load", "opamp5", "\"area_max\":80,\"vary\":[\"opamp5.shcomp CC value " ++
            "0.5p..10p\",\"opamp5.shcomp RZ value 0.1k..20k\"]", true },
    }) |x| {
        var f: staged.Fx = undefined;
        try open(&f, x[0]);
        defer f.deinit();
        const args = try std.fmt.allocPrint(f.arena(), "{{\"bench\":\"{s}_ac.shbench\"," ++
            "\"benches\":[\"{s}_dc.shbench\"],{s}}}", .{ x[1], x[1], x[2] });
        const t0 = std.Io.Timestamp.now(t.io, .awake);
        const s = try f.run("sim.optimize", args);
        const ns = t0.durationTo(std.Io.Timestamp.now(t.io, .awake)).toNanoseconds();
        std.debug.print("budget sizes {s}: feasible {}, {d} simulations, {d:.1} s, area {d}, " ++
            "slack {d}\n", .{
            x[0],                              has(s, "\"feasible\":true"),
            try number(s, "\"simulations\":"), @as(f64, @floatFromInt(ns)) / 1e9,
            try number(s, "\"area_um2\":"),    try number(s, "\"slack\":"),
        });
        if (!x[3]) try t.expect(has(s, "That is no proof")); // and never a false pass
        if (!x[3]) try t.expect(has(s, "\"staged\":false"));
    }
}
