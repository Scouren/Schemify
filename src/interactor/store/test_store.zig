//! The store on disk: the index over `file://` keeps the mark and the revoked
//! list; an `index` spec installs through `packages`; a revoked module is disabled; media match
//! their pin and cap and are cached; the revoked file reads back sorted and once.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const signed = @import("../../entity/signed/signed.zig");
const ops = @import("store_ops.zig");
const plugin_files = @import("plugin_files.zig");
const store = ops.store;
const pk = ops.packages;
const Ed25519 = std.crypto.sign.Ed25519;

/// 2026-11-06 00:00 UTC.
pub const NOW: i64 = 1_793_923_200;

pub fn pair(seed: u8) Ed25519.KeyPair {
    return Ed25519.KeyPair.generateDeterministic(@splat(seed)) catch unreachable;
}

pub fn key(seed: u8) store.Key {
    return .{ .id = 1, .public = pair(seed).public_key.toBytes() };
}

pub fn sign(a: std.mem.Allocator, seed: u8, body: []const u8) ![]const u8 {
    return signed.sign(pair(seed), body, try a.alloc(u8, body.len + 139));
}

const ONES: [64]u8 = @splat('1');

pub fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// A scratch directory (absolute), a context over the real environment and an arena.
pub const World = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    ctx: ops.Context,
    root: []const u8,

    pub fn init(w: *World) !void {
        w.tmp = testing.tmpDir(.{});
        w.arena = .init(testing.allocator);
        w.env = try testing.environ.createMap(w.arena.allocator());
        w.ctx = .{ .io = testing.io, .gpa = testing.allocator, .environ = &w.env };
        w.root = try w.tmp.dir.realPathFileAlloc(testing.io, ".", w.arena.allocator());
        assert(std.fs.path.isAbsolute(w.root));
    }

    pub fn deinit(w: *World) void {
        w.tmp.cleanup();
        w.arena.deinit();
    }

    pub fn a(w: *World) std.mem.Allocator {
        return w.arena.allocator();
    }

    pub fn path(w: *World, rel: []const u8) []const u8 {
        return std.fs.path.join(w.a(), &.{ w.root, rel }) catch @panic("oom");
    }

    /// Writes `root/rel`, parents made; returns its `file://` URL.
    pub fn write(w: *World, rel: []const u8, bytes: []const u8) ![]const u8 {
        const p = w.path(rel);
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(p).?);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = p, .data = bytes });
        return std.fmt.allocPrint(w.a(), "file://{s}", .{p});
    }

    pub fn read(w: *World, rel: []const u8) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(testing.io, w.path(rel), w.a(), .unlimited);
    }
};

fn fixtureBody(a: std.mem.Allocator) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        "tests/fixtures/cli/store/index.body",
        a,
        .unlimited,
    );
}

test "fetch keeps the mark and the revoked list" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    const state = w.path("state");
    const body = try fixtureBody(a);
    const url = try w.write("index", try sign(a, 9, body));
    const got = (try ops.fetch(&w.ctx, a, url, &.{key(9)}, state, NOW)).ok;
    try testing.expectEqual(@as(u64, 3), got.serial);
    try testing.expectEqualStrings("3\n", try w.read("state/store/index.mark"));
    const rev = try ops.revoked(&w.ctx, a, state);
    try testing.expectEqual(@as(usize, 1), rev.len);
    try testing.expectEqualStrings(&@as([64]u8, @splat('3')), rev[0]);
    const newer_body = try std.mem.replaceOwned(u8, a, body, "serial 3\n", "serial 4\n");
    const newer = try w.write("newer", try sign(a, 9, newer_body));
    try testing.expect(try ops.fetch(&w.ctx, a, newer, &.{key(9)}, state, NOW) == .ok);
    const old = try ops.fetch(&w.ctx, a, url, &.{key(9)}, state, NOW);
    try testing.expect(has(old.err, "older than serial 4"));
    // The release keys refuse a test-signed index: unknown key, or a signature that does not
    // verify.
    const untrusted = try ops.fetch(&w.ctx, a, url, store.KEYS, state, NOW);
    try testing.expect(has(untrusted.err, "does not trust") or has(untrusted.err, "signature"));
    const gone = try ops.fetch(&w.ctx, a, "file:///nonexistent/index", &.{key(9)}, null, NOW);
    try testing.expect(std.mem.startsWith(u8, gone.err, "curl:"));
}

test "an index spec installs and a revoked build is disabled" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    const wasm = "\x00asm\x01\x00\x00\x00";
    const asset = try w.write("gmid.wasm", wasm);
    const sha = pk.sha256Hex(wasm);
    var text = try std.mem.replaceOwned(
        u8,
        a,
        try fixtureBody(a),
        "https://example.org/gmid-0.5.0.wasm",
        asset,
    );
    text = try std.mem.replaceOwned(u8, a, text, &ONES, &sha);
    var e: store.Error = undefined;
    const index = try store.verify(a, try sign(a, 9, text), &.{key(9)}, NOW, &e);
    const entry = index.entry("gmid").?;
    const old = try ops.spec(a, entry, &entry.releases[1], &.{ "read:project", "write:project" });
    const grown = try ops.newGrants(a, old.grant, &entry.releases[0]);
    try testing.expectEqual(@as(usize, 1), grown.len);
    try testing.expectEqualStrings("read:PDK_ROOT", grown[0].word);
    const new = try ops.spec(a, entry, &entry.releases[0], old.grant);
    try testing.expectEqualStrings("0.5.0", ops.versionOf(&new).?);
    const paths: pk.Paths = .{
        .pack = w.path("data/pack"),
        .lock = w.path("config/schemify-pack.lock"),
        .git = "git",
    };
    const rep = try pk.sync(&w.ctx, a, &.{new}, &paths);
    try testing.expectEqual(@as(u32, 0), rep.failed);
    try testing.expect(std.mem.endsWith(u8, rep.lines.items[0], "downloaded 0.5.0"));
    const lock = try w.read("config/schemify-pack.lock");
    try testing.expect(has(lock, "gmid") and has(lock, "index") and has(lock, &sha));
    const found = (try pk.locate(&w.ctx, a, &new, &paths)).ok;
    try testing.expectEqual(@as(usize, 0), found.denied.len);
    var list: std.ArrayList(pk.Installed) = .empty;
    var notes: std.ArrayList([]const u8) = .empty;
    try pk.installed(&w.ctx, a, &.{new}, &paths, &list, &notes);
    try testing.expectEqual(
        @as(usize, 0),
        (try ops.disableRevoked(&w.ctx, a, &list, &.{&@as([64]u8, @splat('0'))})).len,
    );
    var many: std.ArrayList([]const u8) = .empty;
    for (0..4095) |i| try many.append(a, try std.fmt.allocPrint(a, "{x:0>64}", .{i}));
    try many.append(a, &sha);
    std.mem.sortUnstable([]const u8, many.items, {}, struct {
        fn f(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.f);
    const dropped = try ops.disableRevoked(&w.ctx, a, &list, many.items);
    try testing.expectEqual(@as(usize, 0), list.items.len);
    try testing.expect(
        std.mem.startsWith(u8, dropped[0], "gmid: disabled: the store index revoked"),
    );
}

test "media must match its pin and cap and is cached" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    const png = "\x89PNG\r\n\x1a\n" ++ @as([40]u8, @splat(1));
    const url = try w.write("icon.png", png);
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(png, &d, .{});
    const pin: store.Media = .{ .url = url, .sha256 = d };
    const cache = w.path("cache");
    try testing.expectEqualStrings(png, (try ops.media(&w.ctx, a, &pin, store.ICON_MAX, cache)).ok);
    _ = try w.read(try std.fs.path.join(a, &.{ "cache", &std.fmt.bytesToHex(d, .lower) }));
    const swapped: store.Media = .{ .url = url, .sha256 = @splat(9) };
    try testing.expect(
        has((try ops.media(&w.ctx, a, &swapped, store.ICON_MAX, cache)).err, "sha256"),
    );
    try testing.expect(has((try ops.media(&w.ctx, a, &pin, 16, null)).err, "over"));
    const jpeg = "\xff\xd8\xff\xe0\x00\x10";
    var dj: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(jpeg, &dj, .{});
    const jpg: store.Media = .{ .url = try w.write("b.jpg", jpeg), .sha256 = dj };
    try testing.expect(has((try ops.media(&w.ctx, a, &jpg, store.BANNER_MAX, null)).err, "JPEG"));
    try std.Io.Dir.cwd().deleteFile(testing.io, w.path("icon.png"));
    try testing.expectEqualStrings(png, (try ops.media(&w.ctx, a, &pin, store.ICON_MAX, cache)).ok);
    try testing.expect(try ops.media(&w.ctx, a, &pin, store.ICON_MAX, null) == .err);
    const md = try std.fmt.allocPrint(
        a,
        "# G\n\n![chart]({s})\n\n![other](file:///etc/hostname)\n",
        .{url},
    );
    const readme = try w.write("README.md", md);
    const r = (try ops.readmeWith(&w.ctx, a, readme, &.{pin})).ok;
    try testing.expectEqualDeep(&[_]store.Media{pin}, r.used);
    const k = store.mediaKey(&pin);
    try testing.expect(has(r.text, try std.fmt.allocPrint(a, "![chart]({s})", .{&k})));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, r.text, store.IMAGE_NOTE));
    try testing.expect(!has(r.text, "hostname"));
    const plain = (try ops.readme(&w.ctx, a, readme)).ok;
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, plain, store.IMAGE_NOTE));
}

test "the revoked list reads back sorted and once" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    const x: [64]u8 = @splat('b');
    const y: [64]u8 = @splat('a');
    _ = try w.write("store/revoked", &x ++ "\n" ++ &y ++ "\nnot-a-hash\n" ++ &x ++ "\n");
    const got = try ops.revoked(&w.ctx, a, w.root);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings(&y, got[0]);
    try testing.expectEqualStrings(&x, got[1]);
    try testing.expectEqual(@as(usize, 0), (try ops.revoked(&w.ctx, a, w.path("none"))).len);
}

test "a spec goes into its plugin file and back, and the file of one taken out is deleted" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    const body = "schemify-index 1\nserial 1\npublished 2026-11-01\nexpires 2026-11-15\n" ++
        "entry sizer\npublisher acme\nkind plugin\n" ++
        "license MIT\ncategories sizing\nsummary Sizing.\nreadme\n" ++
        "release 1.0.0 url https://e.org/s.wasm " ++ ONES ++ "\nkey 1\n";
    var e: store.Error = undefined;
    const index = try store.verify(a, try sign(a, 33, body), &.{key(33)}, NOW, &e);
    const spec = try ops.spec(a, &index.entries[0], &index.entries[0].releases[0], &.{});
    var file: ops.config.store.StoreFile = .{};
    try file.specs.append(a, spec);
    try testing.expect(try plugin_files.save(&w.ctx, a, w.root, &file) == null);
    const back = try plugin_files.read(&w.ctx, a, w.root);
    try testing.expectEqualDeep(file.specs.items, back.specs.items);
    const path = w.path(try ops.config.store.fileFor(a, spec.name));
    try testing.expect(ops.platform.fs.exists(testing.io, path));
    try testing.expect(try plugin_files.save(&w.ctx, a, w.root, &.{}) == null);
    try testing.expect(!ops.platform.fs.exists(testing.io, path));
    const shown_file: ops.PackSpec = .{ .name = "x", .source = .{ .file = .{
        .path = "/p/x-1.2.3.schemify-plugin",
        .sha256 = "",
    } } };
    try testing.expectEqualStrings("1.2.3", ops.shownVersion(&shown_file).?);
    const git_spec: ops.PackSpec = .{
        .name = "x",
        .source = .{ .git = .{ .url = "u", .rev = "0123456789abcdef" } },
    };
    try testing.expectEqualStrings("0123456789ab", ops.shownVersion(&git_spec).?);
}

test "an accepted index's revoked commits are what the next start reads" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    const base = try fixtureBody(a);
    const at = std.mem.lastIndexOf(u8, base, "\nkey ").? + 1;
    const commit: [40]u8 = @splat('c');
    const line = "revoked_commit " ++ commit ++ "\n";
    const body = try std.mem.concat(a, u8, &.{ base[0..at], line, base[at..] });
    const url = try w.write("index", try sign(a, 9, body));
    const state = w.path("state");
    try testing.expect(try ops.fetch(&w.ctx, a, url, &.{key(9)}, state, NOW) == .ok);
    const got = try ops.revoked(&w.ctx, a, state);
    try testing.expectEqual(@as(usize, 2), got.len); // the fixture's hash, and the commit
    try testing.expectEqualStrings(&commit, got[1]);
}
