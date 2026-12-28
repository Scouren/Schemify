//! The agent's log is windowed over rows of different heights (`tall.zig`): a transcript of
//! 400 messages (paragraphs, lists, tables, code, cards) builds a screenful and stays inside
//! the frame's limits at its top and at its bottom.

const std = @import("std");
const t = std.testing;
const lcgf = @import("lcgf");
const ui = @import("../../../entity/ui/ui.zig");
const default_ui = @import("default_ui");
const view = @import("../ui.zig");
const core_tail = @import("core_tail.zig");

const gpa = t.allocator;
const limits: lcgf.context.Limits = .{ .nodes = 4096, .texts = 1024, .customs = 8 };
const MESSAGES = 400;

const Rig = struct {
    const n = lcgf.context.Context.requiredBytes(limits);
    var buf: [n]u8 align(lcgf.mem.column_align) = undefined;
    var ch: view.Chrome = .{};
};

/// Message `k` of the transcript: a card every fifth, else Markdown of one of four shapes.
fn message(w: *std.ArrayList(u8), k: usize) !void {
    if (k % 5 == 4) {
        try w.print(gpa, "node agent.m.{d} panel\n  parent agent.log\n", .{k});
        const card = "node agent.m.{d}.t label\n  parent agent.m.{d}\n  label \"card {d}\"\n";
        return w.print(gpa, card, .{ k, k, k });
    }
    const bodies = [_][]const u8{
        "Sizing **M{d}** from $g_m/I_D$: the pair needs more width, see [the table](x).",
        "Steps for {d}:\\n- pick $g_m/I_D$\\n- read $J_D$\\n  - nested\\n2. size W",
        "| dev | W |\\n|---|---|\\n| M{d} | 4.2 |\\n| M3 | `2.0` |",
        "```spice\\n.op {d}\\n.dc V1 0 1.8 0.01\\n```",
    };
    try w.print(gpa, "node agent.m.{d} prose\n  parent agent.log\n  value \"", .{k});
    switch (k % 4) {
        inline 0...3 => |b| try w.print(gpa, bodies[b], .{k}),
        else => unreachable,
    }
    try w.appendSlice(gpa, "\"\n");
}

/// The frame's status and size, which ends of the transcript were built, and how far down the
/// window and the log reach (they stay inside the 800 px viewport).
const Shown = struct {
    ok: bool,
    nodes: u32,
    texts: u32,
    first: bool,
    last: bool,
    bottom: f32,
};

/// Frames of the transcript as it opens (at its bottom), then scrolled to `offset` px
/// (null: left there).
fn show(offset: ?f32) !Shown {
    var state: std.ArrayList(u8) = .empty;
    defer state.deinit(gpa);
    try state.appendSlice(gpa, core_tail.TAIL);
    const log_node = "node agent.log scroll\n  parent dock.bottom\n  style bottom-list\n";
    try state.appendSlice(gpa, log_node);
    for (0..MESSAGES) |k| try message(&state, k);
    var strings: ui.Strings = .{};
    defer strings.deinit(gpa);
    var contribution: ui.Contribution = .{};
    defer contribution.deinit(gpa);
    var rej: std.ArrayList(ui.Reject) = .empty;
    defer rej.deinit(gpa);
    try ui.records.parse(gpa, &strings, state.items, &contribution, &rej);
    try t.expectEqual(@as(usize, 0), rej.items.len);
    var rej2: [2]std.ArrayList(ui.Reject) = .{ .empty, .empty };
    defer for (&rej2) |*r| r.deinit(gpa);
    const name = try strings.intern(gpa, "core.state");
    var tables = try ui.composeSets(gpa, &strings, .{
        .base = default_ui.ui ++ "\n" ++ default_ui.keymap,
        .sets = &.{.{ .name = "theme.modern", .body = default_ui.modern, .from = .app }},
        .tail = &.{.{ .name = name, .contribution = &contribution, .from = .app }},
    }, &rej2);
    defer tables.deinit(gpa);
    const log = strings.find("agent.log") orelse return error.NoLog;
    var ctx = try lcgf.context.Context.init(&Rig.buf, limits);
    Rig.ch = .{};
    var intents: view.Intents = .{};
    const in: lcgf.input.Input = .{ .viewport = .{ 1280, 800 } };
    var out: lcgf.context.Output = undefined;
    for (0..6) |k| { // frames measure the rows they build, then settle on them
        if (k == 2) if (offset) |o| Rig.ch.keep(log, o);
        const m: view.Model = .{ .t = &tables, .s = &strings };
        var f = ctx.begin(&in);
        view.draw(&f, &m, &Rig.ch, &intents);
        out = f.end(.{});
    }
    const built = struct {
        fn at(
            tb: *const ui.UiTables,
            o: *const lcgf.context.Output,
            s: *const ui.Strings,
            k: u32,
        ) bool {
            var b: [32]u8 = undefined;
            const id = std.fmt.bufPrint(&b, "agent.m.{d}", .{k}) catch return false;
            const sym = s.find(id) orelse return false;
            const n = tb.nodes.find(sym) orelse return false;
            return o.tree.find(view.idOf(tb, n)) < o.tree.len;
        }
    };
    return .{
        .ok = out.status.ok(),
        .nodes = out.tree.len,
        .texts = out.texts.len,
        .first = built.at(&tables, &out, &strings, 0),
        .last = built.at(&tables, &out, &strings, MESSAGES - 1),
        .bottom = out.tree.rect(out.tree.find(view.idOf(&tables, tables.nodes.find(log).?))).y1,
    };
}

test "a 400-message transcript opens at its bottom, builds a screenful, scrolls to its top" {
    const top = try show(0);
    try t.expect(top.ok);
    try t.expect(top.first and !top.last);
    try t.expect(top.nodes < limits.nodes / 2);
    try t.expect(top.texts < limits.texts / 2);
    const bottom = try show(null); // as it opens: the newest message
    try t.expect(bottom.ok);
    try t.expect(!bottom.first and bottom.last);
    try t.expect(bottom.nodes < limits.nodes / 2);
    try t.expect(!Rig.ch.full_warned);
    // The log is a viewport: the window does not grow to its rows (which pushed the agent's
    // input box off the bottom).
    try t.expect(top.bottom <= 800);
    try t.expect(bottom.bottom <= 800);
}

/// The chat pane's column (`presenter/chat`): a head, a log taller than the pane, the foot of
/// a running turn and the composer.
const PANE =
    \\node agent.pane panel
    \\  parent dock.bottom
    \\  style chat-pane
    \\node agent.head panel
    \\  parent agent.pane
    \\  style chat-head
    \\node agent.log scroll
    \\  parent agent.pane
    \\  style chat-log
    \\
;
const FOOT =
    \\node agent.foot panel
    \\  parent agent.pane
    \\  style chat-foot
    \\node agent.task.t2 label
    \\  parent agent.foot
    \\  style chat-task
    \\  label "store.install t2"
    \\node agent.task.t1 label
    \\  parent agent.foot
    \\  style chat-task
    \\  label "store.install t1"
    \\node agent.dockwrap panel
    \\  parent agent.pane
    \\  style chat-dock-wrap
    \\node agent.dock panel
    \\  parent agent.dockwrap
    \\  style chat-dock
    \\node agent.box panel
    \\  parent agent.dock
    \\  style chat-box
    \\node agent.bar panel
    \\  parent agent.box
    \\  style chat-bar
    \\
;

test "a log taller than the pane scrolls: the foot and composer keep their height below it" {
    var state: std.ArrayList(u8) = .empty;
    defer state.deinit(gpa);
    try state.appendSlice(gpa, core_tail.TAIL ++ PANE);
    for (0..40) |k| try message(&state, k);
    // A card as an ask draws it: its body's text sits inside the style's pad.
    try state.appendSlice(gpa, "node agent.ask prose\n  parent agent.log\n" ++
        "  style chat-card-body\n  value \"Install it?\"\n" ++ FOOT);
    var strings: ui.Strings = .{};
    defer strings.deinit(gpa);
    var contribution: ui.Contribution = .{};
    defer contribution.deinit(gpa);
    var rej: std.ArrayList(ui.Reject) = .empty;
    defer rej.deinit(gpa);
    try ui.records.parse(gpa, &strings, state.items, &contribution, &rej);
    try t.expectEqual(@as(usize, 0), rej.items.len);
    var rej2: [2]std.ArrayList(ui.Reject) = .{ .empty, .empty };
    defer for (&rej2) |*r| r.deinit(gpa);
    const name = try strings.intern(gpa, "core.state");
    var tables = try ui.composeSets(gpa, &strings, .{
        .base = default_ui.ui ++ "\n" ++ default_ui.keymap,
        .sets = &.{.{ .name = "theme.modern", .body = default_ui.modern, .from = .app }},
        .tail = &.{.{ .name = name, .contribution = &contribution, .from = .app }},
    }, &rej2);
    defer tables.deinit(gpa);
    var ctx = try lcgf.context.Context.init(&Rig.buf, limits);
    Rig.ch = .{};
    var intents: view.Intents = .{};
    const in: lcgf.input.Input = .{ .viewport = .{ 1280, 800 } };
    var out: lcgf.context.Output = undefined;
    for (0..6) |_| {
        const m: view.Model = .{ .t = &tables, .s = &strings };
        var f = ctx.begin(&in);
        view.draw(&f, &m, &Rig.ch, &intents);
        out = f.end(.{});
    }
    const At = struct {
        fn row(o: *const lcgf.context.Output, tb: *const ui.UiTables, s: *const ui.Strings, id: []const u8) u32 {
            return o.tree.find(view.idOf(tb, tb.nodes.find(s.find(id).?).?));
        }
    };
    var r: [7]lcgf.types.Rect = undefined;
    const ids = [_][]const u8{ "pane", "head", "log", "foot", "dockwrap", "task.t1", "bar" };
    for (ids, &r) |id, *o| {
        var b: [32]u8 = undefined;
        const full = try std.fmt.bufPrint(&b, "agent.{s}", .{id});
        o.* = out.tree.rect(At.row(&out, &tables, &strings, full));
    }
    const pane, const head, const log, const foot, const dock, const task, const bar = r;
    try t.expectApproxEqAbs(@as(f32, 48), head.y1 - head.y0, 0.01);
    try t.expect(log.y1 > log.y0);
    try t.expect(task.y1 <= foot.y1); // both tasks inside the foot
    try t.expect(foot.y1 <= dock.y0); // the composer is below it
    try t.expect(bar.y1 < dock.y1); // and holds its own rows
    try t.expectApproxEqAbs(pane.y1, dock.y1, 0.01); // no dead band under it
    const ask = At.row(&out, &tables, &strings, "agent.ask");
    const outer = out.tree.rect(ask);
    const text = out.tree.rect(ask + 1);
    try t.expectApproxEqAbs(outer.x0 + 10, text.x0, 0.01);
    try t.expectApproxEqAbs(outer.y0 + 6, text.y0, 0.01);
}
