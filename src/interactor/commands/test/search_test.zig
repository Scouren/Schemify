//! Tools -> Find through the frame spine: Find selects the matches, Replace all replaces them in a
//! single undo step, no value says so, and the dialog keeps what was typed and searched for.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const files_test = @import("files_test.zig");
const frame = @import("../frame.zig");
const dispatch = @import("../dispatch.zig");
const Fix = files_test.Fix;
const gpa = t.allocator;

const TOP = "schemify 1 shcomp\n  doc top\n\nimpl sch schematic\n\n" ++
    "inst x00001 ./a\n  at 0 0 R0\n  name x1\n  W 1u\n" ++
    "inst x00002 ./a\n  at 100 0 R0\n  name x2\n  W 2u\n" ++
    "label 0bbbba 0 0 R0 vin_p\n";

fn load(f: *Fix) !void {
    var diags: std.ArrayList(@import("../../../entity/format/format.zig").Diagnostic) = .empty;
    defer diags.deinit(gpa);
    const o = try f.e.project.open(gpa, "", "top.shcomp", TOP, null, &diags);
    gpa.free(o.diags);
    f.h = o.handle;
    const path = try std.fs.path.join(gpa, &.{ f.root, "top.shcomp" });
    defer gpa.free(path);
    try f.addDoc(o.handle, path);
    try f.e.session.tabs.openTab(gpa, &f.e.sel, o.handle, .schematic, false);
}

fn node(f: *Fix, command: []const u8, nd: []const u8, arg: []const u8) !void {
    const r: dispatch.Request = .{ .command = command, .node = nd, .arg = arg };
    _ = try frame.step(&f.e, .{ .routed = &.{r} }, 1);
    try f.settle();
}

fn search(f: *Fix, field: []const u8, value: []const u8, with: []const u8) !void {
    try node(f, "tools.search", "", "");
    try node(f, "props.field", "dialog.props.val.3", "false");
    try node(f, "props.field", "dialog.props.val.0", field);
    try node(f, "props.field", "dialog.props.val.1", value);
    try node(f, "props.field", "dialog.props.val.2", with);
    const button = if (with.len > 0) "dialog.props.replace" else "dialog.props.ok";
    try node(f, "props.ok", button, "");
}

test "search OK selects the matches, replaces them in one undo, and wants a value" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try load(&f);
    try search(&f, "", "", "");
    try t.expectEqualStrings("Nothing to look for: type it in Find", f.e.status());
    try search(&f, "name", "x", "");
    try t.expectEqualStrings("2 object(s) found", f.e.status());
    try t.expectEqual(@as(usize, 2), f.e.selected().len);
    try search(&f, "", "nothing-like-this", "");
    try t.expectEqualStrings("nothing-like-this is not found", f.e.status());
    // Replace: the net label, the instance names and an attribute in one transaction each.
    try search(&f, "net", "vin", "in");
    try t.expectEqualStrings("1 replacement(s)", f.e.status());
    try search(&f, "name", "x", "y");
    try t.expectEqualStrings("2 replacement(s)", f.e.status());
    const text = try f.e.project.doc(f.h).?.canonical(gpa);
    defer gpa.free(text);
    try t.expect(std.mem.indexOf(u8, text, "name y1") != null);
    try t.expect(std.mem.indexOf(u8, text, "name y2") != null);
    try t.expect(std.mem.indexOf(u8, text, "in_p") != null);
    try search(&f, "W", "u", "n");
    try t.expectEqualStrings("2 replacement(s)", f.e.status());
    // One undo takes the last replace back whole.
    try node(&f, "edit.undo", "", "");
    const back = try f.e.project.doc(f.h).?.canonical(gpa);
    defer gpa.free(back);
    try t.expect(std.mem.indexOf(u8, back, "W 1u") != null);
    try t.expect(std.mem.indexOf(u8, back, "name y1") != null);
}

test "a field shows what was typed in it, the dropdown and the box take clicks, and all is kept" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try load(&f);
    try node(&f, "tools.search", "", "");
    f.e.flags.ui_stale = false;
    try node(&f, "field.typed", "dialog.props.val.1", "x1");
    try t.expectEqualStrings("x1", f.e.dialogs.open.props.fields[1].value);
    try node(&f, "props.field", "dialog.props.val.0.1", ""); // instance names
    try node(&f, "props.field", "dialog.props.val.3", ""); // the box is turned
    try node(&f, "field.typed", "dialog.props.val.2", "z");
    try node(&f, "props.ok", "dialog.props.val.1", ""); // Enter in Find: nothing is replaced
    try t.expectEqualStrings("1 object(s) found", f.e.status());
    try node(&f, "tools.search", "", "");
    const p = f.e.dialogs.open.props;
    for ([_][]const u8{ "name", "x1", "z", "true" }, p.fields) |want, x| {
        try t.expectEqualStrings(want, x.value);
    }
    // Every parameter set on the sheet can be searched alone.
    const last = p.fields[0].choices[p.fields[0].choices.len - 1];
    try t.expectEqualStrings("parameter W", last.label);
}
