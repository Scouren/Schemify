//! Hostile streams, their error texts as goldens (tests/fixtures/gds/PROVENANCE): zero dates read
//! as unknown and write back as zeros; every proper prefix of rich.gds is refused with the text;
//! 20,000 seeded mutations give the result each (an error, or the same rewritten bytes), and
//! whatever reads re-reads after writing.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const gds = @import("gds.zig");
const u = @import("test_util.zig");

test "zero dates read and garbage dates do not" {
    const rich = try u.fixture("rich.gds");
    defer testing.allocator.free(rich);
    try testing.expectEqualSlices(u8, &.{ 0x01, 0x02 }, rich[8..10]); // BGNLIB, i16
    @memset(rich[10..34], 0);
    var diag: gds.Diag = .none;
    const back = try u.roundTrip(rich, &diag);
    defer testing.allocator.free(back);
    try testing.expectEqualSlices(u8, rich, back);
    rich[11] = 7; // month 0 among zeros: neither a date nor unknown
    try testing.expectError(error.Parse, u.roundTrip(rich, &diag));
    try testing.expectEqual(null, gds.DateTime.init(0, 0, 0, 0, 0, 0));
}

const Rich = struct { bytes: []const u8 };

fn prefix(r: Rich, key: []const u8, w: *std.Io.Writer) !void {
    const n = try std.fmt.parseInt(usize, key, 10);
    assert(n < r.bytes.len);
    try u.result(r.bytes[0..n], w);
}

test "every prefix is refused, with its text" {
    const rich = try u.fixture("rich.gds");
    defer testing.allocator.free(rich);
    const n = try u.checkLines("prefixes.txt", Rich{ .bytes = rich }, prefix);
    try testing.expectEqual(rich.len, n);
}

/// xorshift64*.
const Rng = struct {
    state: u64,

    fn next(r: *Rng) u64 {
        assert(r.state != 0); // xorshift never reaches 0 from a nonzero seed
        r.state ^= r.state >> 12;
        r.state ^= r.state << 25;
        r.state ^= r.state >> 27;
        return r.state *% 0x2545_f491_4f6c_dd1d;
    }
};

fn mutate(rng: *Rng, bytes: []u8) void {
    assert(bytes.len > 0);
    const edits = rng.next() % 4 + 1;
    assert(edits <= 4);
    for (0..edits) |_| {
        const at = rng.next() % bytes.len;
        switch (rng.next() % 3) {
            0 => bytes[at] ^= @as(u8, 1) << @intCast(rng.next() % 8),
            1 => bytes[at] = @truncate(rng.next()),
            else => {
                const picks = [4]u8{ 0x00, 0x04, 0xff, 0x7f };
                bytes[at] = picks[rng.next() % 4];
            },
        }
    }
}

const Mutations = struct {
    rich: []const u8,
    scratch: []u8,
    rng: *Rng,
    read: *usize,
};

fn mutation(m: Mutations, key: []const u8, w: *std.Io.Writer) !void {
    assert(m.scratch.len == m.rich.len);
    assert(key.len > 0);
    @memcpy(m.scratch, m.rich);
    mutate(m.rng, m.scratch);
    var diag: gds.Diag = .none;
    const out = u.roundTrip(m.scratch, &diag) catch |e| switch (e) {
        error.OutOfMemory, error.WriteFailed => return e,
        else => return gds.formatError(&diag, w),
    };
    defer testing.allocator.free(out);
    m.read.* += 1;
    const again = try u.roundTrip(out, &diag);
    defer testing.allocator.free(again);
    try testing.expectEqualSlices(u8, out, again);
    try w.print("ok {d} {x:0>16}", .{ out.len, u.fnv(out) });
}

test "mutated streams never crash and give the recorded result" {
    const rich = try u.fixture("rich.gds");
    defer testing.allocator.free(rich);
    const scratch = try testing.allocator.alloc(u8, rich.len);
    defer testing.allocator.free(scratch);
    var rng: Rng = .{ .state = 0x9e37_79b9_7f4a_7c15 };
    var read: usize = 0;
    const m: Mutations = .{ .rich = rich, .scratch = scratch, .rng = &rng, .read = &read };
    try testing.expectEqual(20_000, try u.checkLines("mutations.txt", m, mutation));
    try testing.expect(read > 0);
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [1 << 16]u8 = undefined;
    const bytes = buf[0..smith.slice(&buf)];
    var diag: gds.Diag = .none;
    const out = u.roundTrip(bytes, &diag) catch |e| switch (e) {
        error.OutOfMemory, error.WriteFailed => return e,
        else => return, // refused with a diagnostic
    };
    defer testing.allocator.free(out);
    // Whatever reads writes a stream that reads and writes back byte for byte.
    var again_diag: gds.Diag = .none;
    const again = try u.roundTrip(out, &again_diag);
    defer testing.allocator.free(again);
    try testing.expectEqualSlices(u8, out, again);
}

test "fuzz: the reader is total and what reads rewrites to a fixed point" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const corpus = if (@import("builtin").fuzz) try seeds(arena.allocator()) else &.{};
    try testing.fuzz({}, fuzzOne, .{ .corpus = corpus });
}

/// Every `tests/fixtures/gds/*.gds` as a Smith input (u32 little-endian length, then bytes).
fn seeds(a: std.mem.Allocator) ![]const []const u8 {
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "tests/fixtures/gds", .{ .iterate = true });
    defer dir.close(io);
    var out: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".gds")) continue;
        const data = try dir.readFileAlloc(io, entry.name, a, .limited(1 << 24));
        if (data.len > 1 << 16) continue; // longer than the target's input buffer
        const in = try a.alloc(u8, 4 + data.len);
        std.mem.writeInt(u32, in[0..4], @intCast(data.len), .little);
        @memcpy(in[4..], data);
        try out.append(a, in);
    }
    return out.items;
}
