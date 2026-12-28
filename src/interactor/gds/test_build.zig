//! A library built through the `add*` rows and written: the bytes, and the refusal of a string or
//! XY past 65,531 payload bytes (tests/fixtures/gds/writer.txt).

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const gds = @import("gds.zig");
const u = @import("test_util.zig");

/// writer.txt's library: name `name_len` × "x", one structure "c", one boundary of `pts`
/// points (i, -i), zero dates.
fn build(_: void, key: []const u8, w: *std.Io.Writer) !void {
    var it = std.mem.splitScalar(u8, key, ' ');
    const name_len = try std.fmt.parseInt(usize, it.next().?, 10);
    const pts = try std.fmt.parseInt(u32, it.next().?, 10);
    assert(pts <= 8192);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lib: gds.Library = .{};
    const name = try a.alloc(u8, name_len);
    @memset(name, 'x');
    lib.name = try lib.addStr(a, name);
    try lib.addStruct(a, try lib.addStr(a, "c"), @splat(0));
    const xy = try a.alloc(gds.Point, pts);
    for (xy, 0..) |*p, i| p.* = .{ .x = @intCast(i), .y = -@as(i32, @intCast(i)) };
    const start = try lib.addPoints(a, xy);
    try lib.addElem(a, .{ .kind = .boundary, .layer = 1, .xy_start = start, .xy_len = pts });
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var diag: gds.Diag = .none;
    gds.write(&lib, &out.writer, &diag) catch |e| switch (e) {
        error.RecordLen => return gds.formatError(&diag, w),
        else => return e,
    };
    assert(diag == .none);
    try w.print("ok {d} {x:0>16}", .{ out.written().len, u.fnv(out.written()) });
}

test "a built library writes the recorded bytes, and too-long records are refused" {
    try testing.expectEqual(4, try u.checkLines("writer.txt", {}, build));
}
