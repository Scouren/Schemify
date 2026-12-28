//! The daily startup check's bookkeeping: with `schemify.opt.check_app_updates` on, the window asks
//! once a day at start. The last check of each key is kept in `<state>/update-checks`, one
//! `<unix s> <key>` line each (the newest `CHECKS_MAX`). Pure: file text in, file text out.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// The last-check file inside the state directory.
pub const FILE = "update-checks";
/// How long a check holds, seconds.
const EVERY_S: u64 = 24 * 3600;
/// Most rows the file keeps (the newest).
const CHECKS_MAX = 1024;

/// Whether `key` was not checked in the last `EVERY_S` according to `text`.
pub fn due(text: []const u8, key: []const u8, now: u64) bool {
    assert(std.mem.indexOfScalar(u8, key, '\n') == null);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const sp = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const t = std.fmt.parseInt(u64, line[0..sp], 10) catch continue;
        if (std.mem.eql(u8, line[sp + 1 ..], key) and now -| t < EVERY_S) return false;
    }
    return true;
}

/// `text` with `key` checked at `now`: an earlier row of the key replaced, the oldest rows
/// dropped past `CHECKS_MAX`. In `a`.
pub fn record(a: Allocator, text: []const u8, key: []const u8, now: u64) Allocator.Error![]u8 {
    assert(std.mem.indexOfScalar(u8, key, '\n') == null);
    var rows: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const sp = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        _ = std.fmt.parseInt(u64, line[0..sp], 10) catch continue;
        if (!std.mem.eql(u8, line[sp + 1 ..], key)) try rows.append(a, line);
    }
    var out: std.ArrayList(u8) = .empty;
    const skip = (rows.items.len + 1) -| CHECKS_MAX;
    for (rows.items[skip..]) |r| try out.print(a, "{s}\n", .{r});
    try out.print(a, "{d} {s}\n", .{ now, key });
    assert(std.mem.count(u8, out.items, "\n") <= CHECKS_MAX);
    return out.items;
}

test "a key is checked again a day after its last check; a recheck replaces its row" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(due("", "a", 1000));
    const one = try record(a, "", "a", 1000);
    try std.testing.expect(!due(one, "a", 1000 + EVERY_S - 1));
    try std.testing.expect(due(one, "a", 1000 + EVERY_S));
    try std.testing.expect(due(one, "b", 1000));
    const two = try record(a, one, "a", 5000);
    try std.testing.expectEqualStrings("5000 a\n", two);
    const both = try record(a, two, "b", 6000);
    try std.testing.expectEqualStrings("5000 a\n6000 b\n", both);
    try std.testing.expect(due("junk\nx y\n", "a", 1));
}
