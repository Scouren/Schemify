//! The main area's records over a real editor: which pane stands where, the strip of each half
//! and the menu of its right click. Every contribution must parse with no rejected line.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks

const std = @import("std");
const t = std.testing;
const pt = @import("present_test.zig");
const root = @import("../contribution.zig");
const gpa = t.allocator;
const has = pt.has;

const World = struct {
    shell: pt.Shell = .{},
    e: pt.Editor = undefined,
    m: root.Model = undefined,

    fn init(w: *World, file: []const u8) !void {
        try w.shell.init();
        w.e = try pt.open(&w.shell, file);
        w.m = .init(gpa);
    }

    fn deinit(w: *World) void {
        w.m.deinit();
        w.e.deinit();
        w.shell.deinit();
    }

    fn run(w: *World, name: []const u8) ![]const u8 {
        try pt.run(&w.e, name, "");
        return pt.present(&w.shell, &w.e, &w.m);
    }
};

test "one view: its strip is the default UI's, lit, and each button opens and has a menu" {
    var w: World = .{};
    try w.init("ota5t.shcomp");
    defer w.deinit();
    const a = try pt.present(&w.shell, &w.e, &w.m);
    try t.expect(has(a, "set view.switch parent canvas\n"));
    try t.expect(has(a, "set switch.schematic style viewsw-on\n"));
    try t.expect(has(a, "set switch.docs command view.open.docs\n"));
    try t.expect(has(a, "set switch.cell input view.open_menu.settings\n"));
    try t.expect(has(a, "remove docs.pane\n") and has(a, "remove cell.pane\n"));
    try t.expect(!has(a, "view.switch.2") and !has(a, "switch.close"));
    const docs = try w.run("view.open.docs");
    try t.expect(has(docs, "remove canvas\n") and !has(docs, "remove docs.pane\n"));
    try t.expect(has(docs, "set view.switch parent view.head\nset view.switch order 1\n"));
    try t.expect(has(docs, "set switch.docs style viewsw-on\n"));
    try t.expect(has(docs, "set switch.schematic style viewsw\n"));
}

test "two halves stand in their places, each with its own strip, the keyboard's lit brighter" {
    var w: World = .{};
    try w.init("ota5t.shcomp");
    defer w.deinit();
    var a = try w.run("view.open.docs_right");
    try t.expect(has(a, "set canvas order 1\nset docs.pane order 2\n"));
    try t.expect(has(a, "set view.switch parent canvas\n"));
    try t.expect(has(a, "node view.switch.2 panel\n  parent view.head.2\n"));
    try t.expect(has(a, "set switch.schematic style viewsw-on\n"));
    try t.expect(has(a, "set switch.2.docs style viewsw-rest\n"));
    try t.expect(has(a, "node switch.2.close button\n") and has(a, "node switch.close button\n"));
    try t.expect(!has(a, "set work style"));
    a = try w.run("view.open.docs_top");
    try t.expect(has(a, "set docs.pane order 1\nset canvas order 2\n"));
    try t.expect(has(a, "set work style work-stack\n"));
    a = try w.run("view.split.close"); // the canvas has the keyboard
    try t.expect(has(a, "remove canvas\n") and !has(a, "view.switch.2"));
}

test "a view the cell lacks is grey and says why" {
    var w: World = .{};
    try w.init("ota_ac.shbench");
    defer w.deinit();
    const a = try pt.present(&w.shell, &w.e, &w.m);
    try t.expect(has(a, "set switch.symbol disabled 1\n"));
    try t.expect(has(a, "set switch.symbol tooltip \"a testbench has no symbol\"\n"));
}

test "the menu of a strip button: where it can open, and the halves' rows when there are two" {
    var w: World = .{};
    try w.init("ota5t.shcomp");
    defer w.deinit();
    var a = try w.run("view.open_menu.docs");
    try t.expect(has(a, "set dialog.ctx.title label Docs\n"));
    try t.expect(has(a, "node dialog.ctx.row.0 item\n  parent dialog.ctx\n" ++
        "  label \"Open here\"\n  command view.open.docs\n  style list-row\n"));
    try t.expect(has(a, "  label \"Open above\"\n  command view.open.docs_top\n"));
    try t.expect(!has(a, "Swap the two halves"));
    a = try w.run("view.open.docs_left"); // a row: the menu is gone
    try t.expect(!has(a, "dialog.ctx.row.0"));
    a = try w.run("view.open_menu.schematic");
    try t.expect(has(a, "  command view.open.schematic\n  style list-row\n  disabled 1\n" ++
        "  tooltip \"it is shown here\"\n"));
    try t.expect(has(a, "  label \"Swap the two halves\"\n  command view.split.swap\n"));
    try t.expect(has(a, "  label \"Close this half\"\n  command view.split.close\n"));
}
