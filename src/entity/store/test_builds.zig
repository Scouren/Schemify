//! A program release's `build` lines: they parse, round-trip through `entryText`, and a
//! malformed one is refused at its own line.

const std = @import("std");
const testing = std.testing;
const store = @import("store.zig");

const SUM = "b7b9186da026d87dea2fe084a299d507471bcbb69c7fd6b21a5d1ed17d4a1f11";
const HEAD = "entry ngspice\npublisher scouren\nkind tool\nlicense BSD-3-Clause\n" ++
    "categories simulation\nsummary SPICE\nreadme\n";
const REL = "release 44.2.0 url https://x.invalid/a.tar.gz " ++ SUM ++ "\n";
const B1 = "build linux-x86_64 https://x.invalid/a.tar.gz " ++ SUM ++ "\n";
const B2 = "build macos-aarch64 https://x.invalid/b.tar.gz " ++ SUM ++ "\n";
const GRANT = "grant spawn:ngspice Runs ngspice\n";

fn line(a: std.mem.Allocator, text: []const u8) !u32 {
    var out: store.Error = undefined;
    try testing.expectError(error.Refused, store.entryFile(a, text, &out));
    return out.malformed.line;
}

test "build lines parse, pick by platform and round-trip" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = HEAD ++ REL ++ B1 ++ B2 ++ GRANT;
    var out: store.Error = undefined;
    const e = try store.entryFile(a, text, &out);
    const r = &e.releases[0];
    try testing.expectEqual(@as(usize, 2), r.builds.len);
    try testing.expectEqualStrings("a.tar.gz", std.fs.path.basename(r.buildFor("linux", "x86_64").?.url));
    try testing.expect(r.buildFor("linux", "aarch64") == null);
    try testing.expectEqualStrings(text, try store.entryTextAlloc(a, &e));
}

test "a bad build line is refused at its line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dup = HEAD ++ REL ++ B1 ++ B1 ++ GRANT;
    try testing.expectEqual(@as(u32, 10), try line(a, dup));
    const os = HEAD ++ REL ++ "build plan9-x86_64 https://x.invalid/a " ++ SUM ++ "\n" ++ GRANT;
    try testing.expectEqual(@as(u32, 9), try line(a, os));
    const sum = HEAD ++ REL ++ "build linux-x86_64 https://x.invalid/a 00\n" ++ GRANT;
    try testing.expectEqual(@as(u32, 9), try line(a, sum));
    const http = HEAD ++ REL ++ "build linux-x86_64 http://x.invalid/a " ++ SUM ++ "\n" ++ GRANT;
    try testing.expectEqual(@as(u32, 9), try line(a, http));
}

test "a source line and the CPU levels parse and round-trip; a path as a need is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v3 = "build linux-x86_64_v3 https://x.invalid/c.tar.gz " ++ SUM ++ "\n";
    const src = "source https://x.invalid/s.tar.gz " ++ SUM ++ " cc make\n";
    const text = HEAD ++ REL ++ B1 ++ v3 ++ src ++ GRANT;
    var out: store.Error = undefined;
    const e = try store.entryFile(a, text, &out);
    const r = &e.releases[0];
    try testing.expect(r.isProgram());
    try testing.expectEqualStrings("make", r.source.?.needs[1]);
    try testing.expect(r.buildFor("linux", "x86_64_v3") != null);
    try testing.expectEqualStrings(text, try store.entryTextAlloc(a, &e));
    const path = HEAD ++ REL ++ "source https://x.invalid/s.tar.gz " ++ SUM ++ " ../cc\n" ++ GRANT;
    try testing.expectEqual(@as(u32, 9), try line(a, path));
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(a, HEAD ++ REL);
    for (0..32) |i| try many.print(a, "grant read:V{d} Reads the variable V{d}\n", .{ i, i });
    _ = try store.entryFile(a, many.items, &out);
    try many.appendSlice(a, "grant network One too many\n");
    try testing.expectEqual(@as(u32, 9 + 32), try line(a, many.items));
}
