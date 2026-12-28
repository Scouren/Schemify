//! Publishing: a checkout of `file://` listings signed with a key made in the test, read back
//! by the app's own fetch; a file swapped after listing writes nothing.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const ops = @import("store_ops.zig");
const publish = ops.publish_mod;

const BAD_COMMIT = "c78ff328585c6f98bf852c6685945255244fe315";
const WASM = "\x00asm\x01\x00\x00\x00";
/// A 256 x 256 PNG's header is all the checks read.
const ICON = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR" ++
    "\x00\x00\x01\x00\x00\x00\x01\x00\x08\x06\x00\x00\x00";

fn sha(b: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(b, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

test "a checkout publishes checked copies the app reads; a swapped file writes nothing" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env = try t.environ.createMap(t.allocator);
    defer env.deinit();
    const ctx: ops.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &env };
    try tmp.dir.createDirPath(t.io, "repo/packages");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "hello.wasm", .data = WASM });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "icon.png", .data = ICON });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "README.md", .data = "# Hi\n\n![a](icon.png)\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "x86.tar.gz", .data = "an archive" });
    const plugin = try std.fmt.allocPrint(a,
        \\entry hello
        \\publisher acme
        \\kind plugin
        \\license MIT
        \\categories docs
        \\summary Says hello.
        \\readme file://{0s}/README.md
        \\icon file://{0s}/icon.png {1s}
        \\image file://{0s}/icon.png {1s}
        \\release 1.1.0 url file://{0s}/hello.wasm {2s}
        \\release 1.0.0 git https://example.org/hello 0123456789012345678901234567890123456789
        \\
    , .{ root, &sha(ICON), &sha(WASM) });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "repo/packages/hello", .data = plugin });
    const program = try std.fmt.allocPrint(a,
        \\entry sim
        \\publisher acme
        \\kind tool
        \\license MIT
        \\categories simulation
        \\summary A native program.
        \\readme
        \\release 1.0.0 url file://{0s}/x86.tar.gz {1s}
        \\build linux-x86_64 file://{0s}/x86.tar.gz {1s}
        \\
    , .{ root, &sha("an archive") });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "repo/packages/sim", .data = program });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "repo/revoked", .data = &sha("bad build") ++ "\n" ++ BAD_COMMIT ++ "\n" ++ BAD_COMMIT ++ "\n" });
    var job: publish.Job = .{
        .seed = @splat(7),
        .key = 2,
        .repo = try std.fs.path.join(a, &.{ root, "repo" }),
        .out = try std.fs.path.join(a, &.{ root, "site" }),
        .base = try std.fmt.allocPrint(a, "file://{s}/site/", .{root}),
        .serial = 5,
        .published = "2026-11-30",
        .expires = "2026-12-30",
    };
    const done = (try publish.publish(&ctx, a, job)).ok;
    try t.expectEqual(2, done.entries);
    try t.expectEqual(2, done.revoked);

    const pair = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(job.seed);
    const keys = [_]ops.store.Key{.{ .id = 2, .public = pair.public_key.toBytes() }};
    const url = try std.fmt.allocPrint(a, "file://{s}/site/index", .{root});
    const index = (try ops.fetch(&ctx, a, url, &keys, null, 1_796_083_200)).ok; // 2026-12-01
    try t.expectEqual(1, index.revoked.len);
    try t.expectEqualStrings(BAD_COMMIT, &std.fmt.bytesToHex(index.revoked_commits[0], .lower));
    const hello = index.entry("hello").?;
    const asset = try std.fmt.allocPrint(a, "file://{s}/site/assets/{s}", .{ root, &sha(WASM) });
    try t.expectEqualStrings(asset, hello.releases[0].fetch.url.url);
    try t.expectEqualStrings("https://example.org/hello", hello.releases[1].fetch.git.url);
    const page = (try ops.readmeWith(&ctx, a, hello.readme.?, hello.shown.images)).ok;
    try t.expectEqual(1, page.used.len); // the README's image is the listed copy
    const build = index.entry("sim").?.releases[0].builds[0];
    try t.expect(std.mem.startsWith(u8, build.url, job.base));

    // The module swapped after it was listed: refused by name, and nothing is written.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "hello.wasm", .data = WASM ++ "evil" });
    job.out = try std.fs.path.join(a, &.{ root, "site2" });
    const why = (try publish.publish(&ctx, a, job)).err;
    try t.expect(std.mem.indexOf(u8, why, "sha256 is not the listing's") != null);
    try t.expect(!ops.platform.fs.exists(t.io, job.out));
    // A revocation that is no sha256 and no commit stops the publish: it would revoke nothing.
    for ([_][]const u8{ BAD_COMMIT[0..39], "v1.2.0", BAD_COMMIT ++ "a" }) |typo| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "repo/revoked", .data = typo });
        try tmp.dir.writeFile(t.io, .{ .sub_path = "hello.wasm", .data = WASM });
        const no = (try publish.publish(&ctx, a, job)).err;
        try t.expect(std.mem.indexOf(u8, no, "no sha256 and no git commit") != null);
    }
    job.key = 0;
    try t.expect((try publish.publish(&ctx, a, job)) == .err);
}
