//! A `tree` row folds the rows after it up to the next head, and a scroll pane whose rows
//! overflow it shows a bar that drags its offset (none when they fit).

const std = @import("std");
const t = std.testing;
const lcgf = @import("lcgf");
const ui = @import("../../../entity/ui/ui.zig");
const view = @import("../ui.zig");

const gpa = t.allocator;
const limits: lcgf.context.Limits = .{ .nodes = 256, .texts = 64, .customs = 4 };

const RECORDS =
    \\style pane
    \\  dir column
    \\  height 100
    \\style row
    \\  height 40
    \\style twist
    \\  width 16
    \\  height 16
    \\node w window
    \\node pane scroll
    \\  parent w
    \\  style pane
    \\node a tree
    \\  parent pane
    \\  style row
    \\node a.open label
    \\  parent a
    \\  checked 1
    \\  style twist
    \\node a.shut label
    \\  parent a
    \\  checked 0
    \\  style twist
    \\node a1 panel
    \\  parent pane
    \\  style row
    \\node b tree
    \\  parent pane
    \\  style row
    \\node b1 panel
    \\  parent pane
    \\  style row
    \\
;

const Rig = struct {
    const n = lcgf.context.Context.requiredBytes(limits);
    var buf: [n]u8 align(lcgf.mem.column_align) = undefined;
    var ch: view.Chrome = .{};
    tb: *const ui.UiTables,
    s: *const ui.Strings,
    ctx: lcgf.context.Context,
    out: lcgf.context.Output = undefined,

    fn frame(r: *Rig, at: [2]f32, left: bool) void {
        const m: view.Model = .{ .t = r.tb, .s = r.s };
        const in: lcgf.input.Input = .{
            .viewport = .{ 400, 300 },
            .pointer = at,
            .buttons = .{ .left = left },
        };
        var intents: view.Intents = .{};
        var f = r.ctx.begin(&in);
        view.draw(&f, &m, &ch, &intents);
        r.out = f.end(.{});
    }

    fn click(r: *Rig, at: [2]f32) void {
        for ([_]bool{ false, true, false, false }) |down| r.frame(at, down);
    }

    fn rect(r: *const Rig, id: lcgf.types.Id) ?lcgf.types.Rect {
        const k = r.out.tree.find(id);
        return if (k < r.out.tree.len) r.out.tree.rect(k) else null;
    }

    fn node(r: *const Rig, name: []const u8) ?lcgf.types.Rect {
        return r.rect(r.idOf(name));
    }

    fn idOf(r: *const Rig, name: []const u8) lcgf.types.Id {
        return view.idOf(r.tb, r.tb.nodes.find(r.s.find(name).?).?);
    }
};

test "a section head folds its rows, and the scroll bar shows and drags while rows overflow" {
    var strings: ui.Strings = .{};
    defer strings.deinit(gpa);
    var c: ui.Contribution = .{};
    defer c.deinit(gpa);
    var rej: std.ArrayList(ui.Reject) = .empty;
    defer rej.deinit(gpa);
    try ui.records.parse(gpa, &strings, RECORDS, &c, &rej);
    try t.expectEqual(@as(usize, 0), rej.items.len);
    var tb = try ui.compose(gpa, &strings, &c, &.{}, false);
    defer tb.deinit(gpa);
    Rig.ch = .{};
    var r: Rig = .{ .tb = &tb, .s = &strings, .ctx = try .init(&Rig.buf, limits) };
    for (0..3) |_| r.frame(.{ 390, 290 }, false);
    // 160 px of rows in a 100 px pane: a bar; the open chevron only.
    const bar = r.idOf("pane").with(3);
    const thumb = r.rect(bar).?;
    try t.expect(thumb.y0 == 0 and thumb.y1 > 24 and thumb.y1 < 100);
    try t.expect(r.node("a.open") != null and r.node("a.shut") == null);
    // Dragging it to the pane's bottom shows the last row's bottom there.
    const x = (thumb.x0 + thumb.x1) / 2;
    r.frame(.{ x, 5 }, false);
    r.frame(.{ x, 5 }, true);
    for (0..3) |_| r.frame(.{ x, 95 }, true);
    for (0..2) |_| r.frame(.{ x, 95 }, false);
    try t.expectEqual(@as(f32, 60), Rig.ch.kept(strings.find("pane").?, 0));
    try t.expectEqual(@as(f32, 100), r.rect(bar).?.y1);
    try t.expectEqual(@as(f32, 100), r.node("b1").?.y1);
    // Folded, `a` hides its row up to `b`; the rest (120 px) still overflows.
    Rig.ch.keep(strings.find("pane").?, 0);
    for (0..2) |_| r.frame(.{ 390, 290 }, false);
    r.click(.{ 200, 20 });
    try t.expect(r.node("a1") == null and r.node("b1") != null);
    try t.expect(r.node("a.open") == null and r.node("a.shut") != null);
    // Both folded: everything fits, so no bar. A second click opens `a` again.
    r.click(.{ 200, 60 });
    for (0..2) |_| r.frame(.{ 390, 290 }, false);
    try t.expect(r.node("b1") == null and r.rect(bar) == null);
    r.click(.{ 200, 20 });
    try t.expect(r.node("a1") != null);
}
