//! `sim.new_bench` through the editor's frame on a real directory: the bench file instantiates the
//! cell with a label per pin and an `.op` block, a name queued but not yet written is skipped, and
//! once written it opens in a tab; the file-kind guard refuses a bench.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const apply = @import("../apply.zig");
const files_test = @import("files_test.zig");
const gpa = t.allocator;

fn addPins(f: *files_test.Fix) !void {
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    const text = "insert pin IN in -40 0\ninsert pin OUT out 40 0\n";
    const ops = (try doc.optext.opsFromText(f.e.frame.allocator(), text, .shcomp)).ok;
    try apply.commit(&f.e, &reqs, f.h, "pins", ops);
    _ = try apply.applyReqs(&f.e, &reqs);
}

test "new bench writes <cell>_tb.shbench, skips a queued name and opens the bench" {
    var f: files_test.Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try addPins(&f);
    _ = try @import("../frame.zig").step(&f.e, .{ .routed = &.{
        .{ .command = "sim.new_bench" },
        .{ .command = "sim.new_bench" },
    } }, 1);
    try t.expectEqual(@as(usize, 2), f.e.saves.jobs.items.len);
    try t.expect(std.mem.endsWith(u8, f.e.saves.jobs.items[0].path, "/a_tb.shbench"));
    try t.expect(std.mem.endsWith(u8, f.e.saves.jobs.items[1].path, "/a_tb2.shbench"));
    try f.settle();
    const got = try f.read("a_tb.shbench");
    defer gpa.free(got);
    try t.expect(std.mem.startsWith(u8, got, "schemify 1 shbench\n"));
    try t.expect(std.mem.indexOf(u8, got, " ./a\n  at 0 0 R0\n  name X1\n") != null);
    try t.expect(std.mem.indexOf(u8, got, " -40 0 R0 IN\n") != null);
    try t.expect(std.mem.indexOf(u8, got, " 40 0 R0 OUT\n") != null);
    try t.expect(std.mem.indexOf(u8, got, "code op spice\n  | .op\n") != null);
    // The last bench landed opens in a tab.
    try t.expect(std.mem.startsWith(u8, f.e.status(), "new bench "));
    try f.run("sim.new_bench", "");
    const why = "this needs a cell (.shcomp) or a primitive (.shprim), and a bench is open";
    try t.expectEqualStrings(why, f.e.status());
}

test "a new bench has the typical corner of the project's kit" {
    var f: files_test.Fix = undefined;
    try f.init(null);
    defer f.deinit();
    const a = f.e.frame.allocator();
    const none = try @import("../bench_ops.zig").kitCorners(a, &f.e.project);
    try t.expectEqual(@as(usize, 0), none.len); // no kit: no corner that names one
    var diags: std.ArrayList(@import("../../../entity/format/format.zig").Diagnostic) = .empty;
    defer diags.deinit(gpa);
    const map = "schemify 1 techmap\n  pdk asap7\n";
    const manifest = "schemify 1 project\n\nset PDK_MODELS kit/corners.lib\n" ++
        "lib tech map tech.map\n";
    var p = try doc.project.Project.init(gpa, manifest, null, 7, &diags);
    defer p.deinit(gpa);
    var found: std.ArrayList(doc.index.PathDiag) = .empty;
    defer found.deinit(gpa);
    _ = try p.indexLibrary(gpa, "tech", "", &.{.{ .path = "tech.map", .bytes = map }}, &found);
    const names = try @import("../bench_ops.zig").kitCorners(a, &p);
    try t.expectEqual(@as(usize, 3), names.len);
    try t.expectEqualStrings("tt", names[0]);
    const rec = try @import("../bench_ops.zig").kitCorner(a, names[0]);
    try t.expectEqualStrings("${PDK_MODELS}", rec.attrs[0].values[0]);
}
