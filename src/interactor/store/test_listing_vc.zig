//! A listing as the index repository holds it (`packages/version-control`, copied to
//! `tests/fixtures/cli/store/listings/`) goes through the store as a signed `file://` index:
//! the app's reader accepts it, its category is `version-control`, its release is a repository
//! at a commit (no asset to hash), its eight grants arrive in order, and the spec it makes
//! installs from that repository at that commit.

const std = @import("std");
const testing = std.testing;
const t = @import("test_store.zig");
const ops = @import("store_ops.zig");
const store = ops.store;

const HEAD = "schemify-index 1\nserial 3\npublished 2026-11-01\nexpires 2026-11-15\n";

fn listing(a: std.mem.Allocator) ![]u8 {
    const path = "tests/fixtures/cli/store/listings/version-control";
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .unlimited);
}

test "the index's own file for Version-Control reads, and its release installs from git" {
    var w: t.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    const text = try listing(a);
    var bad: store.Error = undefined;
    const alone = try store.entryFile(a, text, &bad); // the per-file reader the index checks use
    try testing.expectEqualStrings("version-control", alone.name);

    const body = try std.mem.concat(a, u8, &.{ HEAD, text, "key 1\n" });
    const url = try w.write("index", try t.sign(a, 9, body));
    const got = (try ops.fetch(&w.ctx, a, url, &.{t.key(9)}, w.path("state"), t.NOW)).ok;
    const e = got.entry("version-control").?;
    try testing.expectEqualStrings("scouren", e.publisher);
    try testing.expectEqual(.plugin, e.kind);
    try testing.expectEqual(@as(usize, 1), e.categories.len);
    try testing.expectEqualStrings("version-control", e.categories[0]);

    const rel = &e.releases[0];
    const g = rel.fetch.git;
    try testing.expectEqualStrings("https://github.com/Scouren/Version-Control", g.url);
    try testing.expectEqual(@as(usize, 40), g.commit.len);
    try testing.expectEqual(@as(usize, 8), rel.grants.len);
    try testing.expectEqualStrings("spawn:jj", rel.grants[0].word);
    try testing.expectEqualStrings("commands", rel.grants[7].word);

    const words = try a.alloc([]const u8, rel.grants.len);
    for (words, rel.grants) |*o, x| o.* = x.word;
    const spec = try ops.spec(a, e, rel, words);
    try testing.expectEqualStrings("version-control", spec.name);
    try testing.expectEqualStrings("0.1.0", ops.versionOf(&spec).?);
    const src = spec.source.index.fetch.git;
    try testing.expectEqualStrings(g.url, src.url);
    try testing.expectEqualStrings(g.commit, src.rev.?);
    try testing.expectEqual(@as(usize, 0), (try ops.newGrants(a, words, rel)).len);
}
