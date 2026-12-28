//! The store index: what parses, what is refused, how it verifies, and the media pins. The body is
//! `tests/fixtures/store/index.body`, signed here with the test seeds.

const std = @import("std");
const testing = std.testing;
const signed = @import("../signed/signed.zig");
const store = @import("store.zig");
const Ed25519 = std.crypto.sign.Ed25519;

/// 2026-11-06 00:00 UTC.
const NOW: i64 = 1_793_923_200;
/// The fixture's last valid day, 2026-11-15, at 23:59:59.
const LAST: i64 = NOW + 9 * 86_400 + 86_399;

pub fn pair(seed: u8) Ed25519.KeyPair {
    return Ed25519.KeyPair.generateDeterministic(@splat(seed)) catch unreachable;
}

pub fn key(seed: u8) store.Key {
    return .{ .id = 1, .public = pair(seed).public_key.toBytes() };
}

pub fn sign(a: std.mem.Allocator, seed: u8, body: []const u8) ![]const u8 {
    return signed.sign(pair(seed), body, try a.alloc(u8, body.len + 139));
}

pub fn fixture(a: std.mem.Allocator, rel: []const u8) ![]u8 {
    const p = try std.fs.path.join(a, &.{ "tests/fixtures/cli/store", rel });
    return std.Io.Dir.cwd().readFileAlloc(testing.io, p, a, .unlimited);
}

fn replace1(a: std.mem.Allocator, t: []const u8, from: []const u8, to: []const u8) ![]u8 {
    const at = std.mem.indexOf(u8, t, from) orelse return a.dupe(u8, t);
    return std.mem.concat(a, u8, &.{ t[0..at], to, t[at + from.len ..] });
}

fn bodyOf(a: std.mem.Allocator, x: *const store.Index) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    try store.body(x, &w.writer);
    return w.written();
}

fn malformedLine(r: anytype, out: *const store.Error) !u32 {
    try testing.expectError(error.Refused, r);
    return switch (out.*) {
        .malformed => |m| m.line,
        else => error.TestUnexpectedResult,
    };
}

test "the fixture verifies and its body round-trips" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try fixture(a, "index.body");
    var out: store.Error = undefined;
    const index = try store.verify(a, try sign(a, 9, body), &.{key(9)}, NOW, &out);
    try testing.expectEqualStrings(body, try bodyOf(a, &index));
    try testing.expectEqual(@as(u64, 3), index.serial);
    const gmid = index.entry("gmid").?;
    try testing.expectEqual(store.Kind.plugin, gmid.kind);
    try testing.expectEqualStrings("openfat", gmid.publisher);
    try testing.expectEqual(@as(usize, 2), gmid.releases.len);
    try testing.expectEqualStrings("read:PDK_ROOT", gmid.releases[0].grants[2].word);
    try testing.expectEqualStrings(
        "Reads the PDK's model files",
        gmid.releases[0].grants[2].reason,
    );
    const v = gmid.before("0.5.0").?.version;
    try testing.expectEqual(store.Version{ .major = 0, .minor = 4, .patch = 1 }, v);
    try testing.expect(gmid.before("0.4.1") == null);
    try testing.expect(gmid.release("0.5.0") == &gmid.releases[0]);
    try testing.expect(gmid.release("00.5.0") == null);
    const paper = index.entry("paper").?;
    try testing.expect(paper.readme == null);
    try testing.expect(gmid.shown.verified and gmid.shown.installs == 4100);
    try testing.expectEqual(@as(usize, 2), gmid.releases[0].tools.len);
    try testing.expectEqualStrings("gmid.lookup", gmid.releases[0].tools[0].name);
    try testing.expectEqualStrings("gmid.size", gmid.releases[0].tools[1].name);
    try testing.expectEqual(@as(usize, 0), gmid.releases[1].tools.len);
    try testing.expectEqual(@as(u32, 421_888), gmid.releases[0].asset.?.bytes);
    try testing.expect(gmid.releases[1].asset == null);
    try testing.expect(gmid.shown.tokens.len == 0 and gmid.shown.includes.len == 0);
    try testing.expectEqual(@as(usize, 2), paper.shown.variants.len);
    try testing.expectEqualStrings("light", paper.shown.variants[0]);
    try testing.expectEqualStrings("high-contrast", paper.shown.variants[1]);
    try testing.expectEqualDeep(&[_]store.Token{
        .{ .name = "canvas.bg", .rgb = 0xf4f1ea },
        .{ .name = "canvas.wire", .rgb = 0x1f5fa8 },
    }, paper.shown.tokens);
    try testing.expect(paper.releases[0].fetch == .git);
    try testing.expectEqualDeep(&[_][32]u8{@splat(0x33)}, index.revoked);
    try testing.expect(index.entry("zzz") == null and index.entry("a") == null);
}

test "every edit, unsigned, untrusted, expired and rolled-back index is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try fixture(a, "index.body");
    const text = try sign(a, 9, body);
    const k = [_]store.Key{key(9)};
    var out: store.Error = undefined;
    var i: usize = 0;
    while (i < body.len) : (i += 7) {
        const edited = try a.dupe(u8, text);
        edited[i] = if (edited[i] == '1') '2' else '1';
        try testing.expectError(error.Refused, store.verify(a, edited, &k, NOW, &out));
    }
    const swapped = try std.mem.replaceOwned(u8, a, text, "read:PDK_ROOT Reads", "read:HOME Reads");
    try testing.expectError(error.Refused, store.verify(a, swapped, &k, NOW, &out));
    try testing.expect(out == .bad_signature);
    const unsigned = try std.mem.replaceOwned(u8, a, body, "key 1\n", "");
    _ = try malformedLine(store.verify(a, unsigned, &k, NOW, &out), &out);
    try testing.expectError(error.Refused, store.verify(a, text, &.{key(3)}, NOW, &out));
    try testing.expect(out == .bad_signature);
    // The release keys refuse the test key: key 1 is the real store key, so the test signature does
    // not verify under it.
    try testing.expectError(error.Refused, store.verify(a, text, store.KEYS, NOW, &out));
    try testing.expect(out == .bad_signature);
    _ = try store.verify(a, text, &k, LAST, &out);
    try testing.expectError(error.Refused, store.verify(a, text, &k, LAST + 1, &out));
    try testing.expectFmt(
        "the index expired on 2026-11-15 (a stale or held-back copy)",
        "{f}",
        .{out},
    );
    const index = try store.verify(a, text, &k, NOW, &out);
    try testing.expectEqual(@as(u64, 3), try store.decide(&index, null, &out));
    try testing.expectEqual(@as(u64, 3), try store.decide(&index, 3, &out));
    try testing.expectEqual(@as(u64, 3), try store.decide(&index, 2, &out));
    try testing.expectError(error.Refused, store.decide(&index, 4, &out));
    try testing.expectEqual(store.Error{ .rollback = 4 }, out);
    try testing.expectFmt(
        "the index is older than serial 4, which this machine already saw",
        "{f}",
        .{out},
    );
}

test "malformed lines are named" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try fixture(a, "index.body");
    const Case = struct { []const u8, []const u8, u32 };
    const cases = [_]Case{
        .{ "serial 3\n", "serial 0\n", 2 },
        .{ "kind plugin\n", "kind wasm\n", 7 },
        .{ "categories sizing docs agent\n", "categories sizing cooking\n", 9 },
        .{ "release 0.4.1 url", "release 0.6.0 url", 21 },
        .{ "entry paper\n", "entry Paper\n", 24 },
        .{ "installs 4100\n", "installs 04100\n", 13 },
        .{ "tool gmid.size Stage", "tool gmid.lookup Stage", 20 },
        .{ "asset 421888 2026-11-02\n", "asset 0 2026-11-02\n", 15 },
        .{ "installs 4100\n", "installs 4100\nicon http://e.org/i.png 00\n", 14 },
        .{ "verified\ninstalls 2400\n", "verified yes\ninstalls 2400\n", 31 },
        .{ "includes canvas chrome", "includes canvas menus", 33 },
        .{ "token canvas.wire 1f5fa8\n", "token canvas.bg 1f5fa8\n", 36 },
        .{ "token canvas.wire 1f5fa8\n", "token canvas.wire 1F5FA8\n", 36 },
        .{
            "grant write:project Stores its lookup tables in the project\ngrant read:PDK_ROOT",
            "grant read:project again\ngrant read:PDK_ROOT",
            17,
        },
    };
    var out: store.Error = undefined;
    for (cases) |c| {
        const t = try sign(a, 9, try replace1(a, body, c[0], c[1]));
        const line = try malformedLine(store.verify(a, t, &.{key(9)}, NOW, &out), &out);
        testing.expectEqual(c[2], line) catch |e| {
            std.debug.print("{s}\n", .{c[1]});
            return e;
        };
    }
}

test "readme images and plots become one muted line" {
    const md = "# T\n\n![plot](top.png)\n\nSee ![alt](x.png) here.\n\n" ++
        "```plot\nv(out)\n```\n\nEnd\n";
    const got = try store.inert(testing.allocator, md);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("# T\n\n" ++ store.IMAGE_NOTE ++
        "\n\nSee [alt](x.png) here.\n\n" ++
        store.PLOT_NOTE ++ "\n\nEnd\n", got);
}

fn pin(u: []const u8) store.Media {
    return .{ .url = u, .sha256 = @splat(7) };
}

test "only listed readme images show" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = pin("https://e.org/chart.png");
    const md = "# T\n\n![The chart](https://e.org/chart.png)\n\n![Other](https://e.org/x.png)\n" ++
        "![Near](https://e.org/chart.png?x)\nSee ![inline](https://e.org/chart.png) here.\n";
    const r = try store.listed(a, md, "https://e.org/README.md", &.{one});
    try testing.expectEqualDeep(&[_]store.Media{one}, r.used);
    const k = store.mediaKey(&one);
    const want = try std.fmt.allocPrint(a, "![The chart]({s})", .{&k});
    try testing.expect(std.mem.indexOf(u8, r.text, want) != null);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, r.text, store.IMAGE_NOTE));
    try testing.expect(
        std.mem.indexOf(u8, r.text, "See [inline](https://e.org/chart.png) here.") != null,
    );
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, r.text, "!["));
}

test "relative readme images resolve against the readme" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const chart = pin("https://e.org/v1/docs/chart.png");
    const md = "![a](docs/chart.png)\n![b](./docs/chart.png)\n![c](/v1/docs/chart.png)\n" ++
        "![d](../v1/docs/chart.png)\n";
    const r = try store.listed(a, md, "https://e.org/v1/README.md", &.{chart});
    try testing.expectEqual(@as(usize, 2), r.used.len);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, r.text, store.IMAGE_NOTE));
    try testing.expectEqualStrings(
        "file:///p/x.png",
        (try store.resolve(a, "file:///p/README.md", "x.png")).?,
    );
}

test "revoked commits: after the hashes, ascending, whole, and they read back as written" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try fixture(a, "index.body");
    const low: [40]u8 = @splat('1');
    const high: [40]u8 = @splat('2');
    const key_at = std.mem.lastIndexOf(u8, base, "\nkey ").? + 1;
    const Case = struct { []const u8, bool };
    for ([_]Case{
        .{ "revoked_commit " ++ low ++ "\nrevoked_commit " ++ high ++ "\n", true },
        .{ "revoked_commit " ++ high ++ "\nrevoked_commit " ++ low ++ "\n", false },
        .{ "revoked_commit " ++ low ++ "\nrevoked_commit " ++ low ++ "\n", false },
        .{ "revoked_commit " ++ low[0..39] ++ "\n", false },
        .{ "revoked_commit " ++ low ++ high[0..24] ++ "\n", false },
        .{ "revoked_commit " ++ low ++ "\nrevoked " ++ low ++ high[0..24] ++ "\n", false },
    }) |c| {
        const body = try std.mem.concat(a, u8, &.{ base[0..key_at], c[0], base[key_at..] });
        var e: store.Error = undefined;
        const got = store.verify(a, try sign(a, 9, body), &.{key(9)}, NOW, &e);
        try testing.expectEqual(c[1], if (got) |_| true else |_| false);
        if (!c[1]) continue;
        const x = try got;
        try testing.expectEqual(@as(usize, 2), x.revoked_commits.len);
        try testing.expectEqualStrings(body, try bodyOf(a, &x));
    }
}
