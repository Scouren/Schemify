//! Expected format strings, copied verbatim.

const std = @import("std");
const testing = std.testing;
const pk = @import("packages.zig");
const u = @import("test_util.zig");
const World = u.World;
const spec = u.spec;

test "an index spec installs its pinned url fetch and says its version" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.write("served.wasm", "store module");
    const url = try std.fmt.allocPrint(w.a(), "file://{s}", .{w.path("served.wasm")});
    const sha = pk.sha256Hex("store module");
    const fetch: pk.Source = .{ .url = .{ .url = url, .sha256 = &sha } };
    const s = spec(
        "eye",
        .{ .index = .{ .version = "1.4.0", .fetch = &fetch } },
    );
    const p = w.paths();
    const r = try pk.sync(&w.ctx, w.a(), &.{s}, &p);
    try u.expectFailed(r, 0);
    try testing.expectEqualStrings("eye: downloaded 1.4.0", r.lines.items[0]);
    try testing.expectEqualStrings(
        w.row("eye", "index", url, "store module"),
        (try w.lockRows(&p))[0],
    );
    const again = try pk.sync(&w.ctx, w.a(), &.{s}, &p);
    try testing.expectEqualStrings("eye: ok 1.4.0", again.lines.items[0]);
}

test "a theme record: id, file inside the package, never through a link" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const p = w.paths();
    try w.write("t/dark.records", "x");
    try w.write("t/schemify.project", "theme night dark path dark.records\n");
    const s = spec("t", .{ .path = w.path("t") });
    const got = (try pk.locate(&w.ctx, w.a(), &s, &p)).ok;
    try testing.expectEqualStrings("night", got.theme.?);
    try testing.expectEqual(0, got.grants.len);
    try w.write("t/schemify.project", "theme night dim path dark.records\n");
    const shape = (try pk.locate(&w.ctx, w.a(), &s, &p)).err;
    try testing.expect(
        u.has(shape, "the theme record must be `theme <id> <dark|light> path <file>`"),
    );
    try w.write("t/schemify.project", "theme night dark path ../x\n");
    const climb = (try pk.locate(&w.ctx, w.a(), &s, &p)).err;
    try testing.expect(u.has(climb, "theme `night`: a word id and a file inside the package"));
    try w.write("t/schemify.project", "theme night dark path none.records\n");
    const none = (try pk.locate(&w.ctx, w.a(), &s, &p)).err;
    try testing.expect(u.has(none, "theme `night`: none.records does not exist in the package"));
    try w.write("outside.records", "y");
    try std.Io.Dir.cwd().symLink(u.io, w.path("outside.records"), w.path("t/link.records"), .{});
    try w.write("t/schemify.project", "theme night dark path link.records\n");
    const link = (try pk.locate(&w.ctx, w.a(), &s, &p)).err;
    try testing.expect(u.has(link, "theme `night`: link.records leads outside the package"));
}

test "a file package already unpacked at its pin is not read again" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const sha = pk.sha256Hex("whatever");
    try w.write("data/pack/opamp/.package-sha256", &sha);
    try w.write("data/pack/opamp/opamp.wasm", "\x00asm");
    const s = spec(
        "opamp",
        .{ .file = .{ .path = w.path("gone.schemify-plugin"), .sha256 = &sha } },
    );
    const p = w.paths();
    const r = try pk.sync(&w.ctx, w.a(), &.{s}, &p);
    try u.expectFailed(r, 0);
    try testing.expectEqualStrings("opamp: ok", r.lines.items[0]);
}

test "bundle url and path members, and a cached name that is not a file name" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    const hello = try std.Io.Dir.cwd().readFileAlloc(
        u.io,
        "tests/fixtures/plugin/hello.wasm",
        a,
        .unlimited,
    );
    try w.write("dev/dev.wasm", hello);
    try w.write("dev/schemify.project", "schemify 1 project\n\nplugin dev path dev.wasm\n");
    const dev_sha = pk.sha256Hex(hello);
    const fmt_x = "bundle x 1.0.0\nplugin dev path {s} {s}\n";
    try w.write("b/x.bundle", try std.fmt.allocPrint(a, fmt_x, .{
        w.path("dev"), &dev_sha,
    }));
    const p = w.paths();
    const got = (try pk.bundle.read(&w.ctx, a, w.path("b/x.bundle"), &p, w.cwd)).ok;
    try testing.expectEqualStrings(w.path("dev"), got.probes[0].spec.source.path);
    const zeros: [64]u8 = @splat('0');
    const fmt_y = "bundle y 1.0.0\nplugin dev path {s} {s}\n";
    try w.write("b/y.bundle", try std.fmt.allocPrint(a, fmt_y, .{
        w.path("dev"), &zeros,
    }));
    const bad = (try pk.bundle.read(&w.ctx, a, w.path("b/y.bundle"), &p, w.cwd)).err;
    try testing.expect(u.has(bad, "dev: ") and u.has(bad, "its module does not match the pin"));
    try w.write("b/.hidden", "z");
    const z_sha = pk.sha256Hex("z");
    const url = try std.fmt.allocPrint(a, "file://{s}", .{w.path("b/.hidden")});
    try w.write(
        "b/z.bundle",
        try std.fmt.allocPrint(a, "bundle z 1.0.0\nplugin q url {s} {s}\n", .{ url, &z_sha }),
    );
    const hidden = (try pk.bundle.read(&w.ctx, a, w.path("b/z.bundle"), &p, w.cwd)).err;
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "q: {s}: not a package file name", .{url}),
        hidden,
    );
}

const Verb = struct { code: u8, out: []const u8, err: []const u8 };

fn packVerb(w: *World, paths: pk.Res(pk.Paths), args: []const []const u8) !Verb {
    var out: std.Io.Writer.Allocating = .init(w.a());
    var err: std.Io.Writer.Allocating = .init(w.a());
    const code = try pk.commands.main(&w.ctx, w.a(), &.{}, paths, args, &out.writer, &err.writer);
    return .{ .code = code, .out = out.written(), .err = err.written() };
}

// Which of sync, update, restore, clean and status ran is not told here: in a bare world each
// prints nothing, so the same text comes back. test_pack calls each one and the cli pack cases
// run the verb; this test pins the dispatch order and the refusal texts.
test "the pack verb: list needs no paths, a missing paths refusal comes before an unknown word" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const none: pk.Res(pk.Paths) = .{ .err = "no user config directory" };
    const have: pk.Res(pk.Paths) = .{ .ok = w.paths() };

    const listed = try packVerb(&w, none, &.{"list"});
    try testing.expectEqual(@as(u8, 0), listed.code);
    try testing.expect(listed.out.len > 0);
    try testing.expectEqual(@as(usize, 0), listed.err.len);

    const refused = try packVerb(&w, none, &.{"bogus"});
    try testing.expectEqual(@as(u8, 2), refused.code);
    try testing.expectEqualStrings("schemify pack: no user config directory\n", refused.err);

    const unknown = try packVerb(&w, have, &.{"bogus"});
    try testing.expectEqual(@as(u8, 2), unknown.code);
    try testing.expectEqualStrings("schemify pack: unknown command `bogus`\n", unknown.err);

    const usage = try packVerb(&w, have, &.{});
    try testing.expectEqual(@as(u8, 2), usage.code);
    try testing.expectEqualStrings(
        "usage: schemify pack sync|update|restore|clean|status|list\n",
        usage.err,
    );
}

test "a folder package's shared shim is not a shipped module, a file one is" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const base: pk.locate_mod.Manifest = .{
        .name = "p",
        .theme = null,
        .module = "/nowhere/pyshim.wasm",
        .requested = &.{},
    };
    var m = base;
    try testing.expect(m.shipsModule(&w.ctx)); // not a folder package: the file is named
    m.folder = true;
    try testing.expect(!m.shipsModule(&w.ctx)); // the shim the app supplies, no file there
    m.module = "/nowhere/real.wasm";
    try testing.expect(m.shipsModule(&w.ctx)); // another module name is shipped
    m.module = "";
    try testing.expect(!m.shipsModule(&w.ctx)); // no module at all
    try w.write("pkg/pyshim.wasm", "\x00asm");
    m.module = w.path("pkg/pyshim.wasm");
    try testing.expect(m.shipsModule(&w.ctx)); // a shim that exists is the package's own
}
