//! The update manifest (a key pair made in the test signs a manifest; it reads back byte for
//! byte, every edit fails, freeze and rollback hold at their bounds), then goldens
//! (tests/fixtures/signed/PROVENANCE): the `manifest` cases of `cases.txt`, every prefix and the 64
//! KiB bound from `generated.txt`, the `version` rows of `encodings.txt`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const signed = @import("../signed/signed.zig");
const build_options = @import("build_options");
const update = @import("manifest.zig");
const Error = update.Error;
const Version = update.Version;
const Ed25519 = std.crypto.sign.Ed25519;

/// 2026-11-06 00:00 UTC.
const now: i64 = 1_793_923_200;

fn key(id: u8, seed: u8) signed.Key {
    const pair = Ed25519.KeyPair.generateDeterministic(@splat(seed)) catch unreachable;
    return .{ .id = id, .public = pair.public_key.toBytes() };
}

fn v(s: []const u8) Version {
    return Version.parse(s).?;
}

fn sample() update.Manifest {
    var m: update.Manifest = .{
        .channel = .stable,
        .version = v("1.2.0"),
        .published_day = signed.day("2026-11-01").?,
        .expires_day = signed.day("2026-11-15").?,
        .assets = @splat(update.Asset.empty),
        .assets_len = 2,
        .notes = "https://example.org/releases/v1.2.0",
        .key = 1,
    };
    m.assets[0] = .{
        .platform = "linux-x86_64",
        .url = "https://example.org/schemify-1.2.0-linux-x86_64.tar.gz",
        .sha256 = @splat(0xab),
    };
    m.assets[1] = .{
        .platform = "macos-aarch64",
        .url = "https://example.org/schemify-1.2.0-macos-aarch64.tar.gz",
        .sha256 = @splat(0x01),
    };
    return m;
}

fn signedText(a: std.mem.Allocator, m: update.Manifest, seed: u8) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    try m.body(&w.writer);
    const pair = Ed25519.KeyPair.generateDeterministic(@splat(seed)) catch unreachable;
    return signed.sign(pair, w.written(), try a.alloc(u8, w.written().len + 139));
}

fn refused(want: Error, got: anytype, out: *const Error) !void {
    try testing.expectError(error.Refused, got);
    try testing.expectEqualDeep(want, out.*);
}

test "a signed manifest verifies and round trips" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try signedText(a, sample(), 7);
    const head = "schemify-update 1\nchannel stable\nversion 1.2.0\n";
    try testing.expect(std.mem.startsWith(u8, text, head));
    const row = "\nasset linux-x86_64 https://example.org/schemify-1.2.0-linux-x86_64.tar.gz " ++
        "abababababababababababababababababababababababababababababababab\n";
    try testing.expect(std.mem.indexOf(u8, text, row) != null);
    var e: Error = undefined;
    const got = try update.verify(text, &.{key(1, 7)}, .stable, now, &e);
    try testing.expectEqualDeep(sample(), got);
    try testing.expectEqualStrings("2026-11-01", &got.published());
    try testing.expectEqualStrings("2026-11-15", &got.expires());
    try testing.expectEqualStrings(text, try signedText(a, got, 7));
}

test "any edit after signing is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try signedText(a, sample(), 7);
    const sha01 = "0101010101010101010101010101010101010101010101010101010101010101";
    const sha02 = "0202020202020202020202020202020202020202020202020202020202020202";
    const edits = [_][2][]const u8{
        .{ "channel stable", "channel beta" },
        .{ "version 1.2.0", "version 9.2.0" },
        .{ "published 2026-11-01", "published 2026-11-02" },
        .{ "expires 2026-11-15", "expires 2099-11-15" },
        .{ "asset linux-x86_64 https://example.org/", "asset linux-x86_64 https://evil.example/" },
        .{ "notes https://example.org/", "notes https://evil.example/" },
        .{ sha01, sha02 },
        .{ "asset macos-aarch64 https://example.org/schemify-1.2.0-macos-aarch64.tar.gz " ++
            sha01 ++ "\n", "" },
    };
    for (edits) |ed| {
        const at = std.mem.indexOf(u8, text, ed[0]).?;
        const edited = try std.mem.concat(a, u8, &.{ text[0..at], ed[1], text[at + ed[0].len ..] });
        var e: Error = undefined;
        try refused(.bad_signature, update.verify(edited, &.{key(1, 7)}, .stable, now, &e), &e);
    }
}

test "only trusted keys and the asked channel verify" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text = try signedText(arena.allocator(), sample(), 7);
    var e: Error = undefined;
    try refused(.bad_signature, update.verify(text, &.{key(1, 9)}, .stable, now, &e), &e);
    try refused(.{ .unknown_key = 1 }, update.verify(text, &.{key(2, 7)}, .stable, now, &e), &e);
    // This build's own list: its key 1 is the owner's, never the test's, and no other id is in it.
    try testing.expectEqual(1, update.keys.len);
    try refused(.bad_signature, update.verify(text, update.keys, .stable, now, &e), &e);
    try refused(.{ .unknown_key = 1 }, update.verify(text, &.{}, .stable, now, &e), &e);
    try refused(.wrong_channel, update.verify(text, &.{key(1, 7)}, .beta, now, &e), &e);
}

test "an expired manifest is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text = try signedText(arena.allocator(), sample(), 7);
    const last = @as(i64, signed.day("2026-11-15").?) * 86_400 + 86_399;
    var e: Error = undefined;
    _ = try update.verify(text, &.{key(1, 7)}, .stable, last, &e);
    const want: Error = .{ .expired = signed.day("2026-11-15").? };
    try refused(want, update.verify(text, &.{key(1, 7)}, .stable, last + 1, &e), &e);
}

test "rollback and offer rules" {
    const m = sample();
    var e: Error = undefined;
    const first = try update.decide(m, v("1.0.1"), null, &e);
    try testing.expectEqualDeep(update.Decision{ .offer = true, .mark = v("1.2.0") }, first);
    const again = try update.decide(m, v("1.0.1"), v("1.2.0"), &e);
    try testing.expectEqualDeep(update.Decision{ .offer = true, .mark = v("1.2.0") }, again);
    try refused(.{ .rollback = v("1.2.1") }, update.decide(m, v("1.0.1"), v("1.2.1"), &e), &e);
    const rises = try update.decide(m, v("1.0.1"), v("1.1.9"), &e);
    try testing.expectEqualDeep(v("1.2.0"), rises.mark);
    try testing.expect(!(try update.decide(m, v("1.2.0"), null, &e)).offer);
    try testing.expect(!(try update.decide(m, v("1.10.0"), null, &e)).offer);
    try testing.expect((try update.decide(m, v("1.1.99"), null, &e)).offer);
    var buf: [96]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{f}", .{Error{ .rollback = v("1.2.1") }});
    const want = "the manifest is older than 1.2.1, which this machine already saw";
    try testing.expectEqualStrings(want, text);
}

test "versions parse strictly" {
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("1.0.1", try std.fmt.bufPrint(&buf, "{f}", .{v("1.0.1")}));
    try testing.expect(Version.parse(update.running) != null);
    const bad = [_][]const u8{
        "1.0", "1.0.1.2", "1.0.01", "1.-1.0", "1.0.1-beta", "", "1..1", "v1.0.0", "1.0.4294967296",
    };
    for (bad) |s| try testing.expectEqual(@as(?Version, null), Version.parse(s));
    try testing.expectEqual(std.math.Order.gt, v("2.0.0").order(v("1.99.99")));
}

test "malformed manifests name their line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try signedText(a, sample(), 7);
    const cases = [_]struct { []const u8, []const u8, u32 }{
        .{ "schemify-update 1", "schemify-update 2", 1 },
        .{ "\n", "\r\n", 1 },
        .{ "channel stable", "channel nightly", 2 },
        .{ "version 1.2.0", "version 1.2", 3 },
        .{ "published 2026-11-01", "published 2026-13-01", 4 },
        .{ "expires 2026-11-15", "expires 2026-10-01", 5 },
        .{ "asset linux-x86_64 https", "asset linux-x86_64 http", 6 },
        .{ "asset linux-x86_64", "asset Linux", 6 },
        .{ "abababababababababababababababab", "ABABABABABABABABABABABABABABABAB", 6 },
        .{ "macos-aarch64", "aaa", 7 },
        .{ "notes https://", "notes ftp://", 8 },
        .{ "key 1", "key 256", 9 },
    };
    for (cases) |c| {
        const edited = try std.mem.replaceOwned(u8, a, text, c[0], c[1]);
        try testing.expectEqual(c[2], try line(edited));
    }
    const sig_at = std.mem.lastIndexOf(u8, text, "signature ").?;
    const short_sig = try std.mem.concat(a, u8, &.{ text[0..sig_at], "signature 00\n" });
    try testing.expectEqual(@as(u32, 10), try line(short_sig));
    const extra = try std.mem.concat(a, u8, &.{ text, "extra\n" });
    try testing.expectEqual(@as(u32, 11), try line(extra));
    var no_assets: std.ArrayList(u8) = .empty;
    var rows = std.mem.splitScalar(u8, text[0 .. text.len - 1], '\n');
    while (rows.next()) |r| {
        if (std.mem.startsWith(u8, r, "asset ")) continue;
        try no_assets.appendSlice(a, r);
        try no_assets.append(a, '\n');
    }
    try testing.expectEqual(@as(u32, 6), try line(no_assets.items));
    const big = try a.alloc(u8, text.len + update.text_max);
    @memcpy(big[0..text.len], text);
    @memset(big[text.len..], ' ');
    try testing.expectEqual(@as(u32, 1), try line(big));
}

fn line(text: []const u8) !u32 {
    var e: Error = undefined;
    try testing.expectError(error.Refused, update.verify(text, &.{key(1, 7)}, .stable, now, &e));
    return switch (e) {
        .malformed => |m| m.line,
        else => error.TestUnexpectedResult,
    };
}

fn fixture(name: []const u8) ![]u8 {
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "tests/fixtures/signed/{s}", .{name});
    const cwd = std.Io.Dir.cwd();
    return cwd.readFileAlloc(std.testing.io, path, testing.allocator, .limited(1 << 24));
}

fn verdict(w: *std.Io.Writer, text: []const u8, at: i64) !void {
    var e: Error = undefined;
    const m = update.verify(text, &.{key(1, 7)}, .stable, at, &e) catch
        return w.print("err {f}", .{e});
    try m.body(w);
}

test "golden: the recorded manifest cases and generated texts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try fixture("cases.txt");
    defer testing.allocator.free(all);
    var w: std.Io.Writer.Allocating = .init(a);
    var at: usize = 0;
    var n: u32 = 0;
    while (at < all.len) {
        const head_end = std.mem.indexOfScalarPos(u8, all, at, '\n').?;
        var h = std.mem.splitScalar(u8, all[at..head_end], ' ');
        _ = h.next();
        const kind = h.next().?;
        const when = try std.fmt.parseInt(i64, h.next().?, 10);
        const len = try std.fmt.parseInt(usize, h.next().?, 10);
        const text = all[head_end + 1 ..][0..len];
        const want_head = head_end + 1 + len + 1;
        const want_end = std.mem.indexOfScalarPos(u8, all, want_head, '\n').?;
        const want_len = try std.fmt.parseInt(usize, all[want_head + "want ".len .. want_end], 10);
        const want = all[want_end + 1 ..][0..want_len];
        at = want_end + 1 + want_len + 1;
        if (!std.mem.eql(u8, kind, "manifest")) continue;
        w.clearRetainingCapacity();
        try verdict(&w.writer, text, when);
        try testing.expectEqualStrings(want, w.written());
        n += 1;
    }
    try testing.expect(n > 40);
    try generated(a);
    try versions();
}

fn generated(a: std.mem.Allocator) !void {
    const gen = try fixture("generated.txt");
    defer testing.allocator.free(gen);
    const base = try fixture("manifest.txt");
    defer testing.allocator.free(base);
    var w: std.Io.Writer.Allocating = .init(a);
    var rows = std.mem.splitScalar(u8, gen, '\n');
    var n: u32 = 0;
    while (rows.next()) |row| {
        const prefix = "prefix manifest.txt ";
        const pad = "manifest-pad ";
        const is_prefix = std.mem.startsWith(u8, row, prefix);
        if (!is_prefix and !std.mem.startsWith(u8, row, pad)) continue;
        const from = if (is_prefix) prefix.len else pad.len;
        const sp = std.mem.indexOfScalarPos(u8, row, from, ' ').?;
        const len = try std.fmt.parseInt(usize, row[from..sp], 10);
        const text = if (is_prefix) base[0..len] else blk: {
            const t = try a.alloc(u8, len);
            @memcpy(t[0..base.len], base);
            @memset(t[base.len..], ' ');
            break :blk t;
        };
        w.clearRetainingCapacity();
        try verdict(&w.writer, text, now);
        try testing.expectEqualStrings(row[sp + 1 ..], w.written());
        n += 1;
    }
    try testing.expect(n > 400);
}

fn versions() !void {
    const enc = try fixture("encodings.txt");
    defer testing.allocator.free(enc);
    var rows = std.mem.splitScalar(u8, enc, '\n');
    var n: u32 = 0;
    while (rows.next()) |row| {
        if (!std.mem.startsWith(u8, row, "version ")) continue;
        var f = std.mem.splitScalar(u8, row["version ".len..], ' ');
        const hex = f.next().?;
        var raw: [32]u8 = undefined;
        const s = try std.fmt.hexToBytes(raw[0 .. hex.len / 2], hex);
        const want = f.next().?;
        var buf: [40]u8 = undefined;
        const parsed = Version.parse(s);
        const got = if (parsed) |ver| try std.fmt.bufPrint(&buf, "{f}", .{ver}) else "none";
        try testing.expectEqualStrings(want, got);
        n += 1;
    }
    try testing.expect(n == 17);
}

test "running is build.zig.zon's version" {
    try testing.expectEqualStrings(build_options.version, update.running);
}
