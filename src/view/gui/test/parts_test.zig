//! The parts the chat is made of: a dropdown's drawn caret and its second word beside the first,
//! an icon before a button's text, a clickable box that answers the pointer, a bubble no wider
//! than its share, and a row of buttons that is seen while its message is under the pointer.
// tidy: allow-file(missing-assertion) window tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const lcgf = @import("lcgf");
const ui = @import("../../../entity/ui/ui.zig");
const view = @import("../ui.zig");
const icons = @import("../icons.zig");

const gpa = t.allocator;
const Rect = lcgf.types.Rect;
const limits: lcgf.context.Limits = .{ .nodes = 512, .texts = 128, .customs = 4 };

const RECORDS =
    \\style *
    \\  hover-bg 112233
    \\style window
    \\  dir column
    \\style pill
    \\  fg ff0000
    \\  accel-fg 00ff00
    \\  pad 8
    \\  gap 4
    \\  height 28
    \\style model
    \\  pad 8
    \\  gap 4
    \\  height 28
    \\  max-share 100
    \\style bar
    \\  dir row
    \\  height 40
    \\style tile
    \\  bg 101010
    \\  hover-bg 445566
    \\  height 40
    \\style plain
    \\  bg 101010
    \\  height 40
    \\style said
    \\  dir column
    \\style line
    \\  dir row
    \\style spacer
    \\  grow 1
    \\style bubble
    \\  dir column
    \\  pad 8
    \\  pad-y 8
    \\  max-share 80
    \\style acts
    \\  dir row
    \\  height 24
    \\  reveal 1
    \\node w window
    \\node bar panel
    \\  parent w
    \\  style bar
    \\node pick dropdown
    \\  parent bar
    \\  style pill
    \\  label "auto"
    \\  accel "High"
    \\node pick.a item
    \\  parent pick
    \\  label "auto"
    \\node mode dropdown
    \\  parent bar
    \\  style pill
    \\  label "Agent"
    \\  icon "M 8 3.33 L 8 12.67 M 3.33 8 L 12.67 8"
    \\node mode.a item
    \\  parent mode
    \\  label "Agent"
    \\node new button
    \\  parent bar
    \\  style pill
    \\  label "New"
    \\  icon "M 8 3.33 L 8 12.67 M 3.33 8 L 12.67 8"
    \\  command new
    \\node wide panel
    \\  parent w
    \\  style bar
    \\node wide.model dropdown
    \\  parent wide
    \\  style model
    \\  label "a model whose name is far too long for any row of a pane this narrow"
    \\  accel "High"
    \\node wide.model.a item
    \\  parent wide.model
    \\  label "auto"
    \\node wide.gap panel
    \\  parent wide
    \\  style spacer
    \\node wide.end button
    \\  parent wide
    \\  style pill
    \\  label "New"
    \\  command new
    \\node tile panel
    \\  parent w
    \\  style tile
    \\  command tile
    \\node plain panel
    \\  parent w
    \\  style plain
    \\  command plain
    \\node a panel
    \\  parent w
    \\  style said
    \\node a.row panel
    \\  parent a
    \\  style line
    \\node a.gap panel
    \\  parent a.row
    \\  style spacer
    \\node a.box panel
    \\  parent a.row
    \\  style bubble
    \\node a.text prose
    \\  parent a.box
    \\  value "only three words"
    \\node a.acts panel
    \\  parent a
    \\  style acts
    \\node agent.copy button
    \\  parent a.acts
    \\  label "Copy"
    \\  command copy
    \\node b panel
    \\  parent w
    \\  style said
    \\node b.row panel
    \\  parent b
    \\  style line
    \\node b.gap panel
    \\  parent b.row
    \\  style spacer
    \\node b.box panel
    \\  parent b.row
    \\  style bubble
    \\node b.text prose
    \\  parent b.box
    \\
;

const Rig = struct {
    const n = lcgf.context.Context.requiredBytes(limits);
    var buf: [n]u8 align(lcgf.mem.column_align) = undefined;
    var atlas: icons.Icons = .{};
    var ch: view.Chrome = .{};

    strings: ui.Strings = .{},
    tb: ui.UiTables = .{},
    ctx: lcgf.context.Context = undefined,
    out: lcgf.context.Output = undefined,

    fn init(r: *Rig) !void {
        const long: [300]u8 = @splat('x');
        var words = long;
        for (&words, 1..) |*c, k| if (k % 7 == 0) {
            c.* = ' ';
        };
        var c: ui.Contribution = .{};
        defer c.deinit(gpa);
        var rej: std.ArrayList(ui.Reject) = .empty;
        defer rej.deinit(gpa);
        const text = RECORDS ++ "set b.text value \"" ++ "{s}" ++ "\"\n";
        const src = try std.mem.replaceOwned(u8, gpa, text, "{s}", &words);
        defer gpa.free(src);
        try ui.records.parse(gpa, &r.strings, src, &c, &rej);
        try t.expectEqual(@as(usize, 0), rej.items.len);
        r.tb = try ui.compose(gpa, &r.strings, &c, &.{}, false);
        atlas.init();
        atlas.fill(&r.tb, &r.strings);
        ch = .{ .icons = &atlas };
        r.ctx = try .init(&buf, limits);
        for (0..4) |_| r.frame(.{ 390, 590 }, &.{});
    }

    fn deinit(r: *Rig) void {
        r.tb.deinit(gpa);
        r.strings.deinit(gpa);
    }

    fn frame(r: *Rig, at: [2]f32, events: []const lcgf.input.Input.Event) void {
        const m: view.Model = .{ .t = &r.tb, .s = &r.strings };
        const in: lcgf.input.Input = .{
            .viewport = .{ 400, 600 },
            .pointer = at,
            .events = events,
        };
        var intents: view.Intents = .{};
        var f = r.ctx.begin(&in);
        view.draw(&f, &m, &ch, &intents);
        r.out = f.end(.{});
    }

    fn row(r: *const Rig, name: []const u8) u32 {
        return r.out.tree.find(view.idOf(&r.tb, r.tb.nodes.find(r.strings.find(name).?).?));
    }

    fn rect(r: *const Rig, name: []const u8) Rect {
        return r.out.tree.rect(r.row(name));
    }

    /// The parts of row `name` that draw something: icons (the atlas's) and texts, by x.
    fn parts(r: *const Rig, name: []const u8, out: *[8]Part) []Part {
        const k = r.row(name);
        const tr = r.out.tree;
        var n_: usize = 0;
        for (k + 1..tr.c.end[k]) |c| {
            const b = tr.rect(@intCast(c));
            const icon = tr.c.look[c].texture == @backingInt(icons.TEXTURE);
            const text = tr.c.text[c] != lcgf.types.none;
            if (!icon and !text) continue;
            out[n_] = .{ .icon = icon, .x0 = b.x0, .x1 = b.x1 };
            n_ += 1;
        }
        return out[0..n_];
    }
};
const Part = struct { icon: bool, x0: f32, x1: f32 };

test "a dropdown's caret is an icon after its words; an icon leads a row that has a gap" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    var buf: [8]Part = undefined;
    // [auto][High][caret], the second word right after the first.
    const pick = r.parts("pick", &buf);
    try t.expectEqual(@as(usize, 3), pick.len);
    try t.expect(!pick[0].icon and !pick[1].icon and pick[2].icon);
    try t.expectApproxEqAbs(pick[0].x1 + 4, pick[1].x0, 1);
    try t.expectApproxEqAbs(pick[1].x1 + 4, pick[2].x0, 1);
    try t.expect(pick[2].x1 <= r.rect("pick").x1);
    // [icon][Agent][caret]
    const mode = r.parts("mode", &buf);
    try t.expectEqual(@as(usize, 3), mode.len);
    try t.expect(mode[0].icon and !mode[1].icon and mode[2].icon);
    // [icon][New]
    const new = r.parts("new", &buf);
    try t.expectEqual(@as(usize, 2), new.len);
    try t.expect(new[0].icon and !new[1].icon);
}

test "a pill takes what its row has left, its label cut, and no more" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    const bar = r.rect("wide");
    const pill = r.rect("wide.model");
    const end = r.rect("wide.end");
    try t.expectApproxEqAbs(bar.x1, end.x1, 1);
    try t.expect(pill.x1 <= end.x0 and pill.x1 - pill.x0 > 250);
    var buf: [8]Part = undefined;
    const parts = r.parts("wide.model", &buf);
    try t.expectEqual(@as(usize, 3), parts.len); // the second word and the caret stay whole
    try t.expect(parts[2].icon and parts[2].x1 <= pill.x1);
}

test "a box with a command is filled under the pointer, by its own class only" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    const fill = struct {
        fn f(x: *const Rig, name: []const u8) u32 {
            return x.out.tree.c.look[x.row(name)].fill;
        }
    }.f;
    const tile, const plain = .{ fill(&r, "tile"), fill(&r, "plain") };
    try t.expectEqual(tile, plain);
    const at = r.rect("tile");
    for (0..2) |_| r.frame(.{ 200, at.y0 + 5 }, &.{});
    try t.expect(fill(&r, "tile") != tile);
    const other = r.rect("plain");
    for (0..2) |_| r.frame(.{ 200, other.y0 + 5 }, &.{});
    try t.expectEqual(tile, fill(&r, "tile"));
    try t.expectEqual(plain, fill(&r, "plain")); // the `*` row's hover is no box's
}

test "a bubble fits its words and takes at most its share" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    const short = r.rect("a.box");
    const long = r.rect("b.box");
    try t.expect(short.x1 - short.x0 < 200);
    try t.expectApproxEqAbs(@as(f32, 400), short.x1, 1);
    try t.expectApproxEqAbs(@as(f32, 320), long.x1 - long.x0, 1);
    try t.expectApproxEqAbs(@as(f32, 400), long.x1, 1);
    // Its text wraps inside it, and the box is as tall as the lines.
    const text = r.rect("b.text");
    try t.expect(text.x0 >= long.x0 + 8 and text.x1 <= long.x1 - 8 + 0.5);
    try t.expect(text.y1 - text.y0 > 60);
    try t.expectApproxEqAbs(text.y1 + 8, long.y1, 1);
}

test "a message's buttons show while the pointer or the keyboard is in it" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    const alpha = struct {
        fn f(x: *const Rig) f32 {
            const tr = x.out.tree;
            return tr.x.row[tr.c.extra[x.row("a.acts")]].opacity;
        }
    }.f;
    try t.expectEqual(@as(f32, 0), alpha(&r));
    const room = r.rect("a.acts");
    try t.expectApproxEqAbs(@as(f32, 24), room.y1 - room.y0, 0.1);
    const box = r.rect("a.box");
    for (0..2) |_| r.frame(.{ box.x0 + 4, box.y0 + 4 }, &.{});
    try t.expectEqual(@as(f32, 1), alpha(&r));
    for (0..2) |_| r.frame(.{ 390, 590 }, &.{});
    try t.expectEqual(@as(f32, 0), alpha(&r));
    // Tab, from the first row on, until Copy has the keyboard.
    const tab = [_]lcgf.input.Input.Event{.{ .kind = .press, .code = 0x2b }};
    const copy = r.tb.nodes.find(r.strings.find("agent.copy").?).?;
    for (0..12) |_| {
        r.frame(.{ 390, 590 }, &tab);
        r.frame(.{ 390, 590 }, &.{});
        if (Rig.ch.keyed == copy) break;
    } else return error.NoFocus;
    r.frame(.{ 390, 590 }, &.{});
    try t.expectEqual(@as(f32, 1), alpha(&r));
}
