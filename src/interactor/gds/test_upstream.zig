//! Real streams: rich.gds round-trips byte for byte; the 21 errors.txt cases give the
//! text; the calendar matches chrono's (one FNV-1a hash of its verdicts); Unix seconds land on the
//! right day; record-type bytes decode exhaustively; an empty string is "".

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const gds = @import("gds.zig");
const u = @import("test_util.zig");

test "every element kind round-trips byte for byte" {
    const rich = try u.fixture("rich.gds");
    defer testing.allocator.free(rich);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var lib: gds.Library = .{};
    var diag: gds.Diag = .none;
    try gds.read(arena.allocator(), rich, &lib, &diag);
    try testing.expectEqual(2, lib.structs.len);
    try testing.expectEqual(5, lib.structs.items(.elem_len)[0]); // boundary path text node box
    try testing.expectEqual(3, lib.structs.items(.elem_len)[1]); // sref aref text
    const kinds = lib.elems.items(.kind);
    try testing.expectEqualSlices(gds.Kind, &.{
        .boundary, .path, .text, .node, .box, .sref, .aref, .text,
    }, kinds);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try gds.write(&lib, &out.writer, &diag);
    try testing.expectEqualSlices(u8, rich, out.written());
}

fn errorsCase(_: void, name: []const u8, w: *std.Io.Writer) !void {
    var buf: [64]u8 = undefined;
    const bytes = try u.fixture(try std.fmt.bufPrint(&buf, "{s}.gds", .{name}));
    defer testing.allocator.free(bytes);
    var diag: gds.Diag = .none;
    const out = u.roundTrip(bytes, &diag) catch |e| switch (e) {
        error.OutOfMemory, error.WriteFailed => return e,
        else => return gds.formatError(&diag, w),
    };
    defer testing.allocator.free(out);
    try w.print("ok {d}", .{out.len});
}

test "each case reads as upstream read it" {
    try testing.expectEqual(21, try u.checkLines("errors.txt", {}, errorsCase));
}

test "the calendar matches chrono" {
    var h: u64 = 0xcbf2_9ce4_8422_2325;
    var y: i16 = -1000;
    while (y <= 3000) : (y += 1) {
        for (0..14) |m| for (0..33) |d| {
            h ^= @intFromBool(gds.DateTime.init(y, @intCast(m), @intCast(d), 0, 0, 0) != null);
            h *%= 0x100_0000_01b3;
        };
    }
    for (0..26) |hh| for (0..62) |mm| for (0..62) |ss| {
        const ok = gds.DateTime.init(2000, 1, 1, @intCast(hh), @intCast(mm), @intCast(ss));
        h ^= @intFromBool(ok != null);
        h *%= 0x100_0000_01b3;
    };
    try testing.expectEqual(0xec36_45bf_6b38_de88, h);
}

fn at(y: i16, mo: u8, d: u8, h: u8, mi: u8, s: u8) gds.DateTime {
    return gds.DateTime.init(y, mo, d, h, mi, s).?;
}

test "unix seconds land on the right day" {
    const from = gds.DateTime.fromUnixSeconds;
    try testing.expectEqual(at(1970, 1, 1, 0, 0, 0), from(0));
    try testing.expectEqual(at(1969, 12, 31, 23, 59, 59), from(-1));
    try testing.expectEqual(at(2000, 2, 29, 0, 0, 0), from(951_782_400));
    try testing.expectEqual(at(2099, 12, 31, 23, 59, 59), from(4_102_444_799));
    var ymd: struct { i16, u8, u8 } = .{ 1600, 1, 1 };
    var day: i64 = -135_140; // 1600-01-01
    while (day <= 157_000) : (day += 1) {
        const want = at(ymd[0], ymd[1], ymd[2], 12, 34, 56);
        try testing.expectEqual(want, from(day * 86_400 + 45_296));
        if (gds.DateTime.init(ymd[0], ymd[1], ymd[2] + 1, 0, 0, 0) != null) {
            ymd[2] += 1;
        } else if (ymd[1] < 12) {
            ymd = .{ ymd[0], ymd[1] + 1, 1 };
        } else {
            ymd = .{ ymd[0] + 1, 1, 1 };
        }
    }
    try testing.expectEqual(2399, ymd[0]);
}

test "record type bytes decode exhaustively" {
    for (0..256) |b| {
        if (gds.RecordType.fromByte(@intCast(b))) |t| {
            try testing.expectEqual(b, @backingInt(t));
        } else try testing.expect(b >= 60);
    }
    try testing.expectEqual(.lib_secur, gds.RecordType.fromByte(59).?);
}

test "an empty string record is not a crash" {
    const rich = try u.fixture("rich.gds");
    defer testing.allocator.free(rich);
    const at_ = 6 + 28; // LIBNAME "rich", the third record
    try testing.expectEqualSlices(u8, &.{ 0x02, 0x06 }, rich[at_ + 2 .. at_ + 4]);
    const bytes = try std.mem.concat(testing.allocator, u8, &.{
        rich[0..at_], &.{ 0x00, 0x04, 0x02, 0x06 }, rich[at_ + 8 ..],
    });
    defer testing.allocator.free(bytes);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var lib: gds.Library = .{};
    var diag: gds.Diag = .none;
    try gds.read(arena.allocator(), bytes, &lib, &diag);
    try testing.expectEqualStrings("", lib.str(lib.name));
}
