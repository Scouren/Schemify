//! Nothing a row draws is cut by its own clip: an icon's ink stays inside the 16-unit icon box
//! it is rasterised in, an icon row holds its icon (a 16 px icon button with the kind's pad), a
//! popup opened near the window's bottom stays inside the window and holds its rows, and a
//! check mark sits on its row's centre line.
// tidy: allow-file(missing-assertion) window tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const lcgf = @import("lcgf");
const ui = @import("../../../entity/ui/ui.zig");
const icon = @import("../../../presenter/ui/icon.zig");
const default_ui = @import("default_ui");
const view = @import("../ui.zig");
const core_tail = @import("core_tail.zig");
const overlay = @import("../overlay.zig");
const icons = @import("../icons.zig");

const gpa = t.allocator;
const Rect = lcgf.types.Rect;
const limits: lcgf.context.Limits = .{ .nodes = 4096, .texts = 1024, .customs = 8 };

const Rig = struct {
    const BYTES = lcgf.context.Context.requiredBytes(limits);
    var buf: [BYTES]u8 align(lcgf.mem.column_align) = undefined;
    var atlas: icons.Icons = .{};
    var raster: icon.Raster = .{};
};

/// An icon button in the agent head's look, and a dropdown with a checked item, in the status
/// bar at the window's bottom.
const STATE =
    \\node clip.icon button
    \\  parent status
    \\  label "New chat"
    \\  icon "M 8 3.33 L 8 12.67 M 3.33 8 L 12.67 8"
    \\  command clip.run
    \\  style chat-icon
    \\node clip.mode dropdown
    \\  parent status
    \\  label Mode
    \\node clip.mode.a item
    \\  parent clip.mode
    \\  label "Agent"
    \\  checked 1
    \\  command clip.run
    \\  style chat-item
    \\node clip.mode.b item
    \\  parent clip.mode
    \\  label "Ask (read-only)"
    \\  checked 0
    \\  command clip.run
    \\  style chat-item
    \\
;

/// A dropdown with more rows than the window is high.
const LONG = blk: {
    var s: []const u8 = "node clip.long dropdown\n  parent status\n  label Long\n";
    for (0..40) |i| s = s ++ std.fmt.comptimePrint(
        "node clip.long.{d} item\n  parent clip.long\n  label Row\n  command clip.run\n",
        .{i},
    );
    break :blk s;
};

const Tables = struct {
    strings: ui.Strings = .{},
    state: ui.Contribution = .{},
    t: ui.UiTables = .{},

    fn init(x: *Tables) !void {
        var rej: [2]std.ArrayList(ui.Reject) = .{ .empty, .empty };
        defer for (&rej) |*r| r.deinit(gpa);
        var srej: std.ArrayList(ui.Reject) = .empty;
        defer srej.deinit(gpa);
        try ui.records.parse(gpa, &x.strings, core_tail.TAIL ++ STATE ++ LONG, &x.state, &srej);
        try t.expectEqual(@as(usize, 0), srej.items.len);
        const name = try x.strings.intern(gpa, "core.state");
        x.t = try ui.composeSets(gpa, &x.strings, .{
            .base = default_ui.ui ++ "\n" ++ default_ui.keymap,
            .sets = &.{.{ .name = "theme.modern", .body = default_ui.modern, .from = .app }},
            .tail = &.{.{ .name = name, .contribution = &x.state, .from = .app }},
        }, &rej);
    }

    fn deinit(x: *Tables) void {
        x.t.deinit(gpa);
        x.state.deinit(gpa);
        x.strings.deinit(gpa);
    }

    fn node(x: *const Tables, name: []const u8) ui.NodeIx {
        return x.t.nodes.find(x.strings.find(name).?).?;
    }
};

fn inside(in: Rect, out: Rect) bool {
    const e = 0.01;
    const lo = in.x0 >= out.x0 - e and in.y0 >= out.y0 - e;
    return lo and in.x1 <= out.x1 + e and in.y1 <= out.y1 + e;
}

test "every icon of the default UI keeps its ink inside the 16-unit icon box" {
    var tb: Tables = .{};
    try tb.init();
    defer tb.deinit();
    const r = &Rig.raster;
    var checked: usize = 0;
    var cut: usize = 0;
    for (tb.t.nodes.items(.icon), 0..) |sym, i| {
        if (sym == .none) continue;
        var p: [2]lcgf.paths.Path = .{
            .init(&r.verb[0], &r.px[0], &r.py[0]),
            .init(&r.verb[1], &r.px[1], &r.py[1]),
        };
        try t.expect(icon.parse(tb.strings.get(sym), 1, &p));
        for (p, 0..) |path, k| {
            // A stroke reaches half its width past its points; a curve stays in its hull.
            const half: f32 = if (k == 1) icon.STROKE / 2 else 0;
            for (path.x[0..path.points], path.y[0..path.points]) |x, y| {
                const lo = @min(x, y) - half;
                const ok = lo >= 0 and @max(x, y) + half <= icon.BOX;
                if (!ok) std.debug.print("{s}: ({d}, {d}) is cut\n", .{
                    tb.strings.get(tb.t.nodes.items(.id)[i]), x, y,
                });
                cut += @intFromBool(!ok);
            }
        }
        checked += 1;
    }
    try t.expectEqual(@as(usize, 0), cut);
    try t.expect(checked > 30);
}

test "icon rows hold their icons; a popup at the bottom holds its rows, its check on centre" {
    var tb: Tables = .{};
    try tb.init();
    defer tb.deinit();
    Rig.atlas.init();
    Rig.atlas.fill(&tb.t, &tb.strings);
    const m: view.Model = .{ .t = &tb.t, .s = &tb.strings };
    var ch: view.Chrome = .{ .icons = &Rig.atlas };
    const mode = tb.node("clip.mode");
    ch.menus[0] = mode;
    ch.menus_len = 1;
    var intents: view.Intents = .{};
    var ctx = try lcgf.context.Context.init(&Rig.buf, limits);
    const vp: [2]f32 = .{ 800, 600 };
    const in: lcgf.input.Input = .{ .viewport = vp, .pointer = .{ 400, 300 } };
    var out: lcgf.context.Output = undefined;
    for (0..4) |_| { // the popup's first frame measures it, the next places it
        var f = ctx.begin(&in);
        view.draw(&f, &m, &ch, &intents);
        out = f.end(.{});
        try t.expect(out.status.ok());
    }
    try t.expectEqual(@as(u8, 1), ch.menus_len);
    const tree = out.tree;
    // Icon rows: every part inside the row (its clip).
    var rows: usize = 0;
    for (tb.t.nodes.items(.icon), 0..) |sym, i| {
        if (sym == .none) continue;
        const k = tree.find(view.idOf(&tb.t, @intCast(i)));
        if (k >= tree.len) continue;
        const row = tree.rect(k);
        for (k + 1..tree.c.end[k]) |c| {
            const r = tree.rect(@intCast(c));
            if (r.x1 <= r.x0) continue; // a zero leaf (an icon row's empty text)
            if (!inside(r, row)) std.debug.print("{s}: {any} out of {any}\n", .{
                tb.strings.get(tb.t.nodes.items(.id)[i]), r, row,
            });
            try t.expect(inside(r, row));
        }
        rows += 1;
    }
    try t.expect(rows > 10);
    try t.expect(tree.find(view.idOf(&tb.t, tb.node("clip.icon"))) < tree.len);
    // The popup: inside the window, its rows inside it.
    const pk = tree.find(overlay.panelId(&tb.t, mode));
    try t.expect(pk < tree.len);
    const panel = tree.rect(pk);
    try t.expect(inside(panel, .{ .x0 = 0, .y0 = 0, .x1 = vp[0], .y1 = vp[1] }));
    for ([_][]const u8{ "clip.mode.a", "clip.mode.b" }) |name| {
        const k = tree.find(view.idOf(&tb.t, tb.node(name)));
        try t.expect(k < tree.len);
        try t.expect(inside(tree.rect(k), panel));
    }
    // The check square (the check column's one child) on its row's centre line.
    const a = tree.find(view.idOf(&tb.t, tb.node("clip.mode.a")));
    const row = tree.rect(a);
    const square = tree.rect(a + 2);
    try t.expect(square.x1 - square.x0 > 0);
    const mid = (row.y0 + row.y1) / 2;
    try t.expect(@abs((square.y0 + square.y1) / 2 - mid) <= 0.5);
}

test "a popup taller than the window stays in it and scrolls: by the wheel, and to the highlight" {
    var tb: Tables = .{};
    try tb.init();
    defer tb.deinit();
    const m: view.Model = .{ .t = &tb.t, .s = &tb.strings };
    var ch: view.Chrome = .{};
    ch.menus[0] = tb.node("clip.long");
    ch.menus_len = 1;
    var intents: view.Intents = .{};
    var ctx = try lcgf.context.Context.init(&Rig.buf, limits);
    const last = view.idOf(&tb.t, tb.node("clip.long.39"));
    const pid = overlay.panelId(&tb.t, ch.menus[0]);
    const Step = struct { wheel: f32 = 0, up: bool = false };
    var seen: [3]bool = undefined;
    var n: usize = 0;
    var at: [2]f32 = .{ 0, 0 };
    // Laid out and placed; then turned to its end; back; then the key walks to the last row.
    const steps = [_]Step{
        .{}, .{}, .{}, .{ .wheel = -99 }, .{}, .{ .wheel = 99 }, .{}, .{ .up = true }, .{},
    };
    for (steps, 0..) |s, i| {
        const up = [_]lcgf.input.Input.Event{
            .{ .kind = .press, .code = lcgf.widgets_popover.keys.up },
        };
        var in: lcgf.input.Input = .{ .viewport = .{ 800, 600 }, .wheel = .{ 0, s.wheel } };
        if (s.up) {
            in.events = &up;
            ch.hl = ui.NO_NODE; // the pointer that came onto the popup marked a row
        }
        in.pointer = at;
        var f = ctx.begin(&in);
        view.draw(&f, &m, &ch, &intents);
        const out = f.end(.{});
        try t.expect(out.status.ok());
        const panel = out.tree.rect(out.tree.find(pid));
        at = .{ (panel.x0 + panel.x1) / 2, (panel.y0 + panel.y1) / 2 };
        if (i < 3 or s.wheel != 0 or s.up) continue;
        try t.expect(panel.y0 >= 0 and panel.y1 <= 600);
        seen[n] = inside(out.tree.rect(out.tree.find(last)), panel);
        n += 1;
    }
    try t.expectEqual([3]bool{ true, false, true }, seen);
}
