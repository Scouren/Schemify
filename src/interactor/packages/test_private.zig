//! Package files, a local bare git repository standing in for a company's server, and bundles.
//! Oracles: unpacked bytes equal packed bytes, any byte changed after packing is refused by its
//! hash, the pinned commit is the tag's, `outdated` names the newer tag the test pushed.

const std = @import("std");
const testing = std.testing;
const zip = @import("../../entity/zip/zip.zig");
const pk = @import("packages.zig");
const u = @import("test_util.zig");
const World = u.World;

fn hello(w: *World) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(
        u.io,
        "tests/fixtures/plugin/hello.wasm",
        w.a(),
        .unlimited,
    );
}

/// A plugin folder `name` at `version` requesting `grants`, each with a listing reason.
fn plugin(
    w: *World,
    name: []const u8,
    version: []const u8,
    grants: []const []const u8,
) ![]const u8 {
    const a = w.a();
    try w.write(try std.fmt.allocPrint(a, "{s}/target/out.wasm", .{name}), try hello(w));
    var m: std.ArrayList(u8) = .empty;
    var l: std.ArrayList(u8) = .empty;
    try m.print(a, "schemify 1 project\n\nplugin {s} path target/out.wasm\n", .{name});
    try l.appendSlice(a, "schemify-listing 1\npublisher acme\n");
    for (grants) |g| {
        try m.print(a, "  grant {s}\n", .{g});
        try l.print(a, "grant {s} Reads what the sizing tables need\n", .{g});
    }
    try w.write(try std.fmt.allocPrint(a, "{s}/schemify.project", .{name}), m.items);
    try w.write(try std.fmt.allocPrint(a, "{s}/listing", .{name}), l.items);
    try w.write(try std.fmt.allocPrint(a, "{s}/README.md", .{name}), "# A private plugin\n");
    try w.write(
        try std.fmt.allocPrint(
            a,
            "{s}/CHANGELOG.md",
            .{name},
        ),
        try std.fmt.allocPrint(
            a,
            "## {s}\n\n- first\n",
            .{version},
        ),
    );
    return w.path(name);
}

/// `folder` packed into `out_rel`: its path and sha256.
fn packed_(w: *World, folder: []const u8, out_rel: []const u8) !struct { []const u8, [64]u8 } {
    const p = (try pk.packDir(&w.ctx, w.a(), folder, null)).ok;
    const rel = try std.fmt.allocPrint(w.a(), "{s}/{s}", .{ out_rel, p.name });
    try w.write(rel, p.bytes);
    return .{ w.path(rel), pk.sha256Hex(p.bytes) };
}

/// A bare repository holding `work`'s files, tagged `tag`; the commit.
fn serveGit(w: *World, server: []const u8, work: []const u8, tag: []const u8) ![]const u8 {
    if (!w.exists(server)) {
        const args = [_][]const u8{ "init", "-q", "--bare", "-b", "main", server };
        _ = try w.git(std.fs.path.dirname(server).?, &args);
        _ = try w.git(work, &.{ "init", "-q", "-b", "main" });
        _ = try w.git(work, &.{ "remote", "add", "origin", server });
    }
    _ = try w.git(work, &.{ "add", "-A" });
    _ = try w.git(work, &.{ "commit", "-q", "-m", tag });
    _ = try w.git(work, &.{ "tag", tag });
    _ = try w.git(work, &.{ "push", "-q", "origin", "main", "--tags" });
    return w.git(work, &.{ "rev-parse", "HEAD" });
}

test "a packed plugin installs byte for byte and a changed byte is refused" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    const folder = try plugin(&w, "opamp", "1.2.0", &.{"read_project"});
    const path, const sha = try packed_(&w, folder, "share");
    try testing.expect(std.mem.endsWith(u8, path, "/opamp-1.2.0.schemify-plugin"));
    const again_bytes = (try pk.packDir(&w.ctx, a, folder, null)).ok.bytes;
    try testing.expectEqualStrings(try w.read(path), again_bytes);
    const probe = (try pk.probeFile(&w.ctx, a, path, w.cwd)).ok;
    try testing.expectEqualStrings("1.2.0", probe.version);
    try testing.expectEqual(1, probe.reasons.len);
    try testing.expectEqualStrings("read_project", probe.reasons[0][0]);
    try testing.expectEqualStrings("Reads what the sizing tables need", probe.reasons[0][1]);
    try testing.expectEqualStrings(path, probe.spec.source.file.path);
    try testing.expectEqualStrings(&sha, probe.spec.source.file.sha256);
    const p = w.paths();
    try u.expectFailed(try pk.sync(&w.ctx, a, &.{probe.spec}, &p), 0);
    const found = (try pk.locate(&w.ctx, a, &probe.spec, &p)).ok;
    try testing.expectEqualStrings(try hello(&w), try w.read(found.module.file));
    try testing.expectEqualDeep(@as([]const []const u8, &.{"read_project"}), found.grants);

    var entries: std.ArrayList(zip.Entry) = .empty;
    try testing.expectEqual(null, try zip.read(a, try w.read(path), pk.file.FILE_MAX, &entries));
    for (entries.items) |*e| if (std.mem.eql(u8, e.name, "module.wasm")) {
        const b = try a.dupe(u8, e.bytes);
        b[b.len - 1] ^= 1;
        e.bytes = b;
    };
    var tampered: std.ArrayList(u8) = .empty;
    try testing.expectEqual(null, try zip.write(a, entries.items, &tampered));
    try w.write("share/opamp-1.2.0-tampered.schemify-plugin", tampered.items);
    const t_path = w.path("share/opamp-1.2.0-tampered.schemify-plugin");
    const err = (try pk.probeFile(&w.ctx, a, t_path, w.cwd)).err;
    try testing.expect(u.has(err, "module.wasm") and u.has(err, "sha256"));

    var good: std.ArrayList(zip.Entry) = .empty;
    try testing.expectEqual(null, try zip.read(a, try w.read(path), pk.file.FILE_MAX, &good));
    try good.append(a, .{ .name = "README.md.bak", .bytes = "x" });
    var extra: std.ArrayList(u8) = .empty;
    try testing.expectEqual(null, try zip.write(a, good.items, &extra));
    try testing.expect(u.has((try pk.file.open(a, extra.items)).err, "not listed"));

    try std.Io.Dir.cwd().writeFile(u.io, .{ .sub_path = path, .data = tampered.items });
    var again = probe.spec;
    again.name = "opamp2";
    const rep = try pk.sync(&w.ctx, a, &.{again}, &p);
    try u.expectFailed(rep, 1);
    try testing.expect(u.has(rep.lines.items[0], "not the pinned"));
    try testing.expect(!w.exists(w.path("data/pack/opamp2")));
}

test "a git install pins the tag, reports a newer one and names its new grant" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    try std.Io.Dir.cwd().createDirPath(u.io, w.path("company"));
    const server = w.path("company/opamp.git");
    const work = try plugin(&w, "opamp", "1.0.0", &.{"read_project"});
    const v1 = try serveGit(&w, server, work, "v1.0.0");
    const p = w.paths();
    const probe = (try pk.probeGit(&w.ctx, a, server, "v1.0.0", &p)).ok;
    try testing.expectEqualStrings(server, probe.spec.source.git.url);
    try testing.expectEqualStrings(v1, probe.spec.source.git.rev.?);
    try testing.expectEqualStrings("v1.0.0", probe.version);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"read_project"}), probe.requested());
    try u.expectFailed(try pk.sync(&w.ctx, a, &.{probe.spec}, &p), 0);
    try testing.expectEqualStrings(
        v1,
        try w.git(
            w.path(
                "data/pack/opamp",
            ),
            &.{
                "rev-parse",
                "HEAD",
            },
        ),
    );
    var d = try std.Io.Dir.cwd().openDir(u.io, p.pack, .{ .iterate = true });
    defer d.close(u.io);
    var it = d.iterate();
    while (try it.next(u.io)) |e| try testing.expect(!std.mem.startsWith(u8, e.name, ".probe"));

    const m = try w.read(try std.fs.path.join(a, &.{ work, "schemify.project" }));
    try w.write(
        "opamp/schemify.project",
        try std.fmt.allocPrint(
            a,
            "{s}  grant read:PDK_ROOT\n",
            .{m},
        ),
    );
    const v2 = try serveGit(&w, server, work, "v1.1.0");
    var moved: std.ArrayList(pk.Outdated) = .empty;
    var notes: std.ArrayList([]const u8) = .empty;
    try pk.outdated(&w.ctx, a, &.{probe.spec}, &p, &moved, &notes);
    try testing.expectEqual(0, notes.items.len);
    try testing.expectEqual(1, moved.items.len);
    try testing.expectEqualStrings("v1.1.0", moved.items[0].to.tag.?);
    try testing.expectEqualStrings(v2, moved.items[0].to.commit);
    try testing.expect(!moved.items[0].applies);
    const next = (try pk.probeGit(&w.ctx, a, server, "v1.1.0", &p)).ok;
    try testing.expectEqualDeep(
        @as(
            []const []const u8,
            &.{
                "read_project",
                "read:PDK_ROOT",
            },
        ),
        next.requested(),
    );

    const e1 = (try pk.probeGit(&w.ctx, a, w.path("nowhere.git"), null, &p)).err;
    try testing.expect(std.mem.startsWith(u8, e1, "cannot reach"));
    const e2 = (try pk.probeGit(&w.ctx, a, server, "v9.9.9", &p)).err;
    try testing.expect(u.has(e2, "no tag, branch or commit `v9.9.9`"));
}

test "a bundle reads every member pinned and refuses a wrong pin" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    _, const sha = try packed_(&w, try plugin(&w, "checks", "2.0.1", &.{}), "share");
    try std.Io.Dir.cwd().createDirPath(u.io, w.path("company"));
    const server = w.path("company/opamp.git");
    const commit = try serveGit(
        &w,
        server,
        try plugin(
            &w,
            "opamp",
            "1.0.0",
            &.{
                "read_project",
            },
        ),
        "v1.0.0",
    );
    const text = try std.fmt.allocPrint(a, "# Acme's analog plugins\nbundle acme-analog 1.2.0\n" ++
        "plugin checks file checks-2.0.1.schemify-plugin {s}\nplugin opamp git {s} {s}\n", .{
        &sha,
        server,
        commit,
    });
    try w.write("share/acme.bundle", text);
    const p = w.paths();
    const got = (try pk.bundle.read(&w.ctx, a, w.path("share/acme.bundle"), &p, w.cwd)).ok;
    try testing.expectEqualStrings("acme-analog", got.bundle.name);
    try testing.expectEqualStrings("1.2.0", got.bundle.version);
    try testing.expectEqual(2, got.probes.len);
    try testing.expectEqualStrings("checks", got.probes[0].spec.name);
    try testing.expectEqualStrings("opamp", got.probes[1].spec.name);
    for (got.probes) |pr| try testing.expectEqualStrings("acme-analog", pr.spec.bundle.?);
    try testing.expectEqualDeep(
        @as(
            []const []const u8,
            &.{
                "read_project",
            },
        ),
        got.probes[1].requested(),
    );
    const f = got.probes[0].spec.source.file;
    try testing.expect(std.mem.startsWith(u8, f.path, p.pack) and std.mem.eql(u8, f.sha256, &sha));
    const specs = [_]pk.PackSpec{ got.probes[0].spec, got.probes[1].spec };
    try u.expectFailed(try pk.sync(&w.ctx, a, &specs, &p), 0);

    const pkg = try w.read(w.path("share/checks-2.0.1.schemify-plugin"));
    try w.write("bundle-work/checks-2.0.1.schemify-plugin", pkg);
    try w.write("bundle-work/schemify.bundle", text);
    const repo = w.path("company/bundle.git");
    _ = try serveGit(&w, repo, w.path("bundle-work"), "v1.2.0");
    const tagged = try std.fmt.allocPrint(a, "{s}#v1.2.0", .{repo});
    const again = (try pk.bundle.read(&w.ctx, a, tagged, &p, w.cwd)).ok;
    try testing.expectEqual(2, again.probes.len);

    const zeros: [64]u8 = @splat('0');
    const bad = try std.mem.replaceOwned(u8, a, text, &sha, &zeros);
    try w.write("share/bad.bundle", bad);
    const err = (try pk.bundle.read(&w.ctx, a, w.path("share/bad.bundle"), &p, w.cwd)).err;
    try testing.expect(std.mem.startsWith(u8, err, "checks: ") and u.has(err, "pin"));
    for ([_][2][]const u8{
        .{ "plugin a git x 0123", "line 1" },
        .{ "bundle a 1.0\n", "line 1" },
        .{ "bundle a 1.0.0\nplugin b git https://e.org/b main\n", "line 2: pin" },
        .{ "bundle a 1.0.0\nplugin b url http://e.org/b.schemify-plugin 00\n", "line 2" },
        .{ "bundle a 1.0.0\nplugin b svn x y\n", "line 2: the source" },
    }) |c| try testing.expect(std.mem.startsWith(u8, (try pk.bundle.parse(a, c[0])).err, c[1]));
}

test "a package with no module (a skill only) installs, is locked by its manifest and restores" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    try w.write("words/schemify.project", "schemify 1 project\n\nplugin words\n  prefix words\n  skill skill.md\n");
    try w.write("words/skill.md", "# words\n");
    const spec = u.spec("words", .{ .path = w.path("words") });
    const p = w.paths();
    try u.expectFailed(try pk.sync(&w.ctx, a, &.{spec}, &p), 0);
    const ok = try pk.commands.status(&w.ctx, a, &.{spec}, &p);
    try testing.expect(u.has(ok.lines.items[0], " ok"));
    try u.expectFailed(try pk.restore(&w.ctx, a, &.{spec}, &p), 0);
}

test "a package that leaves pyshim.wasm to the app is locked by its manifest" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    const dir = w.path("shimless");
    try w.write("shimless/schemify.project", "schemify 1 project\n");
    const shim = try std.fs.path.join(a, &.{ dir, "pyshim.wasm" });
    const other = try std.fs.path.join(a, &.{ dir, "other.wasm" });
    const lock = pk.locate_mod.lockFile;
    try testing.expect(std.mem.endsWith(u8, try lock(&w.ctx, a, shim, dir), "schemify.project"));
    try testing.expect(std.mem.endsWith(u8, try lock(&w.ctx, a, "", dir), "schemify.project"));
    // Any other missing module is still the file that must be there.
    try testing.expectEqualStrings(other, try lock(&w.ctx, a, other, dir));
    // A container the package does ship is what is locked.
    try w.write("shimless/pyshim.wasm", "\x00asm\x01\x00\x00\x00");
    try testing.expectEqualStrings(shim, try lock(&w.ctx, a, shim, dir));
}
