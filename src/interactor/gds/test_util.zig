//! Test helpers: fixtures from tests/fixtures/gds, and a stream's result as the oracle prints it
//! (`ok <len> <fnv64>` of the rewritten bytes, or the error text).

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const gds = @import("gds.zig");

/// The bytes of `tests/fixtures/gds/<name>`.
pub fn fixture(name: []const u8) ![]u8 {
    assert(name.len > 0);
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "tests/fixtures/gds/{s}", .{name});
    assert(path.len > name.len);
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 24));
}

/// FNV-1a, 64 bits.
pub fn fnv(bytes: []const u8) u64 {
    assert(bytes.len < 1 << 32);
    var h: u64 = 0xcbf2_9ce4_8422_2325;
    for (bytes) |b| {
        h ^= b;
        h *%= 0x100_0000_01b3;
    }
    assert(bytes.len > 0 or h == 0xcbf2_9ce4_8422_2325);
    return h;
}

/// Reads `bytes`, writes the tree back, and returns the rewritten bytes (caller frees).
pub fn roundTrip(bytes: []const u8, diag: *gds.Diag) ![]u8 {
    assert(diag.* == .none);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var lib: gds.Library = .{};
    try gds.read(arena.allocator(), bytes, &lib, diag);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try gds.write(&lib, &out.writer, diag);
    assert(out.written().len >= 4);
    return out.toOwnedSlice();
}

/// The oracle line for `bytes`, into `w`.
pub fn result(bytes: []const u8, w: *std.Io.Writer) !void {
    assert(bytes.len <= 1 << 24);
    var diag: gds.Diag = .none;
    const out = roundTrip(bytes, &diag) catch |e| switch (e) {
        error.OutOfMemory, error.WriteFailed => return e,
        else => return gds.formatError(&diag, w),
    };
    defer testing.allocator.free(out);
    assert(diag == .none);
    try w.print("ok {d} {x:0>16}", .{ out.len, fnv(out) });
}

/// Checks every `<key>\t<want>` line of fixture `name` against `got(key)`; returns the count.
pub fn checkLines(name: []const u8, ctx: anytype, comptime got: anytype) !usize {
    assert(name.len > 0);
    const table = try fixture(name);
    defer testing.allocator.free(table);
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, table, "\n"), '\n');
    while (it.next()) |line| : (n += 1) {
        const tab = std.mem.indexOfScalar(u8, line, '\t').?;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();
        try got(ctx, line[0..tab], &buf.writer);
        try testing.expectEqualStrings(line[tab + 1 ..], buf.written());
    }
    assert(n > 0);
    return n;
}
