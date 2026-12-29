//! `sim.optimize` through the editor's frame spine: a refused record is the status line, and
//! the rc bench's `fit` record runs on ngspice, candidate after candidate on the frame-polled
//! runner, to a staged edit of the varied var (skipped without ngspice, as `sim_test.zig`).
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const sim_test = @import("sim_test.zig");
const frame = @import("../frame.zig");
const sim_optimize = @import("../sim_optimize.zig");
const Bed = sim_test.Bed;
const gpa = t.allocator;

const RC = [_][]const u8{ "res.shprim", "cap.shprim", "tb.shbench" };

test "sim.optimize names a missing record and a bench with none" {
    var b: Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try b.init(try sim_test.fixtures(arena.allocator(), "rc", &RC), "tb.shbench");
    defer b.deinit();
    try b.command("sim.optimize", "nosuch");
    const refused = "optimize: select nosuch: the bench has no optimize `nosuch`";
    try t.expectEqualStrings(refused, b.e.status());
    try t.expect(!b.e.sim.running);
    try t.expect(b.e.sim.run == null and b.e.sim.opt == null);
    // Without the Python bundle (outside `nix develop`) the first candidate fails at once, and
    // the run is over before its status is read.
    if (b.env.get("SCHEMIFY_SPRACK") == null) return;
    // The run and the optimizer of a refusal are gone: a Simulate starts as usual.
    try b.command("sim.optimize", "fit");
    try t.expectEqualStrings("optimize fit: started", b.e.status());
    try t.expect(b.e.sim.running and b.e.sim.opt != null);
    try b.command("sim.cancel", "");
    try b.drive();
    try t.expect(b.e.sim.opt == null);
    var plain: Bed = undefined;
    const text = "schemify 1 shbench\n\ncode tran spice\n  | V1 in 0 1\n  | .tran 1u 1m\n";
    try plain.init(&.{.{ "tb.shbench", text }}, "tb.shbench");
    defer plain.deinit();
    try plain.command("sim.optimize", "");
    const none = "optimize: this bench has no optimizer: its Settings add one";
    try t.expectEqualStrings(none, plain.e.status());
}

test "sim.optimize runs the rc bench's record and stages the best point" {
    var b: Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const files = try sim_test.fixtures(a, "rc", &RC);
    files[2][1] = try std.mem.replaceOwned(u8, a, files[2][1], "budget 40", "budget 10");
    try b.init(files, "tb.shbench");
    defer b.deinit();
    if ((try sim_test.haveNgspice(&b)) == null) return;
    try b.command("sim.optimize", "fit");
    try t.expect(b.e.sim.running);
    try t.expect(frame.wakeMs(&b.e, .{}).? <= 25);
    try b.drive();
    const o = &b.e.sim.opt.?;
    try t.expectEqual(@as(u32, 10), o.opt.evaluationCount());
    // One job per candidate (one config, one corner), pushed one after another.
    try t.expectEqual(@as(u32, 10), b.e.sim.run.?.jobs.len());
    const staged = "optimize fit: best of 10 evaluations: staged R=";
    try t.expect(std.mem.startsWith(u8, b.e.status(), staged));
    try t.expect(b.e.sim.saved.len > 0);
    // The bench holds one stage, the best R, for the person to accept.
    try t.expectEqual(@as(usize, 1), doc.requests.stages(&b.e.project, b.top).len);
    // The Results pane's best row: that candidate's first job and the varied value.
    var buf: [256]u8 = undefined;
    const row = sim_optimize.best(&b.e.sim, &buf).?;
    try t.expectEqual(o.bestJob().?, row.job);
    try t.expect(std.mem.startsWith(u8, row.key, "fit: score "));
    try t.expect(std.mem.indexOf(u8, row.key, " at R=") != null);
    const best = o.opt.best().?;
    try t.expect(best.params[0] >= 100 and best.params[0] <= 10e3);
}
