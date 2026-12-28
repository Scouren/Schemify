//! `pack mirror`: a signed
//! index on `file://` with a wasm asset, a README and a git release, mirrored by `mirror`. Oracles:
//! the mirrored index byte for byte and still verifying, each asset's sha256 and commit, the policy
//! lines, a tampered asset refused with no index written.

const std = @import("std");
const testing = std.testing;
const t = @import("test_store.zig");
const ops = @import("store_ops.zig");
const store = ops.store;
const Job = @import("mirror.zig").Job;

fn now() i64 {
    return std.Io.Clock.real.now(testing.io).toSeconds();
}

fn git(w: *t.World, dir: []const u8, args: []const []const u8) ![]const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(w.a(), &.{
        "git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false",
    });
    try argv.appendSlice(w.a(), args);
    return (try ops.packages.git.output(&w.ctx, w.a(), argv.items)).ok;
}

/// The source site: `src/pkg/sizer.wasm`, `src/pkg/README.md`, a theme repository and the
/// signed index naming them. Returns the index URL.
fn source(w: *t.World) ![]const u8 {
    const a = w.a();
    const wasm = "\x00asm\x01\x00\x00\x00";
    const wasm_url = try w.write("src/pkg/sizer.wasm", wasm);
    const readme_url = try w.write("src/pkg/README.md", "# Sizer\n");
    const repo_url = try w.write(
        "src/paper/schemify.project",
        "theme paper light path t.records\n",
    );
    const repo = w.path("src/paper");
    _ = try git(w, repo, &.{ "init", "-q" });
    _ = try git(w, repo, &.{ "add", "." });
    _ = try git(w, repo, &.{ "commit", "-q", "-m", "paper" });
    const commit = try git(w, repo, &.{ "rev-parse", "HEAD" });
    const body = try std.fmt.allocPrint(a, "schemify-index 1\nserial 4\npublished 2026-11-01\n" ++
        "expires 9999-12-31\nentry paper\npublisher openfat\nkind theme\nlicense MIT\n" ++
        "categories light\nsummary Light.\nreadme\nrelease 1.0.0 git {s} {s}\n" ++
        "entry sizer\npublisher openfat\nkind plugin\nlicense MIT\ncategories sizing\n" ++
        "summary Sizing.\nreadme {s}\nrelease 0.5.0 url {s} {s}\n" ++
        "grant read_project Reads the cells it sizes\nkey 1\n", .{
        repo_url[0 .. repo_url.len - "/schemify.project".len], commit,
        readme_url,                                            wasm_url,
        &ops.packages.sha256Hex(wasm),
    });
    return w.write("src/index", try t.sign(a, 13, body));
}

test "the mirror copies the index verbatim and every asset it lists" {
    var w: t.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    const index_url = try source(&w);
    const out = w.path("mirror");
    const base = try std.fmt.allocPrint(a, "file://{s}", .{out});
    const m = (try ops.mirror(&w.ctx, a, .{
        .index_url = index_url,
        .keys = &.{t.key(13)},
        .out = out,
        .base = base,
        .now = now(),
    })).ok;
    try testing.expectEqual(@as(usize, 3), m.files);
    try testing.expectEqualStrings("9999-12-31", &m.expires);
    const copied = try w.read("mirror/index");
    try testing.expectEqualStrings(try w.read("src/index"), copied);
    var e: store.Error = undefined;
    const index = try store.verify(a, copied, &.{t.key(13)}, now(), &e);
    try testing.expectEqual(@as(usize, 2), m.policy.len);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "force store_index \"{s}/index\"", .{base}),
        m.policy[0],
    );
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "mirror file:/// {s}/files/local/", .{base}),
        m.policy[1],
    );
    const sizer = index.entry("sizer").?;
    const wasm_path = sizer.releases[0].fetch.url.url["file:///".len..];
    const got = try w.read(try std.fs.path.join(a, &.{ "mirror/files/local", wasm_path }));
    try testing.expectEqualStrings("\x00asm\x01\x00\x00\x00", got);
    const paper = index.entry("paper").?;
    const g = paper.releases[0].fetch.git;
    const mirrored = try std.fs.path.join(a, &.{ out, "files/local", g.url["file:///".len..] });
    _ = try git(
        &w,
        mirrored,
        &.{ "cat-file", "-e", try std.fmt.allocPrint(a, "{s}^{{commit}}", .{g.commit}) },
    );
    _ = (try ops.mirror(&w.ctx, a, .{
        .index_url = index_url,
        .keys = &.{t.key(13)},
        .out = out,
        .base = base,
        .now = now(),
    })).ok;
}

test "a tampered asset or an untrusted index writes no index" {
    var w: t.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    const index_url = try source(&w);
    const out = w.path("mirror");
    const base = try std.fmt.allocPrint(a, "file://{s}", .{out});
    const e1 = (try ops.mirror(&w.ctx, a, .{
        .index_url = index_url,
        .keys = &.{t.key(14)},
        .out = out,
        .base = base,
        .now = now(),
    })).err;
    try testing.expect(t.has(e1, "signature"));
    _ = try w.write("src/pkg/sizer.wasm", "evil");
    const e2 = (try ops.mirror(&w.ctx, a, .{
        .index_url = index_url,
        .keys = &.{t.key(13)},
        .out = out,
        .base = base,
        .now = now(),
    })).err;
    try testing.expect(t.has(e2, "sha256"));
    try testing.expect(!ops.platform.fs.exists(testing.io, w.path("mirror/index")));
}

test "a program release mirrors its archive, its build and its source, each pinned" {
    var w: t.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    const archive_url = try w.write("src/hello/hello.tar", "archive");
    const build_url = try w.write("src/hello/hello-build.tar", "prebuilt");
    const source_url = try w.write("src/hello/hello-src.tar", "source");
    const body = try std.fmt.allocPrint(a, "schemify-index 1\nserial 5\npublished 2026-11-01\n" ++
        "expires 9999-12-31\nentry hello\npublisher scouren\nkind tool\nlicense MIT\n" ++
        "categories simulation\nsummary A program.\nreadme\nrelease 1.0.0 url {s} {s}\n" ++
        "build {s}-{s} {s} {s}\nsource {s} {s}\ngrant spawn:hello Runs hello\nkey 1\n", .{
        archive_url,    &ops.packages.sha256Hex("archive"),
        ops.program.OS, ops.program.ARCH,
        build_url,      &ops.packages.sha256Hex("prebuilt"),
        source_url,     &ops.packages.sha256Hex("source"),
    });
    const index_url = try w.write("src/index", try t.sign(a, 13, body));
    const out = w.path("mirror");
    const job: Job = .{
        .index_url = index_url,
        .keys = &.{t.key(13)},
        .out = out,
        .base = try std.fmt.allocPrint(a, "file://{s}", .{out}),
        .now = now(),
    };
    const m = (try ops.mirror(&w.ctx, a, job)).ok;
    try testing.expectEqual(@as(usize, 3), m.files);
    const wanted = [_][2][]const u8{
        .{ archive_url, "archive" }, .{ build_url, "prebuilt" }, .{ source_url, "source" },
    };
    for (wanted) |f| {
        const at = try std.fs.path.join(a, &.{ out, "files/local", f[0]["file:///".len..] });
        try testing.expectEqualStrings(f[1], try w.read(at["/".len + w.root.len ..]));
    }
    // A build or a source archive that is not the pinned one refuses the run, index unwritten.
    try std.Io.Dir.cwd().deleteTree(testing.io, out);
    _ = try w.write("src/hello/hello-build.tar", "evil");
    const e1 = (try ops.mirror(&w.ctx, a, job)).err;
    try testing.expect(t.has(e1, "hello-build.tar") and t.has(e1, "sha256"));
    _ = try w.write("src/hello/hello-build.tar", "prebuilt");
    _ = try w.write("src/hello/hello-src.tar", "evil");
    const e2 = (try ops.mirror(&w.ctx, a, job)).err;
    try testing.expect(t.has(e2, "hello-src.tar") and t.has(e2, "sha256"));
    try testing.expect(!ops.platform.fs.exists(testing.io, w.path("mirror/index")));
}
