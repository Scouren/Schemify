//! Tests for `signed`: the four unit tests, then goldens (tests/fixtures/signed/PROVENANCE):
//! `encodings.txt` (base64, day, ymd, today, unhex) and `checks.txt` (strict ed25519: low-order and
//! non-canonical keys and R, non-canonical S).

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const signed = @import("signed.zig");
const Lines = signed.Lines;
const Ed25519 = std.crypto.sign.Ed25519;

fn pair(seed: u8) Ed25519.KeyPair {
    return Ed25519.KeyPair.generateDeterministic(@splat(seed)) catch unreachable;
}

fn fixture(name: []const u8) ![]u8 {
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "tests/fixtures/signed/{s}", .{name});
    const cwd = std.Io.Dir.cwd();
    return cwd.readFileAlloc(std.testing.io, path, testing.allocator, .limited(1 << 24));
}

fn unhexAlloc(s: []const u8) ![]u8 {
    assert(s.len % 2 == 0);
    const out = try testing.allocator.alloc(u8, s.len / 2);
    _ = try std.fmt.hexToBytes(out, s);
    return out;
}

test "days and dates invert each other" {
    try testing.expectEqual(@as(?i32, 0), signed.day("1970-01-01"));
    try testing.expectEqual(@as(?i32, 11_017), signed.day("2000-03-01"));
    try testing.expectEqualStrings("2024-02-29", &signed.ymd(signed.day("2024-02-29").?));
    try testing.expectEqual(@as(?i32, null), signed.day("2100-02-29"));
    try testing.expectEqual(@as(?i32, null), signed.day("1969-12-31"));
    try testing.expectEqual(@as(?i32, null), signed.day("2026-+1-01"));
    var z: i32 = 0;
    while (z < 73_000) : (z += 1) {
        try testing.expectEqual(@as(?i32, z), signed.day(&signed.ymd(z)));
    }
    try testing.expectEqual(@as(i32, 0), signed.today(86_399));
    try testing.expectEqual(@as(i32, -1), signed.today(-1));
}

test "lines read in order and name the line" {
    var l: Lines = .init("a 1\nb\nkey 3\nsignature x\n");
    try testing.expectEqualStrings("1", try l.field("a"));
    try testing.expect(l.peek("b"));
    try testing.expect(!l.peek("a"));
    try testing.expectEqualStrings("", try l.field("b"));
    try testing.expectError(error.Malformed, l.signedTail());
    try testing.expectEqualDeep(signed.Malformed{ .line = 4, .what = "signature" }, l.bad);
    l = .init("ab 1\n");
    try testing.expectError(error.Malformed, l.field("a"));
    try testing.expectEqualDeep(signed.Malformed{ .line = 1, .what = "a" }, l.bad);
    l = .init("a 1\r\n");
    try testing.expectError(error.Malformed, l.field("a"));
    try testing.expectEqualDeep(signed.Malformed{ .line = 1, .what = "a" }, l.bad);
    try testing.expectEqual(@as(?[1]u8, null), signed.unhex(1, "Ab"));
    try testing.expectEqual(@as(?[2]u8, .{ 0, 255 }), signed.unhex(2, "00ff"));
}

test "hex matches format for every byte and inverts" {
    var b: u8 = 0;
    while (true) : (b += 1) { // bound: 256 bytes, ends at 255
        var out: [2]u8 = undefined;
        var want: [2]u8 = undefined;
        _ = try std.fmt.bufPrint(&want, "{x:0>2}", .{b});
        try testing.expectEqualStrings(&want, signed.hex(&.{b}, &out));
        try testing.expectEqual(@as(?[1]u8, .{b}), signed.unhex(1, &out));
        if (b == 255) break;
    }
    try testing.expectEqualStrings("", signed.hex(&.{}, &.{}));
}

test "base64 matches rfc 4648 vectors" {
    const vectors = [_][2][]const u8{
        .{ "", "" },               .{ "f", "Zg==" },        .{ "fo", "Zm8=" },
        .{ "foo", "Zm9v" },        .{ "foob", "Zm9vYg==" }, .{ "fooba", "Zm9vYmE=" },
        .{ "foobar", "Zm9vYmFy" },
    };
    var buf: [16]u8 = undefined;
    for (vectors) |v| {
        const n = signed.b64Len(v[0].len, .standard_padded);
        try testing.expectEqualStrings(v[1], signed.b64(v[0], .standard_padded, buf[0..n]));
        const bare = std.mem.trimEnd(u8, v[1], "=");
        const m = signed.b64Len(v[0].len, .url_unpadded);
        try testing.expectEqualStrings(bare, signed.b64(v[0], .url_unpadded, buf[0..m]));
    }
    const fb = [_]u8{ 0xfb, 0xff };
    try testing.expectEqualStrings("+/8=", signed.b64(&fb, .standard_padded, buf[0..4]));
    try testing.expectEqualStrings("-_8", signed.b64(&fb, .url_unpadded, buf[0..3]));
}

test "signed files verify" {
    const key = pair(7);
    var buf: [256]u8 = undefined;
    const text = signed.sign(key, "a 1\nkey 3\n", &buf);
    var l: Lines = .init(text);
    try testing.expectEqualStrings("1", try l.field("a"));
    const t = try l.signedTail();
    const keys = [_]signed.Key{.{ .id = t.key, .public = key.public_key.toBytes() }};
    try signed.check(&keys, 3, t.body, &t.signature);
    const edited = signed.check(&keys, 3, "a 2\nkey 3\n", &t.signature);
    try testing.expectError(error.BadSignature, edited);
}

test "parseDec follows Rust's str::parse" {
    try testing.expectEqual(@as(?u8, 7), signed.parseDec(u8, "+007"));
    try testing.expectEqual(@as(?u8, null), signed.parseDec(u8, "-0"));
    try testing.expectEqual(@as(?u8, null), signed.parseDec(u8, "1_0"));
    try testing.expectEqual(@as(?u8, null), signed.parseDec(u8, "256"));
    try testing.expectEqual(@as(?u8, null), signed.parseDec(u8, "+"));
    try testing.expectEqual(@as(?u8, null), signed.parseDec(u8, ""));
    try testing.expectEqual(@as(?i64, 0), signed.parseDec(i64, "-0"));
    try testing.expectEqual(@as(?i64, null), signed.parseDec(i64, "--1"));
    const min = signed.parseDec(i64, "-9223372036854775808");
    try testing.expectEqual(@as(?i64, std.math.minInt(i64)), min);
    try testing.expectEqual(@as(?u32, null), signed.parseDec(u32, "0x19"));
}

test "golden: encodings, days and versions-free helpers match the golden" {
    const text = try fixture("encodings.txt");
    defer testing.allocator.free(text);
    var rows = std.mem.splitScalar(u8, text, '\n');
    var n: u32 = 0;
    while (rows.next()) |row| {
        if (row.len == 0) continue;
        var w = std.mem.splitScalar(u8, row, ' ');
        const kind = w.next().?;
        if (std.mem.eql(u8, kind, "b64")) {
            try goldenB64(w.next().?, w.next().?, w.next().?);
        } else if (std.mem.eql(u8, kind, "day")) {
            const s = try unhexAlloc(w.next().?);
            defer testing.allocator.free(s);
            const want = w.next().?;
            const got = signed.day(s);
            if (std.mem.eql(u8, want, "none")) try testing.expectEqual(@as(?i32, null), got) else {
                try testing.expectEqual(try std.fmt.parseInt(i32, want, 10), got.?);
            }
        } else if (std.mem.eql(u8, kind, "ymd")) {
            const z = try std.fmt.parseInt(i32, w.next().?, 10);
            try testing.expectEqualStrings(w.next().?, &signed.ymd(z));
        } else if (std.mem.eql(u8, kind, "today")) {
            const now = try std.fmt.parseInt(i64, w.next().?, 10);
            try testing.expectEqual(try std.fmt.parseInt(i32, w.next().?, 10), signed.today(now));
        } else if (std.mem.eql(u8, kind, "unhex1")) {
            const s = try unhexAlloc(w.next().?);
            defer testing.allocator.free(s);
            const want = w.next().?;
            const got = signed.unhex(1, s);
            if (std.mem.eql(u8, want, "none")) try testing.expect(got == null) else {
                var out: [2]u8 = undefined;
                try testing.expectEqualStrings(want, signed.hex(&got.?, &out));
            }
        } else continue; // version and clock rows belong to update and licence
        n += 1;
    }
    try testing.expect(n > 300);
}

fn goldenB64(input_hex: []const u8, std_want: []const u8, url_want: []const u8) !void {
    const bytes = try unhexAlloc(input_hex);
    defer testing.allocator.free(bytes);
    var buf: [64]u8 = undefined;
    const n = signed.b64Len(bytes.len, .standard_padded);
    try testing.expectEqualStrings(std_want, signed.b64(bytes, .standard_padded, buf[0..n]));
    const m = signed.b64Len(bytes.len, .url_unpadded);
    try testing.expectEqualStrings(url_want, signed.b64(bytes, .url_unpadded, buf[0..m]));
}

test "golden: strict ed25519 agrees with dalek's verify_strict" {
    const text = try fixture("checks.txt");
    defer testing.allocator.free(text);
    var rows = std.mem.splitScalar(u8, text, '\n');
    var n: u32 = 0;
    while (rows.next()) |row| {
        if (row.len == 0) continue;
        var w = std.mem.splitScalar(u8, row, ' ');
        try testing.expectEqualStrings("check", w.next().?);
        const id = try std.fmt.parseInt(u8, w.next().?, 10);
        const public = signed.unhex(32, w.next().?).?;
        const sig = signed.unhex(64, w.next().?).?;
        const body = try unhexAlloc(w.next().?);
        defer testing.allocator.free(body);
        const want = w.rest();
        const keys = [_]signed.Key{.{ .id = 1, .public = public }};
        var got_buf: [32]u8 = undefined;
        const got = if (signed.check(&keys, id, body, &sig)) |_| "ok" else |e| switch (e) {
            error.UnknownKey => try std.fmt.bufPrint(&got_buf, "unknown-key {d}", .{id}),
            error.BadSignature => "bad-signature",
        };
        testing.expectEqualStrings(want, got) catch |e| {
            std.debug.print("row: {s}\n", .{row});
            return e;
        };
        n += 1;
    }
    try testing.expect(n > 100);
}
