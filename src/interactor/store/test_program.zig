//! A program package end to end over `file://`: a signed index lists a `kind tool` entry
//! with a `build` for this platform, its tiny fake archive installs after its sha256 is
//! checked, its `bin/` comes first on `PATH` and the program runs by name, a newer version
//! replaces the older, a wrong sha256 installs nothing, and removing it restores `PATH`.

const std = @import("std");
const testing = std.testing;
const t = @import("test_store.zig");
const ops = @import("store_ops.zig");
const program = @import("program.zig");
const store = ops.store;
const toolpath = ops.platform.toolpath;

const BASIC = "/usr/bin:/bin";

fn archive(w: *t.World, version: []const u8) ![]const u8 {
    const a = w.a();
    const top = try std.fmt.allocPrint(a, "hello-{s}", .{version});
    const file = try std.fmt.allocPrint(a, "{s}/{s}.tar.gz", .{ w.root, top });
    const script = try std.fmt.allocPrint(
        a,
        "cd '{s}' && mkdir -p {s}/bin && printf '#!/bin/sh\\necho hi {s}\\n' > {s}/bin/hello && " ++
            "chmod +x {s}/bin/hello && tar -czf {s} {s}",
        .{ w.root, top, version, top, top, file, top },
    );
    var out = try ops.platform.process.spawn(&w.ctx, w.root, &.{ "sh", "-c", script }, "", &.{});
    defer out.deinit(testing.allocator);
    try testing.expectEqual(@as(i32, 0), out.status);
    return file;
}

fn sumOf(w: *t.World, file: []const u8) ![]const u8 {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, file, w.a(), .unlimited);
    return w.a().dupe(u8, &ops.packages.sha256Hex(bytes));
}

fn want(w: *t.World, version: []const u8) !program.Install {
    const file = try archive(w, version);
    return .{
        .name = "hello",
        .version = version,
        .url = try std.fmt.allocPrint(w.a(), "file://{s}", .{file}),
        .sha256 = try sumOf(w, file),
    };
}

fn say(w: *t.World) ![]const u8 {
    const path = w.env.get("PATH").?;
    var out = try ops.platform.process.spawn(&w.ctx, w.root, &.{"hello"}, "", &.{.{ "PATH", path }});
    defer out.deinit(testing.allocator);
    return w.a().dupe(u8, std.mem.trim(u8, out.bytes, &std.ascii.whitespace));
}

test "an index build line reaches the installer's inputs" {
    var w: t.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    const i = try want(&w, "1.0.0");
    const entry = try std.fmt.allocPrint(a, "entry hello\npublisher scouren\nkind tool\n" ++
        "license MIT\ncategories simulation\nsummary A fake program\nreadme\n" ++
        "release 1.0.0 url {s} {s}\nbuild {s}-{s} {s} {s}\ngrant spawn:hello Runs hello\n", .{
        i.url, i.sha256, program.OS, program.ARCH, i.url, i.sha256,
    });
    const body = try std.mem.concat(a, u8, &.{
        "schemify-index 1\nserial 3\npublished 2026-11-01\nexpires 2026-11-15\n", entry, "key 1\n",
    });
    const url = try w.write("index", try t.sign(a, 9, body));
    const got = (try ops.fetch(&w.ctx, a, url, &.{t.key(9)}, null, t.NOW)).ok;
    const b = got.entry("hello").?.releases[0].buildFor(program.OS, program.ARCH).?;
    try testing.expectEqualStrings(i.url, b.url);
    try testing.expectEqualStrings(i.sha256, &std.fmt.bytesToHex(b.sha256, .lower));
}

test "install, PATH, replace, refuse a bad sha256, remove" {
    var w: t.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    try w.env.put("XDG_DATA_HOME", w.path("data"));
    try w.env.put("PATH", BASIC);
    const root = (try toolpath.root(&w.ctx, a)).?;

    const v1 = try want(&w, "1.0.0");
    const r1 = try program.install(&w.ctx, a, v1);
    try testing.expectEqual(@as(u32, 0), r1.failed);
    const dir = try std.fmt.allocPrint(a, "{s}/hello-1.0.0", .{root});
    try testing.expect(ops.platform.fs.exists(testing.io, try std.fmt.allocPrint(a, "{s}/STATE", .{dir})));
    try testing.expectEqual(@as(usize, 1), (try toolpath.installed(&w.ctx, a, root)).len);

    try toolpath.apply(&w.ctx, a);
    const path = try a.dupe(u8, w.env.get("PATH").?); // `apply` frees the old value
    try testing.expect(std.mem.startsWith(u8, path, dir));
    try testing.expect(std.mem.endsWith(u8, path, BASIC));
    try testing.expectEqualStrings("hi 1.0.0", try say(&w));
    try toolpath.apply(&w.ctx, a); // again: the same PATH, not a longer one
    try testing.expectEqualStrings(path, w.env.get("PATH").?);

    const v2 = try want(&w, "1.0.1");
    try testing.expectEqual(@as(u32, 0), (try program.install(&w.ctx, a, v2)).failed);
    const now = try toolpath.installed(&w.ctx, a, root);
    try testing.expectEqual(@as(usize, 1), now.len);
    try testing.expectEqualStrings("1.0.1", now[0].version);
    try toolpath.apply(&w.ctx, a);
    try testing.expectEqualStrings("hi 1.0.1", try say(&w));

    var bad = try want(&w, "2.0.0");
    bad.sha256 = "0000000000000000000000000000000000000000000000000000000000000000";
    const rb = try program.install(&w.ctx, a, bad);
    try testing.expectEqual(@as(u32, 1), rb.failed);
    try testing.expect(t.has(rb.lines.items[0], "sha256 mismatch"));
    try testing.expectEqual(@as(usize, 1), (try toolpath.installed(&w.ctx, a, root)).len);
    const left = try ops.platform.fs.children(testing.io, a, root);
    try testing.expectEqual(@as(usize, 0), left.len -| 2);

    const gone = try program.remove(&w.ctx, a, "hello");
    try testing.expectEqual(@as(u32, 0), gone.failed);
    try toolpath.apply(&w.ctx, a);
    try testing.expectEqualStrings(BASIC, w.env.get("PATH").?);
    try testing.expectEqual(@as(u32, 1), (try program.remove(&w.ctx, a, "hello")).failed);
}

/// A source archive whose `schemify-build` runs `body`.
fn source(w: *t.World, name: []const u8, body: []const u8) !program.Source {
    const a = w.a();
    const file = try std.fmt.allocPrint(a, "{s}/{s}.tar.gz", .{ w.root, name });
    _ = try w.write(try std.fmt.allocPrint(a, "{s}/schemify-build", .{name}), body);
    const script = try std.fmt.allocPrint(a, "cd '{s}' && chmod +x {s}/schemify-build && tar -czf {s} {s}", .{
        w.root, name, file, name,
    });
    var out = try ops.platform.process.spawn(&w.ctx, w.root, &.{ "sh", "-c", script }, "", &.{});
    defer out.deinit(testing.allocator);
    try testing.expectEqual(@as(i32, 0), out.status);
    const needs = try a.dupe([]const u8, &.{"sh"});
    const url = try std.fmt.allocPrint(a, "file://{s}", .{file});
    return .{ .url = url, .sha256 = try sumOf(w, file), .needs = needs };
}

test "a program builds on this computer first; a failed or impossible build takes the archive" {
    var w: t.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    try w.env.put("XDG_DATA_HOME", w.path("data"));
    const path = (try testing.environ.createMap(a)).get("PATH") orelse BASIC;
    try w.env.put("PATH", try a.dupe(u8, path));
    try w.env.put("SECRET_TOKEN", "not for a build script");
    var i = try want(&w, "1.0.0");
    // Built: the script saw only what it was given, and its program is the one installed.
    i.source = try source(&w, "ok", "#!/bin/sh\nset -e\n[ -z \"$SECRET_TOKEN\" ]\n[ -n \"$JOBS\" ]\n" ++
        "mkdir -p \"$PREFIX/bin\"\nprintf '#!/bin/sh\\necho built\\n' > \"$PREFIX/bin/hello\"\n" ++
        "chmod +x \"$PREFIX/bin/hello\"\n");
    const ok = try program.install(&w.ctx, a, i);
    try testing.expectEqual(@as(u32, 0), ok.failed);
    try testing.expect(t.has(ok.lines.items[0], "built for this computer"));
    try toolpath.apply(&w.ctx, a);
    try testing.expectEqualStrings("built", try say(&w));
    const root = (try toolpath.root(&w.ctx, a)).?;
    // The install and what it printed: no other leftovers.
    const left = try ops.platform.fs.children(testing.io, a, root);
    try testing.expectEqual(2, left.len);
    const log = if (std.mem.endsWith(u8, left[0], ".log")) left[0] else left[1];
    try testing.expect(std.mem.endsWith(u8, log, ".log"));
    // Failed: its last line is told and the ready-made archive is installed.
    i.version = "1.0.1";
    i.source = try source(&w, "bad", "#!/bin/sh\necho working\necho 'the smoke test differs' >&2\nexit 3\n");
    const fell = try program.install(&w.ctx, a, i);
    try testing.expectEqual(@as(u32, 0), fell.failed);
    try testing.expect(t.has(fell.lines.items[0], "ready-made (building it failed: the smoke test differs)"));
    // Impossible, and no archive: refused, and what was installed stays.
    i.version = "1.0.2";
    i.url = "";
    i.source.?.needs = &.{"no-such-compiler"};
    const no = try program.install(&w.ctx, a, i);
    try testing.expectEqual(@as(u32, 1), no.failed);
    try testing.expect(t.has(no.lines.items[0], "`no-such-compiler` is not installed"));
    try testing.expectEqualStrings("1.0.1", (try toolpath.installed(&w.ctx, a, root))[0].version);
    // This machine's levels end with the one every machine of its kind runs.
    const l = program.levels();
    try testing.expectEqualStrings(program.ARCH, l[l.len - 1]);
}
