//! The update check: a manifest signed with a test key, served as a `file://` URL through the
//! same curl path packages use, against the rollback mark in a scratch state directory. Oracles:
//! the offer, the message texts, the mark file's bytes.

const std = @import("std");
const testing = std.testing;
const signed = @import("../../entity/signed/signed.zig");
const check = @import("check.zig");
const update = @import("../../entity/update/manifest.zig");
const platform = @import("../platform/platform.zig");

/// 2026-11-06 00:00 UTC.
const NOW: i64 = 1_793_923_200;

fn v(s: []const u8) update.Version {
    return update.Version.parse(s).?;
}

fn pair() std.crypto.sign.Ed25519.KeyPair {
    return std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(7)) catch unreachable;
}

const World = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    root: []const u8,

    fn init(w: *World) !void {
        w.tmp = testing.tmpDir(.{});
        w.arena = .init(testing.allocator);
        w.env = try testing.environ.createMap(w.arena.allocator());
        w.ctx = .{ .io = testing.io, .gpa = testing.allocator, .environ = &w.env };
        w.root = try w.tmp.dir.realPathFileAlloc(testing.io, ".", w.arena.allocator());
    }

    fn deinit(w: *World) void {
        w.tmp.cleanup();
        w.arena.deinit();
    }

    /// Writes a manifest for `version`, expiring on `expires`, signed by the seed-7 key;
    /// returns its `file://` URL.
    fn serve(w: *World, name: []const u8, version: []const u8, expires: []const u8) ![]const u8 {
        const a = w.arena.allocator();
        const ab: [64]u8 = @splat('b');
        var hex = ab;
        for (0..32) |i| hex[2 * i] = 'a';
        const body = try std.fmt.allocPrint(a, "schemify-update 1\nchannel stable\nversion {s}\n" ++
            "published 2026-11-01\nexpires {s}\nasset linux-x86_64 https://example.org/s.tar.gz " ++
            "{s}\nnotes https://example.org/v{s}\nkey 1\n", .{ version, expires, hex, version });
        const text = signed.sign(pair(), body, try a.alloc(u8, body.len + 139));
        try w.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = text });
        return std.fmt.allocPrint(a, "file://{s}/{s}", .{ w.root, name });
    }

    fn mark(w: *World) ![]const u8 {
        const a = w.arena.allocator();
        return w.tmp.dir.readFileAlloc(testing.io, check.MARK_FILE, a, .limited(64));
    }
};

fn key() update.Key {
    return .{ .id = 1, .public = pair().public_key.toBytes() };
}

test "a newer release is offered and the mark refuses older manifests" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const keys = [_]update.Key{key()};
    const new = try w.serve("new.txt", "1.2.0", "2026-11-15");
    var got = try check.check(&w.ctx, a, .{
        .url = new,
        .keys = &keys,
        .state = w.root,
        .running = v("1.0.1"),
        .now = NOW,
    });
    try testing.expect(got.ok.newer.version.order(v("1.2.0")) == .eq);
    try testing.expectEqualStrings(
        "Schemify 1.2.0 is available: https://example.org/v1.2.0",
        try check.message(a, got, v("1.0.1")),
    );
    try testing.expectEqualStrings("1.2.0\n", try w.mark());

    // A server (or an attacker) now hands out an older, still-valid manifest: refused.
    const old = try w.serve("old.txt", "1.1.0", "2026-11-15");
    got = try check.check(&w.ctx, a, .{
        .url = old,
        .keys = &keys,
        .state = w.root,
        .running = v("1.0.1"),
        .now = NOW,
    });
    try testing.expect(std.mem.indexOf(u8, got.err, "older than 1.2.0") != null);
    try testing.expectEqualStrings("1.2.0\n", try w.mark());

    // Running the announced release: nothing to offer.
    got = try check.check(&w.ctx, a, .{
        .url = new,
        .keys = &keys,
        .state = w.root,
        .running = v("1.2.0"),
        .now = NOW,
    });
    try testing.expect(got.ok == .current);
    const up = try check.message(a, got, v("1.2.0"));
    try testing.expectEqualStrings("Schemify 1.2.0 is up to date", up);
}

test "expired, untrusted and unreachable manifests are refused" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const stale = try w.serve("stale.txt", "1.2.0", "2026-11-05");
    var got = try check.check(&w.ctx, a, .{
        .url = stale,
        .keys = &.{key()},
        .state = w.root,
        .running = v("1.0.1"),
        .now = NOW,
    });
    try testing.expect(std.mem.indexOf(u8, got.err, "expired on 2026-11-05") != null);
    try testing.expectError(error.FileNotFound, w.mark());

    const good = try w.serve("good.txt", "1.2.0", "2026-11-15");
    got = try check.check(&w.ctx, a, .{
        .url = good,
        .keys = &.{},
        .state = w.root,
        .running = v("1.0.1"),
        .now = NOW,
    });
    try testing.expect(std.mem.indexOf(u8, got.err, "does not trust") != null);

    const missing = try std.fmt.allocPrint(a, "file://{s}/none.txt", .{w.root});
    got = try check.check(&w.ctx, a, .{
        .url = missing,
        .keys = &.{key()},
        .state = null,
        .running = v("1.0.1"),
        .now = NOW,
    });
    try testing.expect(std.mem.startsWith(u8, got.err, "curl:"));
    const said = try check.message(a, got, v("1.0.1"));
    try testing.expect(std.mem.startsWith(u8, said, "update check: curl:"));
}
