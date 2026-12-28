//! What is read of a run of staged edits, and what a gate makes of it (harness plan T1): it is
//! measured again against what it simulated, and it is never a gate's evidence.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const staged = @import("test_staged.zig");
const has = @import("test_jobs.zig").has;
const want = staged.want;

const DETAILED = "{\"bench\":\"ota_tb.shbench\",\"response_format\":\"detailed\"}";

test "a run of a staged bench is measured with the outputs it was staged with" {
    try staged.ngspiceOrSkip();
    var f: staged.Fx = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.ok("edit.stage", "{\"path\":\"ota_tb.shbench\",\"ops\":\"insert output iin " ++
        "\\\"op(\\\\\\\"XOTA/M6\\\\\\\", id)\\\"\",\"label\":\"iin\"}");
    try want(try f.run("sim.run", staged.RUN), "\"view\":\"staged\"");
    const r = try f.ok("results.read", DETAILED);
    try want(r, "\"iin\":");
    try want(r, "\"itail\":");
}

test "a gate takes no run of staged edits as evidence, then the saved one" {
    try staged.ngspiceOrSkip();
    var f: staged.Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena();
    const spec = "insert spec itail\n  max 50u\n";
    _ = spec;
    try f.j.tmp.dir.writeFile(t.io, .{
        .sub_path = "ota_tb.shbench",
        .data = try std.mem.concat(a, u8, &.{ staged.TB, "\nspec itail\n  max 50u\n" }),
    });
    try f.j.tmp.dir.writeFile(t.io, .{
        .sub_path = ".schemify/tools/flow/gates.records",
        .data = "gates 1\nblock ota ota.shcomp\n",
    });
    _ = try f.width("M5", "8");
    try want(try f.run("sim.run", staged.RUN), "\"view\":\"staged\"");
    const bench = "{\"block\":\"ota\",\"gate\":\"G0\"}";
    const open = try f.ok("recompute.bench", bench);
    try want(open, "\"verdict\":\"open\"");
    try want(open, "staged edits is no evidence");
    try t.expect(!has(open, "\"pass\""));
    _ = try f.decide("ota.shcomp", 0, true);
    const text = try f.e.project.doc(try f.handle("ota.shcomp")).?.canonical(a);
    try f.j.tmp.dir.writeFile(t.io, .{ .sub_path = "ota.shcomp", .data = text });
    try want(try f.run("sim.run", staged.SAVED), "\"view\":\"saved\"");
    try want(try f.ok("recompute.bench", bench), "\"verdict\":\"pass\"");
}

test "T14: a change of a frozen bench says so to the person and to the model, whoever stages it" {
    var f: staged.Fx = undefined;
    try f.init();
    defer f.deinit();
    const op = "{\"path\":\"ota_tb.shbench\",\"label\":\"loosen\"," ++
        "\"ops\":\"insert spec itail\\n  max 1\\n\"}";
    const other = "{\"path\":\"./ota_tb.shbench\",\"ops\":\"insert var X 1\\n\",\"label\":\"x\"}";
    const note = "its gates are red until the person accepts the change as theirs";
    try t.expect(!has(try f.ok("edit.stage", op), note));
    try f.j.tmp.dir.writeFile(t.io, .{
        .sub_path = ".schemify/tools/flow/gates.records",
        .data = "gates 1\nblock ota ota.shcomp\nbench ota ota_tb.shbench " ++
            "0000000000000000000000000000000000000000000000000000000000000000\n",
    });
    try want(try f.ok("edit.stage", other), note);
    const stages = @import("../../../entity/doc/doc.zig").requests.stages(&f.e.project, try f.handle("ota_tb.shbench"));
    try t.expectEqualStrings("loosen (agent)", stages[0].label);
    try t.expectEqualStrings("x, FROZEN bench: gates turn red (agent)", stages[1].label);
    try t.expect(!has(try f.width("M5", "8"), note)); // the cell is not frozen
}
