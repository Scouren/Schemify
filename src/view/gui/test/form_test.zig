//! A form stands on the canvas (`canvas.floating`): a canvas child whose `value` is a side keeps
//! to that side, no taller than the canvas, its rows scrolling between its head and its foot; what
//! floats on the canvas makes room for it, and a press on it never reaches the schematic.
// tidy: allow-file(missing-assertion) window tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const lcgf = @import("lcgf");
const ui = @import("../../../entity/ui/ui.zig");
const view = @import("../ui.zig");
const keys = @import("../keys.zig");

const gpa = t.allocator;
const limits: lcgf.context.Limits = .{ .nodes = 512, .texts = 128, .customs = 4 };
const ROWS = 60;

const HEAD =
    \\style work
    \\  grow 1
    \\  dir row
    \\  stretch 1
    \\style switch
    \\  width 260
    \\  height 20
    \\style form
    \\  width 440
    \\  dir column
    \\  border 1
    \\style bar
    \\  height 30
    \\  dir row
    \\style row
    \\  height 24
    \\node w window
    \\node work panel
    \\  parent w
    \\  style work
    \\node canvas canvas
    \\  parent work
    \\node switch panel
    \\  parent canvas
    \\  style switch
    \\node form panel
    \\  parent canvas
    \\  value right
    \\  style form
    \\node form.head panel
    \\  parent form
    \\  style bar
    \\node props.form.pick dropdown
    \\  parent form.head
    \\  label lvt
    \\node props.form.pick.0 item
    \\  parent props.form.pick
    \\  label svt
    \\  command props.pick
    \\node form.body scroll
    \\  parent form
    \\node form.foot panel
    \\  parent form
    \\  style bar
    \\
;

const Rig = struct {
    const BYTES = lcgf.context.Context.requiredBytes(limits);
    var buf: [BYTES]u8 align(lcgf.mem.column_align) = undefined;
    var ch: view.Chrome = .{};
    strings: ui.Strings = .{},
    tb: ui.UiTables = .{},
    ctx: lcgf.context.Context = undefined,
    out: lcgf.context.Output = undefined,
    size: [2]f32,
    /// Canvas presses, keys and commands the frames so far pushed.
    downs: u32 = 0,
    keys: u32 = 0,
    commands: u32 = 0,

    fn init(r: *Rig, size: [2]f32, side: []const u8) !void {
        r.* = .{ .size = size };
        var text: std.Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        try text.writer.writeAll(HEAD);
        for (0..ROWS) |i| {
            try text.writer.print("node form.r{d} panel\n  parent form.body\n  style row\n", .{i});
        }
        try text.writer.writeAll("node props.form.last text_input\n  parent form.body\n");
        try text.writer.print("set form value {s}\n", .{side});
        var c: ui.Contribution = .{};
        defer c.deinit(gpa);
        var rej: std.ArrayList(ui.Reject) = .empty;
        defer rej.deinit(gpa);
        try ui.records.parse(gpa, &r.strings, text.written(), &c, &rej);
        try t.expectEqual(@as(usize, 0), rej.items.len);
        r.tb = try ui.compose(gpa, &r.strings, &c, &.{}, false);
        ch = .{};
        r.ctx = try .init(&buf, limits);
        for (0..4) |_| r.frame(.{ 1, 1 }, false, 0);
        r.downs = 0;
    }

    fn deinit(r: *Rig) void {
        r.tb.deinit(gpa);
        r.strings.deinit(gpa);
    }

    fn frame(r: *Rig, at: [2]f32, left: bool, wheel: f32) void {
        r.step(.{
            .viewport = r.size,
            .pointer = at,
            .buttons = .{ .left = left },
            .wheel = .{ 0, wheel },
        });
    }

    /// Presses key `code` (USB HID) and lets it go.
    fn key(r: *Rig, code: u8) void {
        const events = [_]lcgf.input.Input.Event{
            .{ .kind = .press, .code = code }, .{ .kind = .release, .code = code },
        };
        r.step(.{ .viewport = r.size, .pointer = .{ 1, 1 }, .events = &events });
        r.frame(.{ 1, 1 }, false, 0);
    }

    fn step(r: *Rig, in: lcgf.input.Input) void {
        const m: view.Model = .{ .t = &r.tb, .s = &r.strings };
        var intents: view.Intents = .{};
        var f = r.ctx.begin(&in);
        view.draw(&f, &m, &ch, &intents);
        keys.push(&in, &ch, &m, &intents);
        r.out = f.end(.{});
        for (intents.slice()) |i| switch (i) {
            .canvas => |p| r.downs += @intFromBool(p == .down or p == .wheel),
            .key => r.keys += 1,
            .command => r.commands += 1,
            else => {},
        };
    }

    fn click(r: *Rig, at: [2]f32) void {
        for ([_]bool{ false, true, false, false }) |down| r.frame(at, down, 0);
    }

    fn rect(r: *const Rig, name: []const u8) lcgf.types.Rect {
        const id = view.idOf(&r.tb, r.tb.nodes.find(r.strings.find(name).?).?);
        return r.out.tree.rect(r.out.tree.find(id));
    }
};

test "a canvas child with a side stands there, no taller than the canvas, its footer in view" {
    for ([_][2]f32{ .{ 1280, 800 }, .{ 800, 500 }, .{ 400, 300 } }) |size| {
        for ([_][]const u8{ "right", "left" }) |side| {
            var r: Rig = undefined;
            try r.init(size, side);
            defer r.deinit();
            const form = r.rect("form");
            const wide = @min(440, size[0] - 16);
            const x = if (std.mem.eql(u8, side, "left")) 8 else size[0] - 8 - wide;
            try t.expectEqual(x, form.x0);
            try t.expectEqual(x + wide, form.x1);
            try t.expectEqual([2]f32{ 8, size[1] - 8 }, .{ form.y0, form.y1 });
            const head, const body = .{ r.rect("form.head"), r.rect("form.body") };
            const foot = r.rect("form.foot");
            try t.expectEqual(@as(f32, 30), head.y1 - head.y0);
            try t.expectEqual(@as(f32, 30), foot.y1 - foot.y0);
            try t.expectEqual(form.y1, foot.y1);
            try t.expect(body.y0 == head.y1 and body.y1 == foot.y0);
            // The wheel scrolls its rows, and zooms nothing.
            const was = r.rect("form.r0").y0;
            r.frame(.{ x + 20, 100 }, false, -1);
            for (0..2) |_| r.frame(.{ x + 20, 100 }, false, 0);
            try t.expect(r.rect("form.r0").y0 < was);
            try t.expectEqual(@as(u32, 0), r.downs);
        }
    }
}

test "what floats on the canvas stays in the middle, and out from under the form" {
    var wide: Rig = undefined;
    try wide.init(.{ 1280, 800 }, "right");
    defer wide.deinit();
    try t.expectEqual(@as(f32, 510), wide.rect("switch").x0); // no need to move
    for ([_][]const u8{ "right", "left" }) |side| {
        var r: Rig = undefined;
        try r.init(.{ 800, 500 }, side);
        defer r.deinit();
        const form, const sw = .{ r.rect("form"), r.rect("switch") };
        try t.expect(sw.x1 <= form.x0 or sw.x0 >= form.x1);
        try t.expect(sw.x0 >= 0 and sw.x1 <= 800);
    }
}

test "a press between its fields does not reach the canvas, one beside it does" {
    var r: Rig = undefined;
    try r.init(.{ 1280, 800 }, "right");
    defer r.deinit();
    r.click(.{ 1000, 20 }); // its head
    r.click(.{ 1000, 400 }); // a row
    try t.expectEqual(@as(u32, 0), r.downs);
    r.click(.{ 400, 400 });
    try t.expectEqual(@as(u32, 1), r.downs);
}

test "a key opens the form's dropdown and picks in it; the key that closes it is the popup's" {
    var r: Rig = undefined;
    try r.init(.{ 1280, 800 }, "right");
    defer r.deinit();
    const tab, const enter, const down, const escape = .{ 0x2b, 0x28, 0x51, 0x29 };
    for (0..2) |_| r.key(tab); // past the canvas
    r.keys = 0;
    r.key(enter);
    try t.expectEqual(@as(u8, 1), Rig.ch.menus_len);
    r.key(escape);
    try t.expectEqual(@as(u8, 0), Rig.ch.menus_len);
    r.key(enter);
    r.key(down);
    r.key(enter);
    try t.expectEqual(@as(u8, 0), Rig.ch.menus_len);
    try t.expectEqual(@as(u32, 1), r.commands);
    try t.expectEqual(@as(u32, 0), r.keys); // the canvas got none of them
    r.key(escape);
    try t.expectEqual(@as(u32, 1), r.keys);
}

test "the field the keyboard goes to is scrolled into view, and the wheel may take it out again" {
    var r: Rig = undefined;
    try r.init(.{ 800, 500 }, "right");
    defer r.deinit();
    const at = [2]f32{ 600, 250 };
    Rig.ch.fresh = false; // as in the app: rows out of sight are not built
    for (0..3) |_| r.frame(at, false, 0);
    Rig.ch.focus = r.strings.find("props.form.last").?;
    r.ctx.inter.focus = @backingInt(view.idOf(&r.tb, r.tb.nodes.find(Rig.ch.focus).?));
    for (0..4) |_| r.frame(at, false, 0);
    const body, const last = .{ r.rect("form.body"), r.rect("props.form.last") };
    try t.expect(last.y0 >= body.y0 and last.y1 <= body.y1);
    for (0..20) |_| r.frame(at, false, 1);
    for (0..2) |_| r.frame(at, false, 0);
    try t.expect(r.rect("props.form.last").y0 > body.y1);
}
