//! Goldens (tests/fixtures/gds/PROVENANCE): each fixture's result and rewritten bytes; crafted
//! streams (UTF-8 failures, Parse texts naming UNITS, XY, BGNLIB and other records, bytes after
//! ENDLIB); real8 encoding over 10,000 values.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const gds = @import("gds.zig");
const u = @import("test_util.zig");

fn fixtureCase(_: void, name: []const u8, w: *std.Io.Writer) !void {
    var buf: [64]u8 = undefined;
    const bytes = try u.fixture(try std.fmt.bufPrint(&buf, "{s}.gds", .{name}));
    defer testing.allocator.free(bytes);
    try u.result(bytes, w);
    var diag: gds.Diag = .none;
    const out = u.roundTrip(bytes, &diag) catch return;
    defer testing.allocator.free(out);
    const want = try u.fixture(try std.fmt.bufPrint(&buf, "{s}.rewritten.gds", .{name}));
    defer testing.allocator.free(want);
    try testing.expectEqualSlices(u8, want, out);
}

test "every fixture reads and rewrites as recorded" {
    try testing.expectEqual(22, try u.checkLines("fixtures.txt", {}, fixtureCase));
}

fn crafted(_: void, hex: []const u8, w: *std.Io.Writer) !void {
    assert(hex.len % 2 == 0);
    const bytes = try testing.allocator.alloc(u8, hex.len / 2);
    defer testing.allocator.free(bytes);
    _ = try std.fmt.hexToBytes(bytes, hex);
    try u.result(bytes, w);
}

test "crafted streams give the recorded texts" {
    try testing.expectEqual(38, try u.checkLines("crafted.txt", {}, crafted));
}

fn real8(_: void, key: []const u8, w: *std.Io.Writer) !void {
    assert(key.len == 16);
    const x: f64 = @bitCast(try std.fmt.parseInt(u64, key, 16));
    const v = gds.real8Encode(x);
    try w.print("{x:0>16}", .{v});
    // Decoding is within half an f64 ulp of x in GDSII's range (a leading hex digit of 1
    // leaves 53 mantissa bits, so the encoder's rounding can move the last bit).
    const a = @abs(x);
    if (a > 1e-75 and a < 1e75) {
        try testing.expectApproxEqRel(x, gds.real8Decode(v), 0x1p-52);
    }
}

test "real8 encoding is the recorded, bit for bit" {
    try testing.expectEqual(10_000, try u.checkLines("real8.txt", {}, real8));
    try testing.expectEqual(0x3e41_8937_4bc6_a7f0, gds.real8Encode(1e-3));
    try testing.expectEqual(0x3944_b82f_a09b_5a54, gds.real8Encode(1e-9));
    try testing.expectEqual(0x4128_0000_0000_0000, gds.real8Encode(2.5));
    try testing.expectEqual(0x425a_0000_0000_0000, gds.real8Encode(90.0));
    try testing.expectEqual(0x42b4_0000_0000_0000, gds.real8Encode(180.0));
}
