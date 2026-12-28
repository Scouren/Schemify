//! The bridge over a real editor: a wasm plugin (`test_guest.zig`, assembled in the test) loads,
//! its functions answer the registry, its command row reaches the editor, and a command typed in
//! the editor's stream is delivered by frame steps 10-11 and answered on the status line in the
//! same frame.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const abi = @import("../../../abi/abi.zig");
const doc = @import("../../../entity/doc/doc.zig");
const format = @import("../../../entity/format/format.zig");
const session_mod = @import("../../../entity/session/session.zig");
const editor = @import("../../commands/editor.zig");
const expr = @import("../../../entity/expr/expr.zig");
const bridge = @import("bridge.zig");
const guest = @import("test_guest.zig");

const Editor = editor.Editor;

/// An editor over a one-cell project, a bridge on it, and the gm/Id guest loaded.
const World = struct {
    e: Editor,
    b: *bridge.Bridge,
    reqs: editor.apply.Reqs = .empty,
    diags: std.ArrayList(format.Diagnostic) = .empty,

    fn init(w: *World, load: bool) !void {
        const gpa = t.allocator;
        w.diags = .empty;
        w.reqs = .empty;
        var p = try doc.project.Project.init(gpa, null, null, 7, &w.diags);
        const seed = "schemify 1 shcomp\n  doc seed\n\nimpl sch schematic\n";
        const o = try p.open(gpa, "", "a.shcomp", seed, null, &w.diags);
        gpa.free(o.diags);
        w.e = .init(gpa, p, try session_mod.Session.init(gpa, "/p", &.{"/p"}));
        try w.e.session.docs.add(gpa, o.handle, "/p/a.shcomp", "/p/j");
        try w.e.session.tabs.openTab(gpa, &w.e.sel, o.handle, .schematic, false);
        w.e.canvas = .{ .x0 = 0, .y0 = 0, .x1 = 800, .y1 = 600 };
        w.b = try bridge.Bridge.create(gpa);
        if (load) {
            const wasm = try guest.build(gpa);
            defer gpa.free(wasm);
            _ = try w.b.plugins.load("gmid", wasm, &.{}, abi.fuel_default);
        }
        w.e.host = w.b.port();
    }

    fn deinit(w: *World) void {
        w.b.destroy();
        w.reqs.deinit(t.allocator);
        w.diags.deinit(t.allocator);
        w.e.deinit();
    }
};

test "the guest's functions answer the registry once its load event composed them" {
    var w: World = undefined;
    try w.init(true);
    defer w.deinit();
    const f = w.b.registry();
    const lookup: [3]expr.Value = .{ .{ .str = "nch" }, .{ .num = 10 }, .{ .num = 5e-7 } };
    try t.expect(f.call("gmid.vgs", &lookup) == null);
    _ = try editor.frame.step(&w.e, .{}, 1); // delivers `load`: the composition has the rows
    for (guest.rows) |r| {
        const args = lookup ++ [1]expr.Value{.{ .num = 1e-5 }};
        const got = f.call(r.name, args[0..r.arity]).?.value.num;
        const want = std.fmt.parseFloat(f64, r.answer) catch unreachable;
        try t.expectEqual(want, got);
    }
    const few = f.call("gmid.vgs", &.{.{ .num = 1 }}).?;
    try t.expectEqual(expr.Code.X008, few.err.code);
    try t.expectEqualStrings("gmid.vgs takes 3 arguments, got 1", few.err.msg);
    try t.expect(f.call("gmid.nope", &.{}) == null);
    const cx: expr.Value = .{ .cnum = .{ .re = 1, .im = 2 } };
    const cplx = f.call("gmid.vgs", &.{ cx, cx, cx }).?;
    try t.expectEqual(expr.Code.X003, cplx.err.code);
}

test "a plugin command typed in the editor is delivered and answered in one frame" {
    var w: World = undefined;
    try w.init(true);
    defer w.deinit();
    _ = try editor.frame.step(&w.e, .{}, 1);
    try t.expectEqualStrings("gmid: hi", w.e.status()); // the load event's log line
    try t.expect(w.e.commands.plugin.find("gmid.hello") != null);
    try w.e.say("");
    const ticket = try editor.queue.commandAnswered(&w.e, "gmid.hello", "");
    _ = try editor.frame.step(&w.e, .{}, 2);
    try t.expectEqualStrings("gmid: hi", w.e.status());
    const said = (try editor.queue.takeSaid(&w.e, ticket)).?;
    defer t.allocator.free(said);
    try t.expectEqualStrings("gmid: hi", said);
    try t.expectEqual(@as(usize, 0), w.e.out.events.items.len);
}

test "an editor with no plugin discards what it queued for plugins" {
    var w: World = undefined;
    try w.init(false);
    defer w.deinit();
    w.e.flags.sel_moved = true;
    try w.e.out.doc_changed.append(t.allocator, .{ .index = 0, .generation = 0 });
    _ = try editor.frame.step(&w.e, .{}, 1);
    try t.expectEqual(@as(usize, 0), w.e.out.doc_changed.items.len);
    try t.expect(!w.e.flags.sel_moved);
}
