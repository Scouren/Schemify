//! The tests over the core panes, and the layout golden `tests/fixtures/editor/layout.golden`. Runs
//! from the repository root.

const std = @import("std");
const t = std.testing;
const docks = @import("docks.zig");
const layout = @import("layout_file.zig");
const Docks = docks.Docks;

const CORE: []const docks.Pane = &.{
    .{ .id = "explorer", .title = "Explorer", .dock = .left },
    .{ .id = "search", .title = "Search", .dock = .left },
    .{ .id = "agent", .title = "Agent", .dock = .right },
    .{ .id = "klayout", .title = "KLayout", .dock = .right },
    .{ .id = "account", .title = "Account", .dock = .left },
    .{ .id = "checks", .title = "Checks", .dock = .bottom },
    .{ .id = "results", .title = "Results", .dock = .bottom },
    .{ .id = "layout", .title = "Layout", .dock = .bottom },
};

fn expectSame(a: *const Docks, b: *const Docks) !void {
    for (a.pane, b.pane) |x, y| {
        try t.expectEqual(x == null, y == null);
        if (x) |s| try t.expectEqualStrings(s, y.?);
    }
    try t.expectEqual(a.is_shown, b.is_shown);
    try t.expectEqual(a.moved.items.len, b.moved.items.len);
    for (a.moved.items, b.moved.items) |x, y| {
        try t.expectEqualStrings(x.id, y.id);
        try t.expectEqual(x.dock, y.dock);
    }
}

test "panes open, toggle, move and persist" {
    const gpa = t.allocator;
    var d: Docks = .{};
    defer d.deinit(gpa);
    try t.expectEqual(docks.Dock.left, try d.open(gpa, CORE, "search"));
    try t.expectEqual(docks.Dock.left, try d.open(gpa, CORE, "explorer"));
    try t.expect(!d.isOpen("search")); // one pane per dock
    try t.expect(!try d.toggle(gpa, CORE, "explorer"));
    try t.expectEqual(@as(?[]const u8, null), d.shown(.left));
    try d.toggleDock(gpa, CORE, .left);
    try t.expectEqualStrings("explorer", d.shown(.left).?); // the last pane returns
    try d.toggleDock(gpa, CORE, .bottom);
    try t.expectEqualStrings("checks", d.shown(.bottom).?); // else the first declared
    try d.moveTo(gpa, CORE, "checks", .right);
    try t.expectEqualStrings("checks", d.shown(.right).?);
    try t.expectEqual(@as(?[]const u8, null), d.shown(.bottom));
    try t.expectEqual(@as(?docks.Dock, .right), d.dockOf(CORE, "checks"));
    const text = try layout.text(gpa, &d, .{ 300, null, 180.4 }, &.{.{ .id = "work", .px = 412 }});
    defer gpa.free(text);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var back: Docks = .{};
    defer back.deinit(gpa);
    const sizes = try layout.parse(gpa, arena.allocator(), text, &back);
    try expectSame(&d, &back);
    try t.expectEqual(layout.Sizes{ 300, null, 180 }, sizes);
    const sp = try layout.splits(arena.allocator(), text);
    try t.expectEqual(@as(usize, 1), sp.len);
    try t.expectEqualStrings("work", sp[0].id);
    try t.expectEqual(@as(f32, 412), sp[0].px);
    try d.moveTo(gpa, CORE, "checks", .bottom);
    try t.expectEqual(@as(usize, 0), d.moved.items.len); // moved home is no move
}

test "layouts apply and read back" {
    const gpa = t.allocator;
    var d: Docks = .{};
    defer d.deinit(gpa);
    const lay = [3]?[]const u8{ CORE[1].id, CORE[0].id, null };
    try d.apply(gpa, CORE, lay);
    try t.expectEqualStrings("search", d.shown(.left).?);
    try t.expectEqualStrings("explorer", d.shown(.right).?);
    try t.expectEqual(@as(?[]const u8, null), d.shown(.bottom));
    try d.apply(gpa, CORE, .{ null, null, null }); // zen
    for (std.enums.values(docks.Dock)) |dock| {
        try t.expectEqual(@as(?[]const u8, null), d.shown(dock));
    }
    try t.expectError(error.UnknownPane, d.apply(gpa, CORE, .{ "nope", null, CORE[0].id }));
    try t.expectEqualStrings("explorer", d.shown(.bottom).?); // the other docks still apply
}

test "unknown panes and bad files change nothing" {
    const gpa = t.allocator;
    var d: Docks = .{};
    defer d.deinit(gpa);
    try t.expectError(error.UnknownPane, d.open(gpa, CORE, "nope"));
    try t.expectError(error.UnknownPane, d.moveTo(gpa, CORE, "nope", .left));
    try t.expectError(error.EmptyDock, d.toggleDock(gpa, &.{}, .left));
    const empty: Docks = .{};
    try expectSame(&empty, &d);
}

test "layout.records matches the golden (layout.golden)" {
    const gpa = t.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();
    const golden_path = "tests/fixtures/editor/layout.golden";
    const golden = try cwd.readFileAlloc(t.io, golden_path, ar, .limited(1 << 20));
    var out: std.Io.Writer.Allocating = .init(ar);
    for ([_][]const u8{ "bad", "garbage", "good", "repeats", "splits" }) |name| {
        const path = try std.fmt.allocPrint(ar, "tests/fixtures/editor/layout/{s}", .{name});
        const bytes = try cwd.readFileAlloc(t.io, path, ar, .limited(1 << 20));
        var d: Docks = .{};
        defer d.deinit(gpa);
        const sizes = try layout.parse(gpa, ar, bytes, &d);
        const text = try layout.text(gpa, &d, sizes, try layout.splits(ar, bytes));
        defer gpa.free(text);
        try out.writer.print("== {s}\n{s}", .{ name, text });
    }
    try t.expectEqualStrings(golden, out.written());
}

test "a divider's line changes alone: the rest of layout.records stays" {
    const gpa = t.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const old = "schemify 1 config\n\nset dock.left explorer\nset dock.left.shown 1\n" ++
        "set dock.left.size 380\nset dock.bottom.size 160\nset pane.packages right\n";
    const one = try layout.withSplit(gpa, a, old, "explorer.split", 310);
    defer gpa.free(one);
    try t.expectEqualStrings(old ++ "set split.explorer.split 310\n", one);
    const two = try layout.withSplit(gpa, a, one, "dock.left.split", 300.5);
    defer gpa.free(two);
    const got = try layout.splits(a, two);
    try t.expectEqual(@as(usize, 2), got.len);
    try t.expectEqual(@as(f32, 300.5), got[0].px);
    const back = try layout.withSplit(gpa, a, one, "explorer.split", 0); // its own size again
    defer gpa.free(back);
    try t.expectEqualStrings(old, back);
}

test "palette entries and ranks match the golden over the default UI (palette.golden)" {
    const gpa = t.allocator;
    const ui = @import("../ui/ui.zig");
    const palette = @import("palette.zig");
    const cwd = std.Io.Dir.cwd();
    const lim: std.Io.Limit = .limited(1 << 24);
    const a = try cwd.readFileAlloc(t.io, "builtin/default-ui/ui.records", gpa, lim);
    defer gpa.free(a);
    const keys = "builtin/default-ui/keymap.records";
    const b = try cwd.readFileAlloc(t.io, keys, gpa, lim);
    defer gpa.free(b);
    const src = try std.mem.concat(gpa, u8, &.{ a, b });
    defer gpa.free(src);
    var s: ui.Strings = .{};
    defer s.deinit(gpa);
    var base: ui.Contribution = .{};
    defer base.deinit(gpa);
    var rej: std.ArrayList(ui.Reject) = .empty;
    defer rej.deinit(gpa);
    try ui.records.parse(gpa, &s, src, &base, &rej);
    var tables = try ui.compose(gpa, &s, &base, &.{}, false);
    defer tables.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const extra = [_][2][]const u8{
        .{ "git.diff", "Git: diff" },            .{ "Hello", "" },
        .{ "view.layout.wide", "Layout: wide" }, .{ "file.save", "dup of a menu row" },
        .{ "core.agent.approve", "never" },
    };
    const list = try palette.entries(arena.allocator(), &tables, &s, &extra);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    try w.print("entries {d}\n", .{list.len});
    for (list, 0..) |x, i| try w.print("{d}\t{s}\t{s}\t{s}\n", .{ i, x.name, x.title, x.key });
    const golden = try cwd.readFileAlloc(t.io, "tests/fixtures/editor/palette.golden", gpa, lim);
    defer gpa.free(golden);
    // The queries and recent lists are the golden's `== <query>\t<recent,…>` lines.
    var lines = std.mem.splitScalar(u8, golden, '\n');
    var ranked: std.ArrayList(u32) = .empty;
    defer ranked.deinit(gpa);
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "== ")) continue;
        const tab = std.mem.indexOfScalar(u8, line, '\t').?;
        var recent: std.ArrayList([]const u8) = .empty;
        defer recent.deinit(gpa);
        var it = std.mem.tokenizeScalar(u8, line[tab + 1 ..], ',');
        while (it.next()) |r| try recent.append(gpa, r);
        ranked.clearRetainingCapacity();
        try palette.rank(gpa, &ranked, list, line[3..tab], recent.items);
        try w.print("{s}\n", .{line});
        for (ranked.items) |i| try w.print("{d}\n", .{i});
    }
    if (t.environ.getPosix("SCHEMIFY_BLESS") != null) { // rewrites the golden from the records
        const path = "tests/fixtures/editor/palette.golden";
        return cwd.writeFile(t.io, .{ .sub_path = path, .data = out.written() });
    }
    try t.expectEqualStrings(golden, out.written());
}
