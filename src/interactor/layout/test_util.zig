//! Test helpers: fixtures from tests/fixtures/layout and the `<key>\t<want>` golden tables the
//! oracle wrote (tests/fixtures/layout/PROVENANCE).
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

/// The bytes of `tests/fixtures/layout/<name>`, in `a`.
pub fn fixture(a: std.mem.Allocator, name: []const u8) ![]u8 {
    assert(name.len > 0);
    const path = try std.fmt.allocPrint(a, "tests/fixtures/layout/{s}", .{name});
    assert(path.len > name.len);
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(1 << 24));
}

/// FNV-1a, 64 bits.
pub fn fnv(bytes: []const u8) u64 {
    var h: u64 = 0xcbf2_9ce4_8422_2325;
    for (bytes) |b| {
        h ^= b;
        h *%= 0x100_0000_01b3;
    }
    assert(bytes.len > 0 or h == 0xcbf2_9ce4_8422_2325);
    return h;
}

/// Checks every `<key>\t<want>` line of fixture `name` against `got(ctx, a, key, w)`, where
/// `\n` in `want` stands for a newline; returns the count.
pub fn checkLines(name: []const u8, ctx: anytype, comptime got: anytype) !usize {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const table = try fixture(a, name);
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, table, "\n"), '\n');
    while (it.next()) |line| : (n += 1) {
        const tab = std.mem.indexOfScalar(u8, line, '\t').?;
        var buf: std.Io.Writer.Allocating = .init(a);
        try got(ctx, a, line[0..tab], &buf.writer);
        const want = try std.mem.replaceOwned(u8, a, line[tab + 1 ..], "\\n", "\n");
        const have = buf.written();
        if (!std.mem.eql(u8, want, have)) std.debug.print("case: {s}\n", .{line[0..tab]});
        try testing.expectEqualStrings(want, have);
    }
    assert(n > 0);
    return n;
}
