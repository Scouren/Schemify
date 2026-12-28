//! Fuzz target for the records reader (`zig build test -- entity.format. --fuzz`, nightly):
//! arbitrary bytes through `parseOracle` (no crash; accepted input writes a text that re-parses to
//! a fixed point; rejected input has 1-64 errors). Seeded in fuzz mode with the corpus
//! (tests/fixtures/format/corpus/parse, 2263 files); a plain test run replays only the empty input,
//! since corpus_test.zig already runs every corpus file.
// tidy: allow-file(missing-assertion) tests: the oracle's expect* calls are the checks

const std = @import("std");
const builtin = @import("builtin");
const roundtrip = @import("roundtrip_test.zig");

fn one(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [1 << 16]u8 = undefined;
    const data = buf[0..smith.slice(&buf)];
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try roundtrip.parseOracle(arena.allocator(), data);
}

test "fuzz: the records reader is total and round-trips" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const corpus = if (builtin.fuzz)
        try seeds(arena.allocator(), "tests/fixtures/format/corpus/parse")
    else
        &.{};
    try std.testing.fuzz({}, one, .{ .corpus = corpus });
}

/// Every file of `path` as a Smith input (u32 little-endian length, then the bytes).
fn seeds(a: std.mem.Allocator, path: []const u8) ![]const []const u8 {
    const io = std.testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var out: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const data = try dir.readFileAlloc(io, entry.name, a, .limited(1 << 24));
        if (data.len > 1 << 16) continue; // longer than the target's input buffer
        const in = try a.alloc(u8, 4 + data.len);
        std.mem.writeInt(u32, in[0..4], @intCast(data.len), .little);
        @memcpy(in[4..], data);
        try out.append(a, in);
    }
    return out.items;
}
