//! A windowed scroll pane (`ui.WINDOWED`) builds the rows its offset shows, not its rows: a
//! list of 20,000 builds the same frame as one of 200, and scrolling moves the window. (The
//! record tables hold 65,534 nodes, so a list in them tops out near there.)

const std = @import("std");
const t = std.testing;
const lcgf = @import("lcgf");
const ui = @import("../../../entity/ui/ui.zig");
const default_ui = @import("default_ui");
const view = @import("../ui.zig");
const core_tail = @import("core_tail.zig");

const gpa = t.allocator;
const limits: lcgf.context.Limits = .{ .nodes = 4096, .texts = 1024, .customs = 8 };

const Rig = struct {
    var buf: [lcgf.context.Context.requiredBytes(limits)]u8 align(lcgf.mem.column_align) = undefined;
};

/// A frame of the default UI with `rows` checks listed, the list scrolled to `offset` px; the
/// frame's tree length, and whether rows `first` and `last` were built.
const Shown = struct { nodes: u32, first: bool, last: bool };

fn show(rows: u32, offset: f32, first: u32, last: u32) !Shown {
    var state: std.ArrayList(u8) = .empty;
    defer state.deinit(gpa);
    try state.appendSlice(gpa, core_tail.TAIL);
    try state.appendSlice(gpa, "node checks.list scroll\n  parent dock.bottom\n  style bottom-list\n");
    for (0..rows) |i| try state.print(gpa, "node checks.row.{d} button\n  parent checks.list\n" ++
        "  label \"row {d}\"\n  style check-error\n", .{ i, i });
    var strings: ui.Strings = .{};
    defer strings.deinit(gpa);
    var contribution: ui.Contribution = .{};
    defer contribution.deinit(gpa);
    var rej: std.ArrayList(ui.Reject) = .empty;
    defer rej.deinit(gpa);
    try ui.records.parse(gpa, &strings, state.items, &contribution, &rej);
    var rej2: [2]std.ArrayList(ui.Reject) = .{ .empty, .empty };
    defer for (&rej2) |*r| r.deinit(gpa);
    const name = try strings.intern(gpa, "core.state");
    var tables = try ui.composeSets(gpa, &strings, .{
        .base = default_ui.ui ++ "\n" ++ default_ui.keymap,
        .sets = &.{.{ .name = "theme.modern", .body = default_ui.modern, .from = .app }},
        .tail = &.{.{ .name = name, .contribution = &contribution, .from = .app }},
    }, &rej2);
    defer tables.deinit(gpa);
    const list = strings.find("checks.list") orelse return error.NoList;
    var ctx = try lcgf.context.Context.init(&Rig.buf, limits);
    var ch: view.Chrome = .{};
    ch.keep(list, offset);
    var intents: view.Intents = .{};
    const in: lcgf.input.Input = .{ .viewport = .{ 1280, 800 } };
    var out: lcgf.context.Output = undefined;
    for (0..3) |_| { // the second frame measures the pane, the third settles on it
        const m: view.Model = .{ .t = &tables, .s = &strings };
        var f = ctx.begin(&in);
        view.draw(&f, &m, &ch, &intents);
        out = f.end(.{});
        try t.expect(out.status.ok());
    }
    const built = struct {
        fn at(tb: *const ui.UiTables, o: *const lcgf.context.Output, s: *const ui.Strings, k: u32) bool {
            var b: [32]u8 = undefined;
            const id = std.fmt.bufPrint(&b, "checks.row.{d}", .{k}) catch return false;
            const sym = s.find(id) orelse return false;
            const n = tb.nodes.find(sym) orelse return false;
            return o.tree.find(view.idOf(tb, n)) < o.tree.len;
        }
    };
    return .{
        .nodes = out.tree.len,
        .first = built.at(&tables, &out, &strings, first),
        .last = built.at(&tables, &out, &strings, last),
    };
}

test "20,000 rows build the frame 200 rows do" {
    const small = try show(200, 0, 0, 199);
    const big = try show(20_000, 0, 0, 19_999);
    try t.expect(small.first and big.first);
    try t.expect(!small.last and !big.last); // past the window
    try t.expectEqual(small.nodes, big.nodes);
    try t.expect(big.nodes < 600); // the UI and a screenful of rows
}

test "scrolling moves the window" {
    const at = try show(20_000, 5000, 0, 263); // 5000 px at 19 px a row: row 263
    try t.expect(!at.first);
    try t.expect(at.last);
}

/// Height of the `results.jobs` pane (a windowed scroll inside the `results.list` scroll) with
/// `jobs` rows above `log` rows of a job's log, as the Results pane builds them.
fn jobsHeight(jobs: u32, log: u32) !f32 {
    var state: std.ArrayList(u8) = .empty;
    defer state.deinit(gpa);
    try state.appendSlice(gpa, core_tail.TAIL);
    try state.appendSlice(gpa, "node results.list scroll\n  parent dock.bottom\n" ++
        "  style bottom-list\nnode results.jobs scroll\n  parent results.list\n" ++
        "  style bottom-list\n");
    for (0..jobs) |i| try state.print(gpa, "node results.row.{d} button\n  parent results.jobs\n" ++
        "  label \"job {d}\"\n", .{ i, i });
    for (0..log) |i| try state.print(gpa, "node results.log.{d} button\n  parent results.list\n" ++
        "  label \"log line {d}\"\n", .{ i, i });
    var strings: ui.Strings = .{};
    defer strings.deinit(gpa);
    var contribution: ui.Contribution = .{};
    defer contribution.deinit(gpa);
    var rej: std.ArrayList(ui.Reject) = .empty;
    defer rej.deinit(gpa);
    try ui.records.parse(gpa, &strings, state.items, &contribution, &rej);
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
    var ch: view.Chrome = .{};
    var intents: view.Intents = .{};
    const in: lcgf.input.Input = .{ .viewport = .{ 1280, 800 } };
    var out: lcgf.context.Output = undefined;
    for (0..3) |_| {
        const m: view.Model = .{ .t = &tables, .s = &strings };
        var f = ctx.begin(&in);
        view.draw(&f, &m, &ch, &intents);
        out = f.end(.{});
        try t.expect(out.status.ok());
    }
    const n = tables.nodes.find(strings.find("results.jobs").?).?;
    const k = out.tree.find(view.idOf(&tables, n));
    try t.expect(k < out.tree.len);
    return out.tree.c.rect[3][k] - out.tree.c.rect[1][k];
}

test "a job list keeps its rows above a long log in the same scroll pane" {
    // A short log leaves the three jobs their rows; a long one used to squeeze the job pane,
    // the only shrinkable child of the list, to nothing (Results showed no rows after a run).
    const short = try jobsHeight(3, 3);
    const long = try jobsHeight(3, 200);
    try t.expect(short >= 3 * 15);
    try t.expect(long >= 3 * 15);
}

test "a table wider than its pane goes sideways, its header and its rows together" {
    const src = "node w window\n  style w\nnode results.list scroll\n  parent w\n" ++
        "  style pane\nnode head panel\n  parent results.list\n  style line\n" ++
        "node results.jobs scroll\n  parent results.list\n  style jobs\n" ++
        "node row panel\n  parent results.jobs\n  style line\n" ++
        "node head.a label\n  parent head\n  label a\n  style cell\n" ++
        "node head.b label\n  parent head\n  label b\n  style cell\n" ++
        "node row.a label\n  parent row\n  label 1\n  style cell\n" ++
        "node row.b label\n  parent row\n  label 2\n  style cell\n" ++
        "style w\n  dir column\nstyle pane\n  dir column\n  grow 1\nstyle jobs\n  height 60\n" ++
        "style line\n  dir row\n  height 20\nstyle cell\n  width 200\n";
    var strings: ui.Strings = .{};
    defer strings.deinit(gpa);
    var c: ui.Contribution = .{};
    defer c.deinit(gpa);
    var rej: std.ArrayList(ui.Reject) = .empty;
    defer rej.deinit(gpa);
    try ui.records.parse(gpa, &strings, src, &c, &rej);
    try t.expectEqual(@as(usize, 0), rej.items.len);
    var tables = try ui.compose(gpa, &strings, &c, &.{}, false);
    defer tables.deinit(gpa);
    var ctx = try lcgf.context.Context.init(&Rig.buf, limits);
    var ch: view.Chrome = .{};
    var out: lcgf.context.Output = undefined;
    for (0..8) |k| {
        const turned: f32 = if (k == 4) -20 else 0; // far past the end
        const in: lcgf.input.Input = .{
            .viewport = .{ 300, 200 },
            .pointer = .{ 50, 30 },
            .wheel = .{ turned, 0 },
        };
        const m: view.Model = .{ .t = &tables, .s = &strings };
        var intents: view.Intents = .{};
        var f = ctx.begin(&in);
        view.draw(&f, &m, &ch, &intents);
        out = f.end(.{});
    }
    // 400 px of cells in 300: the last column ends at the pane's edge, in both.
    for ([_][]const u8{ "head.b", "row.b" }) |name| {
        const i = tables.nodes.find(strings.find(name).?).?;
        const r = out.tree.rect(out.tree.find(view.idOf(&tables, i)));
        try t.expectApproxEqAbs(@as(f32, 300), r.x1, 1);
        try t.expectApproxEqAbs(@as(f32, 200), r.x1 - r.x0, 1);
    }
}

/// A chat input's box (`text_area`, style `chat-input`) and the width of the pane around it.
const Box = struct { w: f32, h: f32, room: f32 };

/// The box of a chat input holding `lines` lines of `line`.
fn inputBox(lines: u32, line: []const u8) !Box {
    var state: std.ArrayList(u8) = .empty;
    defer state.deinit(gpa);
    try state.appendSlice(gpa, core_tail.TAIL);
    // In a pane as wide as the agent dock: the input is as wide as its pane.
    try state.appendSlice(gpa, "style narrow\n  dir column\n  width 374\n" ++
        "node narrow panel\n  parent dock.bottom\n  style narrow\n" ++
        "node agent.input text_area\n  parent narrow\n" ++
        "  style chat-input\n  value \"");
    for (0..lines) |k| try state.print(gpa, "{s}{s}", .{ if (k > 0) "\\n" else "", line });
    try state.appendSlice(gpa, "\"\n");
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
    var ch: view.Chrome = .{};
    var intents: view.Intents = .{};
    const in: lcgf.input.Input = .{ .viewport = .{ 1280, 800 } };
    var out: lcgf.context.Output = undefined;
    for (0..3) |_| {
        const m: view.Model = .{ .t = &tables, .s = &strings };
        var f = ctx.begin(&in);
        view.draw(&f, &m, &ch, &intents);
        out = f.end(.{});
        try t.expect(out.status.ok());
    }
    const n = tables.nodes.find(strings.find("agent.input").?).?;
    const k = out.tree.find(view.idOf(&tables, n));
    try t.expect(k < out.tree.len);
    const r = out.tree.c.rect;
    const up = out.tree.c.parent[k];
    return .{ .w = r[2][k] - r[0][k], .h = r[3][k] - r[1][k], .room = r[2][up] - r[0][up] };
}

test "a chat input grows with its lines, then stops at its cap and scrolls" {
    const one = (try inputBox(1, "line")).h;
    const five = (try inputBox(5, "line")).h;
    const eight = (try inputBox(view.AREA_ROWS, "line")).h;
    const fifty = (try inputBox(50, "line")).h;
    try t.expect(one > 0);
    try t.expect(five > 4 * one / 2); // five lines: well past one line's box
    try t.expect(eight > five);
    try t.expectEqual(eight, fifty); // capped at AREA_ROWS lines
}

test "a chat input wraps a 300-character line at its width, a long word too" {
    var long: [300]u8 = @splat('x');
    const word = try inputBox(1, &long);
    for (long[4..], 4..) |*c, k| if (k % 5 == 4) {
        c.* = ' ';
    };
    const words = try inputBox(1, &long);
    const one = try inputBox(1, "x");
    for ([_]Box{ words, word }) |b| {
        try t.expectEqual(one.w, b.w); // the box keeps its width: the text wraps, not widens it
        try t.expect(b.w <= b.room); // and stays inside its pane
        try t.expect(b.h > 3 * one.h); // several rows
    }
}

/// The list of `culled`'s test: panels of 1 to 3 lines, some with a field, in a scroll pane.
fn unevenList(a: std.mem.Allocator, n: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "style row\n  dir column\n  pad-y 3\nstyle list\n  dir column\n" ++
        "  gap 5\n  pad 8\n  pad-y 7\n  grow 1\nnode w window\nnode list scroll\n  parent w\n  style list\n");
    for (0..n) |i| {
        try out.print(a, "node r{d} panel\n  parent list\n  style row\n", .{i});
        for (0..1 + i % 3) |k| try out.print(a, "node r{d}.l{d} label\n  parent r{d}\n  label x\n", .{ i, k, i });
        if (i % 7 == 0) try out.print(a, "node r{d}.f text_input\n  parent r{d}\n  value v\n", .{ i, i });
    }
    return out.items;
}

test "a scroll pane builds the rows it shows, laid out as if it built every one" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var strings: ui.Strings = .{};
    defer strings.deinit(t.allocator);
    var c: ui.Contribution = .{};
    defer c.deinit(t.allocator);
    var rej: std.ArrayList(ui.Reject) = .empty;
    defer rej.deinit(t.allocator);
    try ui.records.parse(t.allocator, &strings, try unevenList(a, 120), &c, &rej);
    var tables = try ui.compose(t.allocator, &strings, &c, &.{}, false);
    defer tables.deinit(t.allocator);
    const m: view.Model = .{ .t = &tables, .s = &strings };
    const list = strings.find("list").?;
    var ch: [2]view.Chrome = .{ .{}, .{} };
    var ctx: [2]lcgf.context.Context = undefined;
    for (&ctx) |*x| {
        const bytes = try a.alignedAlloc(u8, .fromByteUnits(lcgf.mem.column_align), lcgf.context.Context.requiredBytes(limits));
        x.* = try .init(bytes, limits);
    }
    const in: lcgf.input.Input = .{ .viewport = .{ 400, 300 } };
    var intents: view.Intents = .{};
    var out: [2]lcgf.context.Output = undefined;
    // Steps and jumps: the wheel, the scroll bar dragged to the end and back, past the end.
    const at = [_]f32{ 0, 0, 40, 80, 700, 703, 3000, 10, 1e6, 1e6, 0 };
    for (at, 0..) |off, k| {
        for (&ch, &ctx, &out, 0..) |*h, *x, *o, side| {
            h.keep(list, off);
            for (0..2) |n| {
                h.fresh = side == 0 or (k == 0 and n == 0); // side 1 culls after its first frame
                var f = x.begin(&in);
                view.draw(&f, &m, h, &intents);
                o.* = f.end(.{});
                try t.expect(o.status.ok());
            }
        }
        try t.expectEqual(ch[0].kept(list, -1), ch[1].kept(list, -1));
        try t.expect(out[1].tree.len < out[0].tree.len / 2);
        for (0..120) |i| { // every row has its place, and what shows has its content
            var b: [16]u8 = undefined;
            const name = try std.fmt.bufPrint(&b, "r{d}", .{i});
            const id = view.idOf(&tables, tables.nodes.find(strings.find(name).?).?);
            const full = out[0].tree.rect(out[0].tree.find(id));
            const cull = out[1].tree.rect(out[1].tree.find(id));
            try t.expectEqual(full.y0, cull.y0);
            try t.expectEqual(full.y1, cull.y1);
            if (full.y1 < 0 or full.y0 > 300) continue;
            const label = view.idOf(&tables, tables.nodes.find(strings.find(name).?).? + 1);
            try t.expect(out[1].tree.find(label) < out[1].tree.len);
        }
    }
    // The row with the keyboard is built wherever it is.
    const field_sym = strings.find("r112.f").?;
    ch[1].keep(list, 0);
    for (0..2) |_| {
        ch[1].focus = field_sym; // a draw gives it back: the toolkit's keyboard is elsewhere
        var f = ctx[1].begin(&in);
        view.draw(&f, &m, &ch[1], &intents);
        out[1] = f.end(.{});
    }
    const field = view.idOf(&tables, tables.nodes.find(field_sym).?);
    try t.expect(out[1].tree.find(field) < out[1].tree.len);
}
