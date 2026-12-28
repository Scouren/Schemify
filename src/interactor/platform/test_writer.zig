//! Writes land in order and a failure is reported once; saves answer by ticket in order with
//! appends; removing a missing file is no failure.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const platform = @import("platform.zig");
const t = @import("test_platform.zig");

const io = testing.io;
const gpa = testing.allocator;

fn owned(s: []const u8) ![]u8 {
    assert(s.len < 1 << 16);
    assert(s.len > 0);
    return gpa.dupe(u8, s);
}

test "writes land in order and failures are reported once" {
    var tmp = t.Tmp.init();
    defer tmp.t.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var map = std.process.Environ.Map.init(gpa);
    defer map.deinit();
    const ctx = t.context(&map);
    var w: platform.Writer = undefined;
    try w.init(&ctx);
    const file = try tmp.join(a, "state");
    for (0..2 * platform.writer.WRITES_MAX) |k| {
        try testing.expectEqual(null, try w.write(file, try std.fmt.allocPrint(gpa, "{d}", .{k})));
    }
    try testing.expectEqual(null, try w.flush());
    try testing.expectEqualStrings("127", (try platform.fs.read(io, a, file)).ok);
    const queued = try w.write(try tmp.join(a, "state/below-a-file"), try owned("x"));
    const flushed = try w.flush();
    try testing.expect((queued == null) != (flushed == null));
    const e = queued orelse flushed.?;
    defer gpa.free(e);
    try testing.expect(std.mem.indexOf(u8, e, "state") != null);
    try testing.expectEqual(null, try w.flush());
    try testing.expectEqual(null, try w.write(file, try owned("after")));
    w.deinit();
    try testing.expectEqualStrings("after", (try platform.fs.read(io, a, file)).ok);
}

test "saves answer by ticket in order with appends" {
    var tmp = t.Tmp.init();
    defer tmp.t.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var map = std.process.Environ.Map.init(gpa);
    defer map.deinit();
    const ctx = t.context(&map);
    var w: platform.Writer = undefined;
    try w.init(&ctx);
    defer w.deinit();
    const file = try tmp.join(a, "cell");
    const journal = try tmp.join(a, "cell.journal");
    try testing.expectEqual(null, try w.append(journal, try owned("a\n")));
    const one = try w.save(file, try owned("one"));
    try testing.expectEqual(null, try w.append(journal, try owned("b\n")));
    const two = try w.save(try tmp.join(a, "cell/below-a-file"), try owned("two"));
    try testing.expect(one != two);
    try testing.expectEqual(2, w.saving);
    try testing.expectEqual(null, try w.flush());
    const first = w.takeSaved().?;
    defer gpa.free(first.bytes);
    try testing.expectEqual(one, first.ticket);
    try testing.expectEqualStrings("one", first.bytes);
    try testing.expectEqual(null, first.err);
    const second = w.takeSaved().?;
    defer gpa.free(second.bytes);
    defer gpa.free(second.err.?);
    try testing.expectEqual(two, second.ticket);
    try testing.expectEqual(null, w.takeSaved());
    try testing.expectEqual(0, w.saving);
    try testing.expectEqualStrings("one", (try platform.fs.read(io, a, file)).ok);
    try testing.expectEqualStrings("a\nb\n", (try platform.fs.read(io, a, journal)).ok);
    try testing.expectEqual(null, try w.remove(journal));
    try testing.expectEqual(null, try w.remove(journal));
    try testing.expectEqual(null, try w.flush());
    try testing.expect(!platform.fs.exists(io, journal));
}
