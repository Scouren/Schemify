//! The pointer state machine over a two-object scene: click selects, drag from a selected object
//! moves, drag from empty canvas boxes, right-drag zooms, right click opens the context menu, the
//! wheel zooms, the middle button pans, a plugin tool takes left presses and moves.

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const format = @import("../../../entity/format/format.zig");
const selection = @import("../../../entity/selection/selection.zig");
const session_mod = @import("../../../entity/session/session.zig");
const ed = @import("../editor.zig");
const gesture = @import("../gesture.zig");
const finish = @import("../finish.zig");
const apply = @import("../apply.zig");
const Editor = ed.Editor;
const ObjKey = selection.ObjKey;
const gpa = t.allocator;

const SEED = "schemify 1 shcomp\n  doc seed\n\nimpl sch schematic\n\n" ++
    "wire 000001 0 0 2 0\nwire 000002 10 10 12 10\n";

fn open() !Editor {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try doc.project.Project.init(gpa, null, null, 7, &diags);
    errdefer p.deinit(gpa);
    const o = try p.open(gpa, "", "a.shcomp", SEED, null, &diags);
    gpa.free(o.diags);
    var s = try session_mod.Session.init(gpa, "/p", &.{"/p"});
    errdefer s.deinit(gpa);
    var e: Editor = .init(gpa, p, s);
    errdefer e.deinit();
    try e.session.docs.add(gpa, o.handle, "/p/a.shcomp", "/p/.schemify/journal/a.shcomp.journal");
    try e.session.tabs.openTab(gpa, &e.sel, o.handle, .schematic, false);
    e.canvas = .{ .x0 = 0, .y0 = 0, .x1 = 800, .y1 = 600 };
    // Camera: 0.01 px per milli-unit at the origin, so screen (400, 300) is world (0, 0).
    e.setCamera(.{ .cx = 0, .cy = 0, .scale = 0.01 });
    e.opts.snap = 1000;
    return e;
}

const A = ObjKey.init(.wires, 1);
const B = ObjKey.init(.wires, 2);
const SCENE: finish.Scene = .{
    .keys = &.{ A, B },
    .bbox = &.{ .{ 0, 0, 2000, 0 }, .{ 10_000, 10_000, 12_000, 10_000 } },
    .geom = &.{ .{ 0, 0, 2000, 0 }, .{ 10_000, 10_000, 12_000, 10_000 } },
};

fn ev(e: *Editor, x: gesture.InputEvent, now: u64) !bool {
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    return gesture.gesture(e, &reqs, &SCENE, x, now);
}

test "click selects, drag moves the selection, release ends the move" {
    var e = try open();
    defer e.deinit();
    _ = try ev(&e, .{ .down = .{ .at = .{ 400, 300 }, .button = .left } }, 0);
    try t.expectEqualSlices(ObjKey, &.{A}, e.selected());
    try t.expect(e.g.tool == .press);
    _ = try ev(&e, .{ .up = .{ .at = .{ 400, 300 }, .button = .left } }, 10);
    try t.expect(e.g.tool == .idle);
    _ = try ev(&e, .{ .down = .{ .at = .{ 410, 300 }, .button = .left } }, 1000);
    _ = try ev(&e, .{ .move = .{ 440, 300 } }, 1010);
    try t.expect(e.g.tool == .move and e.g.tool.move.drag);
    try t.expectEqual(@as(i32, 3000), e.g.tool.move.to[0] - e.g.tool.move.from[0]);
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    _ = try gesture.gesture(
        &e,
        &reqs,
        &SCENE,
        .{ .up = .{ .at = .{ 440, 300 }, .button = .left } },
        1020,
    );
    try t.expect(e.g.tool == .idle);
    try t.expectEqual(@as(usize, 1), reqs.items.len);
    try t.expectEqualStrings("move", reqs.items[0].edit.tx.label);
    try t.expectEqual(@as(usize, 1), reqs.items[0].edit.tx.ops.len);
}

test "a press on a vertex of the selected wire drags just that point" {
    var e = try open();
    defer e.deinit();
    try e.setSelection(&.{A});
    _ = try ev(&e, .{ .down = .{ .at = .{ 400, 300 }, .button = .left } }, 0);
    try t.expect(e.g.tool == .vertex and e.g.tool.vertex.index == 0);
    _ = try ev(&e, .{ .move = .{ 380, 300 } }, 5);
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    const up: gesture.InputEvent = .{ .up = .{ .at = .{ 380, 300 }, .button = .left } };
    _ = try gesture.gesture(&e, &reqs, &SCENE, up, 9);
    try t.expect(e.g.tool == .idle);
    try t.expectEqual(@as(usize, 1), reqs.items.len);
    try t.expectEqualStrings("move vertex", reqs.items[0].edit.tx.label);
}

test "a box from empty canvas selects what it holds; right to left selects touching" {
    var e = try open();
    defer e.deinit();
    _ = try ev(&e, .{ .down = .{ .at = .{ 350, 250 }, .button = .left } }, 0);
    try t.expectEqual(@as(usize, 0), e.selected().len);
    _ = try ev(&e, .{ .move = .{ 530, 420 } }, 5);
    try t.expect(e.g.tool == .box);
    _ = try ev(&e, .{ .up = .{ .at = .{ 530, 420 }, .button = .left } }, 9);
    try t.expectEqualSlices(ObjKey, &.{ A, B }, e.selected());
    _ = try ev(&e, .{ .down = .{ .at = .{ 515, 410 }, .button = .left } }, 2000);
    _ = try ev(&e, .{ .move = .{ 505, 390 } }, 2005);
    _ = try ev(&e, .{ .up = .{ .at = .{ 505, 390 }, .button = .left } }, 2009);
    try t.expectEqualSlices(ObjKey, &.{B}, e.selected());
}

test "a right click takes what is under the pointer, unless that is selected already" {
    var e = try open();
    defer e.deinit();
    try e.setSelection(&.{A});
    for ([_]gesture.InputEvent{
        .{ .down = .{ .at = .{ 510, 400 }, .button = .right } },
        .{ .up = .{ .at = .{ 510, 400 }, .button = .right } },
    }) |x| _ = try ev(&e, x, 0);
    try t.expect(e.dialogs.open == .ctx and e.dialogs.open.ctx.selected);
    try t.expectEqualSlices(ObjKey, &.{B}, e.selected());
    e.closeDialog();
    try e.setSelection(&.{ A, B });
    for ([_]gesture.InputEvent{
        .{ .down = .{ .at = .{ 510, 400 }, .button = .right } },
        .{ .up = .{ .at = .{ 510, 400 }, .button = .right } },
    }) |x| _ = try ev(&e, x, 0);
    try t.expectEqual(2, e.selected().len);
}

test "right drag zooms, right click opens the context menu, wheel and middle drag" {
    var e = try open();
    defer e.deinit();
    _ = try ev(&e, .{ .down = .{ .at = .{ 400, 300 }, .button = .right } }, 0);
    _ = try ev(&e, .{ .up = .{ .at = .{ 500, 400 }, .button = .right } }, 5);
    try t.expect(e.camera().scale > 0.01);
    _ = try ev(&e, .{ .down = .{ .at = .{ 10, 10 }, .button = .right } }, 10);
    _ = try ev(&e, .{ .up = .{ .at = .{ 11, 10 }, .button = .right } }, 12);
    try t.expect(e.dialogs.open == .ctx and !e.dialogs.open.ctx.selected);
    e.closeDialog();
    const before = e.camera().scale;
    _ = try ev(&e, .{ .wheel = .{ .at = .{ 400, 300 }, .dy = 1 } }, 20);
    try t.expectApproxEqRel(before * 1.2, e.camera().scale, 1e-9);
    _ = try ev(&e, .{ .down = .{ .at = .{ 100, 100 }, .button = .middle } }, 30);
    const cx = e.camera().cx;
    _ = try ev(&e, .{ .move = .{ 120, 100 } }, 31);
    try t.expect(e.camera().cx != cx);
    _ = try ev(&e, .{ .up = .{ .at = .{ 120, 100 }, .button = .middle } }, 32);
    try t.expect(e.g.pan == null);
}

test "a plugin tool takes left presses and moves" {
    var e = try open();
    defer e.deinit();
    e.g.tool = .{ .plugin = .{ .owner = 5 } };
    _ = try ev(&e, .{ .down = .{ .at = .{ 400, 300 }, .button = .left } }, 0);
    _ = try ev(&e, .{ .move = .{ 410, 300 } }, 1);
    try t.expectEqual(@as(usize, 2), e.out.pointer.items.len);
    try t.expectEqual(ed.Phase.down, e.out.pointer.items[0].phase);
    try t.expectEqual(@as(u32, 5), e.out.pointer.items[1].owner);
    _ = try ev(&e, .{ .wheel = .{ .at = .{ 400, 300 }, .dy = -1 } }, 2);
    try t.expectEqual(@as(usize, 2), e.out.pointer.items.len);
}
