//! Crash reports on disk: 25 reports keep the newest 20 (`1005.txt` first), a taken name
//! moves to the next millisecond, the notice names the newest and is told once. Plus a report text
//! saved and read back whole.

const std = @import("std");
const testing = std.testing;
const crash = @import("crash.zig");

const io = testing.io;
const gpa = testing.allocator;

test "reports are capped and the notice is told once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const reports = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/crashes", .{tmp.sub_path});
    var last: []const u8 = "";
    for (0..crash.REPORTS_MAX + 5) |ms| {
        last = (try crash.save(io, a, reports, 1000 + ms, "r\n")).ok;
    }
    var d = try std.Io.Dir.cwd().openDir(io, reports, .{ .iterate = true });
    defer d.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (std.mem.endsWith(u8, e.name, ".txt")) try names.append(a, try a.dupe(u8, e.name));
    }
    std.mem.sortUnstable([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    try testing.expectEqual(crash.REPORTS_MAX, names.items.len);
    try testing.expectEqualStrings("1005.txt", names.items[0]);
    const again = (try crash.save(io, a, reports, 1024, "r\n")).ok;
    try testing.expect(std.mem.endsWith(u8, again, "1025.txt"));
    try testing.expect(!std.mem.eql(u8, again, last));
    try testing.expectEqualStrings(again, (try crash.takeNotice(io, a, reports)).?);
    try testing.expectEqual(null, try crash.takeNotice(io, a, reports));
    const body = try std.Io.Dir.cwd().readFileAlloc(io, again, a, .limited(64));
    try testing.expectEqualStrings("r\n", body);
}

test "every name taken is no free report name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/c", .{tmp.sub_path});
    for (0..crash.NAMES_MAX) |_| _ = (try crash.save(io, a, dir, 7, "x")).ok;
    try testing.expectEqualStrings("no free report name", (try crash.save(io, a, dir, 7, "x")).err);
}
