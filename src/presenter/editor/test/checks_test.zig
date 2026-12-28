//! The Checks pane over a real editor and the composed default UI (run from the repository
//! root): a cell whose instances name a missing library lists its findings as clickable rows,
//! the pane is rebuilt only when the findings table's epoch moves, and an empty table says so.

const std = @import("std");
const t = std.testing;
const editor = @import("../../../interactor/commands/editor.zig");
const pt = @import("present_test.zig");
const root = @import("../contribution.zig");
const gpa = t.allocator;

test "the Checks pane lists the findings and rebuilds only when the epoch moves" {
    var shell: pt.Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try pt.open(&shell, "ota5t.shcomp");
    defer e.deinit();
    _ = try editor.frame.step(&e, .{}, 0);
    const c = &e.elab.checks;
    try t.expect(c.len() > 0);
    try pt.run(&e, "view.checks", "");
    var m: root.Model = .init(gpa);
    defer m.deinit();
    const a = try gpa.dupe(u8, try pt.present(&shell, &e, &m));
    defer gpa.free(a);
    try t.expect(pt.has(a, "node checks.pane panel\n  parent dock.bottom\n"));
    try t.expect(pt.has(a, "node checks.row.0 button\n  parent checks.list\n"));
    try t.expect(pt.has(a, "  command \"checks.pick\"\n"));
    try t.expect(pt.has(a, "  label \"Checks: "));
    try t.expect(!pt.has(a, "Checks: not ported yet"));
    var want: std.Io.Writer.Allocating = .init(gpa);
    defer want.deinit();
    try editor.checks_cmd.line(&want.writer, &e, 0);
    try t.expect(pt.has(a, want.written()));
    try t.expectEqual(@as(u32, 1), m.checks.builds);
    // Recomposed with the epoch unchanged: the same text, no rebuild.
    try t.expectEqualStrings(a, try pt.present(&shell, &e, &m));
    try t.expectEqual(@as(u32, 1), m.checks.builds);
    // The table moved: one rebuild.
    c.epoch +%= 1;
    _ = try pt.present(&shell, &e, &m);
    try t.expectEqual(@as(u32, 2), m.checks.builds);
    // No checked cell: the empty state.
    c.clear(gpa);
    const empty = try pt.present(&shell, &e, &m);
    try t.expectEqual(@as(u32, 3), m.checks.builds);
    try t.expect(pt.has(empty, "  label \"No cell checked\"\n"));
    try t.expect(pt.has(empty, "Checks: 0 error(s), 0 warning(s), 0 row(s)"));
}

test "the pane is written only while shown" {
    var shell: pt.Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try pt.open(&shell, "ota5t.shcomp");
    defer e.deinit();
    var m: root.Model = .init(gpa);
    defer m.deinit();
    try t.expect(!pt.has(try pt.present(&shell, &e, &m), "checks.row"));
    try t.expectEqual(@as(u32, 0), m.checks.builds);
}
