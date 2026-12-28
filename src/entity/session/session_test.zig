//! Session tests: the `most_recent_first_without_duplicates_capped`, the recent golden, and the tab
//! rules of (its integration tests drive them through the frame). Runs from the repository root.

const std = @import("std");
const assert = std.debug.assert;
const t = std.testing;
const session = @import("session.zig");
const selection = @import("../selection/selection.zig");
const Tabs = session.Tabs;
const Recent = session.Recent;
const DocHandle = @import("../doc/doc.zig").open.DocHandle;

fn h(i: u32) DocHandle {
    return .{ .index = i, .generation = 1 };
}

test "most recent first without duplicates, capped" {
    const gpa = t.allocator;
    var r: Recent = .{};
    defer r.deinit(gpa);
    var buf: [32]u8 = undefined;
    for (0..12) |i| try r.push(gpa, try std.fmt.bufPrint(&buf, "/p/{d}.shcomp", .{i}));
    try r.push(gpa, "/p/5.shcomp");
    try t.expectEqual(@as(usize, session.recent.RECENT_MAX), r.paths.items.len);
    try t.expectEqualStrings("/p/5.shcomp", r.paths.items[0]);
    try t.expectEqualStrings("/p/11.shcomp", r.paths.items[1]);
    var fives: usize = 0;
    for (r.paths.items) |p| fives += @intFromBool(std.mem.endsWith(u8, p, "5.shcomp"));
    try t.expectEqual(@as(usize, 1), fives);
}

test "recent text and load match the golden (recent.golden)" {
    const gpa = t.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();
    const golden_path = "tests/fixtures/editor/recent.golden";
    const golden = try cwd.readFileAlloc(t.io, golden_path, ar, .limited(1 << 20));
    var out: std.Io.Writer.Allocating = .init(ar);
    var r: Recent = .{};
    defer r.deinit(gpa);
    var buf: [32]u8 = undefined;
    for (0..12) |i| try r.push(gpa, try std.fmt.bufPrint(&buf, "/p/{d}.shcomp", .{i}));
    try r.push(gpa, "/p/5.shcomp");
    try r.push(gpa, "/home/a b/\"q\".shcomp");
    const text = try r.text(gpa);
    defer gpa.free(text);
    try out.writer.print("== text\n{s}", .{text});
    for ([_][]const u8{ "good", "bad", "missing", "mixed" }) |dir| {
        const path = try std.fmt.allocPrint(ar, "tests/fixtures/editor/recent/{s}/recent", .{dir});
        const bytes = cwd.readFileAlloc(t.io, path, ar, .limited(1 << 20)) catch "";
        try r.load(gpa, ar, bytes);
        try out.writer.print("== load {s}\n", .{dir});
        for (r.paths.items) |p| try out.writer.print("{s}\n", .{p});
    }
    try t.expectEqualStrings(golden, out.written());
}

test "tabs: open, reuse, cap, text tabs, close" {
    const gpa = t.allocator;
    var sel: selection.Selection = .{};
    defer sel.deinit(gpa);
    var tabs: Tabs = .{};
    defer tabs.deinit(gpa);
    try tabs.openTab(gpa, &sel, h(1), .schematic, true);
    try tabs.openTab(gpa, &sel, h(2), .symbol, false);
    try t.expectEqual(@as(u8, 1), tabs.active);
    try tabs.openTab(gpa, &sel, h(1), .schematic, false); // the open tab is activated
    try t.expectEqual(@as(usize, 2), tabs.tabs.items.len);
    try t.expectEqual(@as(u8, 0), tabs.active);
    try t.expect(tabs.area().?.half(.docs) != null);
    for (2..session.tabs.TABS_MAX) |i| {
        try tabs.openTab(gpa, &sel, h(@intCast(i + 1)), .schematic, false);
    }
    try tabs.openTab(gpa, &sel, h(999), .schematic, false);
    try t.expectEqualStrings("at most 64 tabs", tabs.status.items);
    for (0..session.tabs.TABS_MAX - 1) |_| try t.expect(!tabs.closeActive(gpa));
    try tabs.openTextTab(gpa, &sel, .{
        .title = try gpa.dupe(u8, "a"),
        .path = try gpa.dupe(u8, "/x.txt"),
        .body = try gpa.dupe(u8, "one"),
    });
    try t.expectEqual(@as(usize, 2), tabs.tabs.items.len);
    try tabs.openTextTab(gpa, &sel, .{
        .title = try gpa.dupe(u8, "b"),
        .path = try gpa.dupe(u8, "/x.txt"),
        .body = try gpa.dupe(u8, "two"),
    });
    try t.expectEqual(@as(usize, 2), tabs.tabs.items.len); // same path: replaced
    try t.expectEqualStrings("two", tabs.textView().?.body);
    try t.expect(!tabs.closeActive(gpa));
    try t.expect(tabs.closeActive(gpa)); // none left: the caller creates one
    try t.expectEqual(@as(?u16, null), tabs.slot());
}

test "tabs: hierarchy, selection drop, status cut" {
    const gpa = t.allocator;
    var sel: selection.Selection = .{};
    defer sel.deinit(gpa);
    var tabs: Tabs = .{};
    defer tabs.deinit(gpa);
    try t.expectError(error.NoTab, tabs.pushLevel(gpa, &sel, h(1), .schematic, "x1"));
    try tabs.openTab(gpa, &sel, h(1), .schematic, false);
    try tabs.pushLevel(gpa, &sel, h(2), .schematic, "x1");
    try tabs.pushLevel(gpa, &sel, h(3), .symbol, "x2");
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try tabs.hierPath(&w);
    try t.expectEqualStrings(".x1.x2.", w.buffered());
    const key: selection.ObjKey = .init(.instances, 1);
    _ = try sel.select(gpa, tabs.slot().?, &.{key});
    try t.expect(tabs.show(&sel, h(4), .schematic, true));
    try t.expect(!tabs.show(&sel, h(4), .schematic, true));
    try t.expect(tabs.popLevel(gpa));
    try t.expect(tabs.popLevel(gpa));
    try t.expect(!tabs.popLevel(gpa));
    for (1..session.tabs.DEPTH_MAX) |_| try tabs.pushLevel(gpa, &sel, h(5), .schematic, "x");
    try t.expectError(error.TooDeep, tabs.pushLevel(gpa, &sel, h(5), .schematic, "x"));
    const long = try gpa.alloc(u8, session.tabs.STATUS_MAX + 10);
    defer gpa.free(long);
    @memset(long, 'a');
    @memcpy(long[session.tabs.STATUS_MAX - 1 ..][0..2], "é");
    try tabs.say(gpa, long);
    try t.expectEqual(@as(usize, session.tabs.STATUS_MAX - 1), tabs.status.items.len);
    const taken = try tabs.takeStatus(gpa);
    defer gpa.free(taken);
    try t.expectEqual(@as(usize, 0), tabs.status.items.len);
}

test "tabs: levelsOf is each tab's own stack, top first" {
    const gpa = t.allocator;
    var sel: selection.Selection = .{};
    defer sel.deinit(gpa);
    var tabs: Tabs = .{};
    defer tabs.deinit(gpa);
    try tabs.openTab(gpa, &sel, h(1), .schematic, false);
    try tabs.openTab(gpa, &sel, h(2), .schematic, false);
    try tabs.pushLevel(gpa, &sel, h(3), .schematic, "x1");
    const first = tabs.levelsOf(tabs.tabs.items[0]);
    try t.expectEqual(@as(usize, 1), first.len);
    try t.expect(first[0].doc.eql(h(1)));
    const second = tabs.levelsOf(tabs.tabs.items[1]);
    try t.expectEqual(@as(usize, 2), second.len);
    try t.expect(second[0].doc.eql(h(2)));
    try t.expect(second[1].doc.eql(h(3)));
}

test "docs rows and session bookkeeping" {
    const gpa = t.allocator;
    var s = try session.Session.init(gpa, "/proj", &.{ "/proj/cells", null });
    defer s.deinit(gpa);
    try t.expectEqualStrings("/proj/cells", s.cellRoot());
    try t.expectEqual(@as(?[]const u8, null), s.libDir(1));
    try s.docs.add(gpa, h(7), "/proj/cells/amp.shcomp", "/proj/.schemify/j/amp");
    try t.expectEqualStrings("amp.shcomp", s.docs.name(h(7)));
    try t.expectEqualStrings("?", s.docs.name(h(8)));
    s.docs.bump(h(7));
    try t.expectEqual(@as(u32, 1), s.docs.epochOf(h(7)));
    try s.offerRecovery(gpa, h(7), 3);
    try t.expectEqual(@as(u32, 3), s.takeOffer(h(7)).?.records);
    try t.expectEqual(@as(?session.Offer, null), s.takeOffer(h(7)));
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("untitled1.shcomp", s.nextUntitled(&buf, "shcomp").?);
}
