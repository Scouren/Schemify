//! `store_sign keygen <secret-file>` | `store_sign index <secret-file> <key-id> <repo> <out>
//! <base-url> <serial> <published> <expires>`: the owner's store key and the signed index
//! (`interactor/store/publish.zig`), run by tools/owner/store-publish. And `store_sign manifest
//! <secret-file> <key-id> <version> <published> <expires> <notes-url> <platform> <url> <sha256>`:
//! the signed stable update manifest (tools/owner/release), on stdout. `store_sign trusted
//! <secret-file> <key-id>`: 0 when apps trust an index this key signs. Never shipped.

const std = @import("std");
const ops = @import("interactor/store/store_ops.zig");
const signed = @import("entity/signed/signed.zig");
const update = @import("entity/update/manifest.zig");

/// Runs the command; 0 done, 1 refused, 2 usage.
pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len == 3 and std.mem.eql(u8, args[1], "keygen")) return keygen(init.io, args[2]);
    if (args.len == 4 and std.mem.eql(u8, args[1], "trusted")) {
        const seed = (try secret(init.io, a, args[2])) orelse return 2;
        if (try listed(seed, args[3], ops.store.KEYS)) return 0;
        std.debug.print("store_sign: {s} is not the app's store key {s}: every app would " ++
            "refuse what it signs\n", .{ args[2], args[3] });
        return 1;
    }
    if (args.len == 11 and std.mem.eql(u8, args[1], "manifest")) {
        return manifest(init.io, a, args[2..]);
    }
    if (args.len != 10 or !std.mem.eql(u8, args[1], "index")) {
        std.debug.print("usage: store_sign keygen <secret-file>\n" ++
            "       store_sign index <secret-file> " ++
            "<key-id> <repo> <out> <base-url> <serial> <published> <expires>\n" ++
            "       store_sign manifest <secret-file> <key-id> <version> <published> <expires> " ++
            "<notes-url> <platform> <url> <sha256>\n" ++
            "       store_sign trusted <secret-file> <key-id>\n", .{});
        return 2;
    }
    const ctx: ops.Context = .{ .io = init.io, .gpa = init.gpa, .environ = init.environ_map };
    const seed = (try secret(init.io, a, args[2])) orelse return 2;
    const r = try ops.publish_mod.publish(&ctx, a, .{
        .seed = seed,
        .key = std.fmt.parseInt(u8, args[3], 10) catch 0,
        .repo = args[4],
        .out = args[5],
        .base = args[6],
        .serial = std.fmt.parseInt(u64, args[7], 10) catch 0,
        .published = args[8],
        .expires = args[9],
    });
    switch (r) {
        .ok => |d| std.debug.print(
            "{d} entries, {d} files, {d} revoked, key {s}\n",
            .{ d.entries, d.files, d.revoked, args[3] },
        ),
        .err => |e| {
            std.debug.print("store_sign: {s}\n", .{e});
            return 1;
        },
    }
    return 0;
}

/// A new private key in `file` (mode 0600, never over an existing one); its public half printed.
fn keygen(io: std.Io, file: []const u8) !u8 {
    var seed: [32]u8 = undefined;
    try io.randomSecure(&seed);
    const pair = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
    const f = std.Io.Dir.cwd().createFile(
        io,
        file,
        .{ .exclusive = true, .permissions = .fromMode(0o600) },
    ) catch |e| {
        std.debug.print(
            "store_sign: {s}: {t} (an existing key is never overwritten)\n",
            .{ file, e },
        );
        return 2;
    };
    defer f.close(io);
    try f.writeStreamingAll(io, &std.fmt.bytesToHex(seed, .lower));
    std.debug.print("public {s}\n", .{&std.fmt.bytesToHex(pair.public_key.toBytes(), .lower)});
    return 0;
}

/// Whether the app's `keys` hold the public half of `seed` under `id`.
fn listed(seed: [32]u8, id: []const u8, keys: anytype) !bool {
    const pair = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
    const n = std.fmt.parseInt(u8, id, 10) catch return false;
    for (keys) |k| {
        if (k.id == n and std.mem.eql(u8, &k.public, &pair.public_key.toBytes())) return true;
    }
    return false;
}

/// The private key in `file`; null (and said) when it does not read.
fn secret(io: std.Io, a: std.mem.Allocator, file: []const u8) !?[32]u8 {
    const text = std.Io.Dir.cwd().readFileAlloc(io, file, a, .limited(256)) catch |e| {
        std.debug.print("store_sign: {s}: {t}\n", .{ file, e });
        return null;
    };
    return signed.unhex(32, std.mem.trim(u8, text, &std.ascii.whitespace)) orelse {
        std.debug.print("store_sign: {s}: not 64 hex digits\n", .{file});
        return null;
    };
}

/// Prints the signed stable manifest of `args` (the header's words after the verb), only when the
/// app's own verifier accepts it on its last valid day and reads every field back as given.
fn manifest(io: std.Io, a: std.mem.Allocator, args: []const [:0]const u8) !u8 {
    const seed = (try secret(io, a, args[0])) orelse return 2;
    const pair = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
    const id = std.fmt.parseInt(u8, args[1], 10) catch 0;
    if (id == 0) {
        std.debug.print("store_sign: {s}: a key id is 1 to 255\n", .{args[1]});
        return 2;
    }
    if (!try listed(seed, args[1], update.keys)) {
        std.debug.print("store_sign: {s} is not the app's update key {s}: every app would " ++
            "refuse what it signs\n", .{ args[0], args[1] });
        return 1;
    }
    var w: std.Io.Writer.Allocating = .init(a);
    try w.writer.print("schemify-update 1\nchannel stable\nversion {s}\npublished {s}\n" ++
        "expires {s}\nasset {s} {s} {s}\nnotes {s}\nkey {d}\n", .{
        args[2], args[3], args[4], args[6], args[7], args[8], args[5], id,
    });
    const body = w.written();
    const text = signed.sign(pair, body, try a.alloc(u8, body.len + 139));
    const key: update.Key = .{ .id = id, .public = pair.public_key.toBytes() };
    var e: update.Error = undefined;
    // Day 0 is before every expiry; the freeze check is the app's, on the day it reads this.
    const m = update.verify(text, &.{key}, .stable, 0, &e) catch {
        std.debug.print("store_sign: {f}\n", .{e});
        return 1;
    };
    var back: std.Io.Writer.Allocating = .init(a);
    try m.body(&back.writer);
    if (!std.mem.eql(u8, back.written(), body)) {
        std.debug.print("store_sign: a field is not in its one written form\n", .{});
        return 1;
    }
    try std.Io.File.stdout().writeStreamingAll(io, text);
    return 0;
}
