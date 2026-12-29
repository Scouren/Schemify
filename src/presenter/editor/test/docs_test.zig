//! The docs page over a real editor and the composed default UI (run from the repository
//! root): the page lists the cell's prose and vars with the value elab computed, the
//! commands edit through one undo entry each, the source toggle and the text editor change
//! the records, and a hidden page is removed.

const std = @import("std");
const t = std.testing;
const editor = @import("../../../interactor/commands/editor.zig");
const pt = @import("present_test.zig");
const root = @import("../contribution.zig");
const gpa = t.allocator;

fn runNode(e: *editor.Editor, name: []const u8, arg: []const u8, node: []const u8) !void {
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    _ = try editor.dispatch.dispatch(e, &reqs, name, arg, node, .user);
    _ = try editor.apply.applyReqs(e, &reqs);
}

fn frames(e: *editor.Editor) !void {
    _ = try editor.frame.step(e, .{}, 0);
    _ = try editor.frame.step(e, .{}, 1);
}

test "the page lists prose and vars with their values" {
    var shell: pt.Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try pt.open(&shell, "ota5t.shcomp");
    defer e.deinit();
    var m: root.Model = .init(gpa);
    defer m.deinit();
    try t.expect(pt.has(try pt.present(&shell, &e, &m), "remove docs.pane\n"));
    try pt.run(&e, "view.docs", "");
    try frames(&e);
    const a = try gpa.dupe(u8, try pt.present(&shell, &e, &m));
    defer gpa.free(a);
    try t.expect(!pt.has(a, "remove docs.pane"));
    try t.expect(pt.has(a, "node docs.b.0 panel\n  parent docs.page\n"));
    try t.expect(pt.has(a, "node docs.b.0.0 prose\n  parent docs.b.0\n"));
    try t.expect(pt.has(a, "# 5T OTA"));
    try t.expect(pt.has(a, "node docs.b.1.name text_input\n  parent docs.b.1.row\n"));
    try t.expect(pt.has(a, "  value \"gm_target\"\n"));
    try t.expect(pt.has(a, "  value \"100u\"\n"));
    try t.expect(pt.has(a, "  label \"= 100uS\"\n"));
    try t.expect(pt.has(a, "  style \"docs-value\"\n"));
    try t.expect(pt.has(a, "set docs.source label Rendered\n"));
    // The source toggle shows the verbatim text in a fence.
    try pt.run(&e, "docs.source", "");
    const src = try pt.present(&shell, &e, &m);
    try t.expect(pt.has(src, "set docs.source label Source\n"));
    try t.expect(pt.has(src, "  style \"docs-source\"\n"));
    try t.expect(pt.has(src, "~~~\\n# 5T OTA"));
}

test "the commands edit one block each and undo restores it" {
    var shell: pt.Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try pt.open(&shell, "ota5t.shcomp");
    defer e.deinit();
    var m: root.Model = .init(gpa);
    defer m.deinit();
    try pt.run(&e, "view.docs", "");
    try frames(&e);
    const h, _ = e.active().?;
    const blocks = struct {
        fn n(ed: *const editor.Editor, hh: anytype) usize {
            return ed.project.doc(hh).?.doc_blocks.len;
        }
    }.n;
    try t.expectEqual(@as(usize, 2), blocks(&e, h));
    // A var's expression, through its field node.
    try runNode(&e, "docs.var_ok", "200u", "docs.b.1.expr");
    try frames(&e);
    try t.expect(pt.has(try pt.present(&shell, &e, &m), "  label \"= 200uS\"\n"));
    // Select, add a var after it, move it up, delete it.
    try runNode(&e, "docs.select", "", "docs.b.1.name");
    try t.expectEqual(@as(?u32, 1), e.page.sel);
    try runNode(&e, "docs.add_var", "", "");
    try t.expectEqual(@as(usize, 3), blocks(&e, h));
    try t.expectEqual(@as(?u32, 2), e.page.sel);
    try runNode(&e, "docs.move_up", "", "");
    try t.expectEqual(@as(?u32, 1), e.page.sel);
    try runNode(&e, "docs.delete_block", "", "");
    try t.expectEqual(@as(usize, 2), blocks(&e, h));
    try runNode(&e, "edit.undo", "", "");
    try t.expectEqual(@as(usize, 3), blocks(&e, h));
    // A prose block opens its editor, typing keeps the text, Enter applies it.
    try runNode(&e, "docs.edit", "", "docs.b.0.0");
    try frames(&e);
    const ed_text = try pt.present(&shell, &e, &m);
    try t.expect(pt.has(ed_text, "node docs.b.0.edit text_area\n  parent docs.b.0\n"));
    try t.expect(pt.has(ed_text, "node docs.b.0.preview prose\n"));
    try runNode(&e, "field.typed", "New title", "docs.b.0.edit");
    try runNode(&e, "docs.prose_ok", "", "docs.b.0.edit");
    try frames(&e);
    try t.expect(e.page.editing == null);
    try t.expect(pt.has(try pt.present(&shell, &e, &m), "New title"));
    // A blank text deletes the block.
    try runNode(&e, "docs.edit", "", "docs.b.0.0");
    try runNode(&e, "docs.prose_ok", "  ", "docs.b.0.edit");
    try t.expectEqual(@as(usize, 2), blocks(&e, h));
}

test "a new block has the keyboard, what is typed is kept, and Escape drops it" {
    var shell: pt.Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try pt.open(&shell, "ota5t.shcomp");
    defer e.deinit();
    var m: root.Model = .init(gpa);
    defer m.deinit();
    try pt.run(&e, "view.docs", "");
    const h, _ = e.active().?;
    const n = e.project.doc(h).?.doc_blocks.len;
    // Text: the editor is open and empty; left empty, the block goes again.
    try runNode(&e, "docs.add_prose", "", "");
    try frames(&e);
    try t.expectEqual(n + 1, e.project.doc(h).?.doc_blocks.len);
    try t.expectEqualStrings("docs.b.2.edit", e.dialogs.focus_next.?);
    try runNode(&e, "docs.prose_ok", "", "");
    try t.expectEqual(n, e.project.doc(h).?.doc_blocks.len);
    // A variable: its name is taken as typed when the keyboard leaves the field.
    try runNode(&e, "docs.add_var", "", "");
    try frames(&e);
    const row = e.page.sel.?;
    var buf: [32]u8 = undefined;
    const name = try std.fmt.bufPrint(&buf, "docs.b.{d}.name", .{row});
    try t.expectEqualStrings(name, e.dialogs.focus_next.?);
    const Named = struct {
        fn is(ed: *const editor.Editor, r: u32) []const u8 {
            const d = ed.project.doc(ed.active().?[0]).?;
            return d.strings.get(d.doc_blocks.items(.fields)[r][0]);
        }
    };
    try runNode(&e, "field.typed", "ib_ref", name);
    try runNode(&e, "docs.var_ok", "", "");
    try t.expectEqualStrings("ib_ref", Named.is(&e, row));
    for ([_][]const u8{ "gm_target", "2x", "" }) |no| { // taken, not a word, blank
        e.dialogs.focus_next = null;
        try runNode(&e, "docs.var_ok", no, name);
        try t.expectEqualStrings("ib_ref", Named.is(&e, row));
        try t.expectEqualStrings(name, e.dialogs.focus_next.?); // to write another
    }
    // Enter in the name goes to the value, and there it stays: never to the canvas.
    var expr_buf: [32]u8 = undefined;
    const expr = try std.fmt.bufPrint(&expr_buf, "docs.b.{d}.expr", .{row});
    for ([_][2][]const u8{ .{ "ib_ref", name }, .{ "5u", expr } }) |x| {
        try runNode(&e, "docs.var_ok", x[0], x[1]);
        try t.expectEqualStrings(expr, e.dialogs.focus_next.?);
    }
    try runNode(&e, "field.typed", "other", name);
    editor.docs_cmd.drop(&e);
    try runNode(&e, "docs.var_ok", "", "");
    try t.expectEqualStrings("ib_ref", Named.is(&e, row));
    // Its unit and limits, in the row the selected one has more.
    try runNode(&e, "docs.var_ok", "A", try std.fmt.bufPrint(&buf, "docs.b.{d}.unit", .{row}));
    try runNode(&e, "docs.var_ok", "1", try std.fmt.bufPrint(&buf, "docs.b.{d}.min", .{row}));
    try frames(&e);
    const shown = try pt.present(&shell, &e, &m);
    try t.expect(pt.has(shown, "(below min 1"));
    try t.expect(pt.has(shown, ".unit text_input\n"));
}
