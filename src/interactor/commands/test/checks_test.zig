//! The Checks pane's click through `dispatch` on a real editor (run from the repository
//! root): a cell whose instances name a library that is not there lists findings after the
//! frame's elab step, and `checks.pick` on a row says its line, selects its object alone
//! and fits the camera to it.

// tidy: allow-file(allocation-in-loop) fixtures built once per test

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const format = @import("../../../entity/format/format.zig");
const session_mod = @import("../../../entity/session/session.zig");
const ed = @import("../editor.zig");
const dispatch = @import("../dispatch.zig");
const apply = @import("../apply.zig");
const frame = @import("../frame.zig");
const Editor = ed.Editor;
const gpa = t.allocator;

fn open() !Editor {
    const text = try std.Io.Dir.cwd().readFileAlloc(
        t.io,
        "tests/fixtures/format/ota5t.shcomp",
        gpa,
        .limited(1 << 22),
    );
    defer gpa.free(text);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try doc.project.Project.init(gpa, null, null, 7, &diags);
    errdefer p.deinit(gpa);
    const o = try p.open(gpa, "", "ota5t.shcomp", text, null, &diags);
    gpa.free(o.diags);
    var s = try session_mod.Session.init(gpa, "/p", &.{"/p"});
    errdefer s.deinit(gpa);
    var e: Editor = .init(gpa, p, s);
    errdefer e.deinit();
    try e.session.docs.add(gpa, o.handle, "/p/x", "/p/.schemify/journal/x.journal");
    try e.session.tabs.openTab(gpa, &e.sel, o.handle, .schematic, false);
    e.canvas = .{ .x0 = 0, .y0 = 0, .x1 = 800, .y1 = 600 };
    return e;
}

test "a click on a finding selects its object alone and fits the camera" {
    var e = try open();
    defer e.deinit();
    _ = try frame.step(&e, .{}, 0);
    _ = try frame.step(&e, .{}, 1);
    const c = &e.elab.checks;
    try t.expect(c.len() > 0);
    var picked = false;
    for (0..c.len()) |i| {
        var node: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&node, "checks.row.{d}", .{i});
        var reqs: apply.Reqs = .empty;
        defer reqs.deinit(gpa);
        const before = e.camera();
        _ = try dispatch.dispatch(&e, &reqs, "checks.pick", "", name, .user);
        try t.expect(std.mem.startsWith(u8, e.status(), c.code.items[i].asStr()));
        if (e.selected().len == 0) continue;
        try t.expectEqual(@as(usize, 1), e.selected().len);
        try t.expect(before.scale != e.camera().scale or before.cx != e.camera().cx);
        picked = true;
        break;
    }
    try t.expect(picked);
}

test "a click past the table or on a finding with no object only says nothing" {
    var e = try open();
    defer e.deinit();
    _ = try frame.step(&e, .{}, 0);
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    _ = try dispatch.dispatch(&e, &reqs, "checks.pick", "", "checks.row.9999", .user);
    try t.expectEqual(@as(usize, 0), e.selected().len);
}
