//! The package manager with no network. `path` sources, `git` sources from a temp repository, `url`
//! sources through `file://` with curl. Oracles: the lock rows equal the commit and the sha256 of
//! the module actually installed; restore reproduces the locked bytes; grants are the intersection.

const std = @import("std");
const testing = std.testing;
const pk = @import("packages.zig");
const u = @import("test_util.zig");
const World = u.World;
const spec = u.spec;

/// A repository with two commits of `<name>.wasm` (`module a`, then `module b`), a tagged v1.
fn repo(w: *World, name: []const u8) !struct { []const u8, []const u8, []const u8 } {
    const r = w.path("upstream");
    const f = try std.fmt.allocPrint(w.a(), "upstream/{s}.wasm", .{name});
    try w.write(f, "module a");
    _ = try w.git(r, &.{ "init", "--quiet", "--initial-branch=main" });
    _ = try w.git(r, &.{ "add", "." });
    _ = try w.git(r, &.{ "commit", "--quiet", "-m", "a" });
    _ = try w.git(r, &.{ "tag", "v1" });
    const a = try w.git(r, &.{ "rev-parse", "HEAD" });
    try w.write(f, "module b");
    _ = try w.git(r, &.{ "commit", "--quiet", "-am", "b" });
    const b = try w.git(r, &.{ "rev-parse", "HEAD" });
    return .{ r, a, b };
}

test "git: sync, lock, update, restore round trip" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const ctx = &w.ctx;
    const p = w.paths();
    const r, const a, const b = try repo(&w, "lut");
    const pinned = [_]pk.PackSpec{spec("lut", .{ .git = .{ .url = r, .rev = "v1" } })};
    try u.expectFailed(try pk.sync(ctx, w.a(), &pinned, &p), 0);
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{w.row("lut", "git", a, "module a")}),
        try w.lockRows(&p),
    );
    const installed = w.path("data/pack/lut/lut.wasm");
    try testing.expectEqualStrings("module a", try w.read(installed));

    const floating = [_]pk.PackSpec{spec("lut", .{ .git = .{ .url = r } })};
    try u.expectFailed(try pk.sync(ctx, w.a(), &floating, &p), 0);
    try testing.expect(u.has((try w.lockRows(&p))[0], a));
    const saved = try w.read(p.lock);
    try u.expectFailed(try pk.update(ctx, w.a(), &floating, &p), 0);
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{w.row("lut", "git", b, "module b")}),
        try w.lockRows(&p),
    );
    try testing.expectEqualStrings("module b", try w.read(installed));

    try std.Io.Dir.cwd().writeFile(u.io, .{ .sub_path = p.lock, .data = saved });
    try u.expectFailed(try pk.restore(ctx, w.a(), &floating, &p), 0);
    try testing.expectEqualStrings("module a", try w.read(installed));
    try std.Io.Dir.cwd().deleteTree(u.io, p.pack);
    try u.expectFailed(try pk.restore(ctx, w.a(), &floating, &p), 0);
    try testing.expectEqualStrings("module a", try w.read(installed));
    try testing.expectEqualStrings(saved, try w.read(p.lock));
    const st = try pk.status(ctx, w.a(), &floating, &p);
    try u.expectFailed(st, 0);
    try testing.expect(std.mem.endsWith(u8, st.lines.items[0], " ok"));

    const bogus = [_]pk.PackSpec{spec("lut", .{ .git = .{ .url = r, .rev = "v9" } })};
    try u.expectFailed(try pk.update(ctx, w.a(), &bogus, &p), 1);
    try testing.expectEqualStrings(saved, try w.read(p.lock));
}

test "path sources lock their hash and clean removes unlisted" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const ctx = &w.ctx;
    const p = w.paths();
    try w.write("dev-plugin/dev.wasm", "dev v1");
    const local = w.path("dev-plugin");
    const dev = spec("dev", .{ .path = local });
    const r, const a, _ = try repo(&w, "old");
    const specs = [_]pk.PackSpec{ dev, spec("old", .{ .git = .{ .url = r, .rev = a } }) };
    try u.expectFailed(try pk.sync(ctx, w.a(), &specs, &p), 0);
    const rows = try w.lockRows(&p);
    try testing.expectEqual(2, rows.len);
    try testing.expectEqualStrings(w.row("dev", "path", local, "dev v1"), rows[0]);
    try testing.expect(w.exists(w.path("data/pack/old")));
    try testing.expect(!w.exists(w.path("data/pack/dev")));

    try w.write("dev-plugin/dev.wasm", "dev v2");
    const s = try pk.status(ctx, w.a(), &.{dev}, &p);
    try testing.expect(u.has(s.lines.items[0], " changed"));
    try u.expectFailed(try pk.restore(ctx, w.a(), &.{dev}, &p), 1);

    const rep = try pk.clean(ctx, w.a(), &.{dev}, &p);
    try u.expectFailed(rep, 0);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"old: removed"}), rep.lines.items);
    try testing.expect(!w.exists(w.path("data/pack/old")));
    try testing.expectEqual(1, (try w.lockRows(&p)).len);
    try u.expectFailed(try pk.clean(ctx, w.a(), &.{}, &p), 0);
    try testing.expect(!w.exists(p.lock));
    const ghost = try pk.status(ctx, w.a(), &.{spec("ghost", .{ .path = w.path("nope") })}, &p);
    try u.expectFailed(ghost, 1);
    try testing.expect(u.has(ghost.lines.items[0], "missing"));
}

test "url sources verify sha256 before installing" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const ctx = &w.ctx;
    const p = w.paths();
    try w.write("served.wasm", "remote module");
    const url = try std.fmt.allocPrint(w.a(), "file://{s}", .{w.path("served.wasm")});
    const zeros: [64]u8 = @splat('0');
    const rep = try pk.sync(
        ctx,
        w.a(),
        &.{spec("eye", .{ .url = .{ .url = url, .sha256 = &zeros } })},
        &p,
    );
    try u.expectFailed(rep, 1);
    try testing.expect(u.has(rep.lines.items[0], "sha256 mismatch"));
    try testing.expect(!w.exists(w.path("data/pack/eye")));
    try testing.expect(!w.exists(w.path("data/pack/.eye.download")));
    try testing.expectEqual(0, (try w.lockRows(&p)).len);

    const sha = pk.sha256Hex("remote module");
    const good = [_]pk.PackSpec{spec("eye", .{ .url = .{ .url = url, .sha256 = &sha } })};
    try u.expectFailed(try pk.sync(ctx, w.a(), &good, &p), 0);
    try testing.expectEqualStrings("remote module", try w.read(w.path("data/pack/eye/eye.wasm")));
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{w.row("eye", "url", url, "remote module")}),
        try w.lockRows(&p),
    );
    try std.Io.Dir.cwd().deleteTree(u.io, w.path("data/pack/eye"));
    try u.expectFailed(try pk.restore(ctx, w.a(), &good, &p), 0);
    try testing.expect(w.exists(w.path("data/pack/eye/eye.wasm")));
}

test "grants are the intersection of request and grant" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const ctx = &w.ctx;
    const p = w.paths();
    try w.write("m/mod.wasm", "x");
    try w.write("m/schemify.project", "schemify 1 project\n\nplugin m path mod.wasm\n" ++
        "  grant read_project\n  grant spawn:ngspice\n  fuel 2000000\n");
    var s = spec("m", .{ .path = w.path("m") });
    s.grant = &.{ "read_project", "network" };
    var got = (try pk.locate(ctx, w.a(), &s, &p)).ok;
    try testing.expect(std.mem.endsWith(u8, got.module.file, "/mod.wasm"));
    try testing.expectEqualDeep(@as([]const []const u8, &.{"read_project"}), got.grants);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"spawn:ngspice"}), got.denied);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"network"}), got.unused);
    try testing.expectEqual(2_000_000, got.fuel.?);
    s.fuel = 5_000_000;
    try testing.expectEqual(5_000_000, (try pk.locate(ctx, w.a(), &s, &p)).ok.fuel.?);

    try w.write("r/r.wasm", "z");
    try w.write("r/schemify.project", "schemify 1 project\n\nplugin r path r.wasm\n" ++
        "  grant read_project\n  grant read:*\n");
    var r = spec("r", .{ .path = w.path("r") });
    r.grant = &.{ "read:PDK_ROOT", "read_project", "read:XSCHEM_LIBRARY", "network" };
    got = (try pk.locate(ctx, w.a(), &r, &p)).ok;
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "read_project", "read:PDK_ROOT", "read:XSCHEM_LIBRARY" }),
        got.grants,
    );
    try testing.expectEqual(0, got.denied.len);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"network"}), got.unused);
    r.grant = &.{"read_project"};
    got = (try pk.locate(ctx, w.a(), &r, &p)).ok;
    try testing.expectEqualDeep(@as([]const []const u8, &.{"read_project"}), got.grants);
    try testing.expect(got.denied.len == 0 and got.unused.len == 0);

    try w.write("bare/bare.wasm", "y");
    var b = spec("bare", .{ .path = w.path("bare") });
    b.grant = &.{"clipboard"};
    got = (try pk.locate(ctx, w.a(), &b, &p)).ok;
    try testing.expectEqualDeep(@as([]const []const u8, &.{"clipboard"}), got.grants);
    try testing.expect(got.denied.len == 0 and got.unused.len == 0);
    const missing = spec("gone", .{ .path = w.path("gone") });
    try testing.expect(u.has((try pk.locate(ctx, w.a(), &missing, &p)).err, "schemify pack sync"));
}

test "outdated reports moved branches and newer version tags" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const ctx = &w.ctx;
    const p = w.paths();
    const r, const a, const b = try repo(&w, "lut");
    const pinned = [_]pk.PackSpec{spec("lut", .{ .git = .{ .url = r, .rev = "v1" } })};
    try u.expectFailed(try pk.sync(ctx, w.a(), &pinned, &p), 0);
    const floating = [_]pk.PackSpec{spec("lut", .{ .git = .{ .url = r } })};
    var found: std.ArrayList(pk.Outdated) = .empty;
    var notes: std.ArrayList([]const u8) = .empty;
    try pk.outdated(ctx, w.a(), &floating, &p, &found, &notes);
    try testing.expectEqual(0, notes.items.len);
    try testing.expectEqual(1, found.items.len);
    const o = found.items[0];
    try testing.expect(o.applies and std.mem.eql(u8, o.name, "lut"));
    try testing.expectEqualStrings(a, o.from.commit);
    try testing.expectEqualStrings("v1", o.from.tag.?);
    try testing.expectEqualStrings(b, o.to.commit);
    try testing.expectEqual(null, o.to.tag);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(w.a(), "v1 ({s})", .{a[0..12]}),
        try o.from.text(w.a()),
    );

    found = .empty;
    try pk.outdated(ctx, w.a(), &pinned, &p, &found, &notes);
    try testing.expectEqual(0, found.items.len);
    _ = try w.git(r, &.{ "tag", "v2" });
    try pk.outdated(ctx, w.a(), &pinned, &p, &found, &notes);
    try testing.expectEqual(1, found.items.len);
    try testing.expect(!found.items[0].applies);
    try testing.expectEqualStrings(b, found.items[0].to.commit);
    try testing.expectEqualStrings("v2", found.items[0].to.tag.?);

    try u.expectFailed(try pk.update(ctx, w.a(), &floating, &p), 0);
    found = .empty;
    try pk.outdated(ctx, w.a(), &floating, &p, &found, &notes);
    try testing.expectEqual(0, found.items.len);

    const gone = [_]pk.PackSpec{spec("lut", .{ .git = .{ .url = w.path("nowhere") } })};
    try pk.outdated(ctx, w.a(), &gone, &p, &found, &notes);
    try testing.expectEqual(0, found.items.len);
    try testing.expectEqual(1, notes.items.len);
    try testing.expect(std.mem.startsWith(u8, notes.items[0], "lut: cannot check for updates"));
}

test "outdated asks every remote and keeps spec order" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const ctx = &w.ctx;
    const p = w.paths();
    const r = w.path("upstream");
    var pinned: [12]pk.PackSpec = undefined;
    var floating: [12]pk.PackSpec = undefined;
    for (&pinned, &floating, 0..) |*ps, *fs, i| {
        const n = try std.fmt.allocPrint(w.a(), "p{d:0>2}", .{i});
        try w.write(try std.fmt.allocPrint(w.a(), "upstream/{s}.wasm", .{n}), "module a");
        ps.* = spec(n, .{ .git = .{ .url = r, .rev = "v1" } });
        fs.* = spec(n, .{ .git = .{ .url = r } });
    }
    _ = try w.git(r, &.{ "init", "--quiet", "--initial-branch=main" });
    _ = try w.git(r, &.{ "add", "." });
    _ = try w.git(r, &.{ "commit", "--quiet", "-m", "a" });
    _ = try w.git(r, &.{ "tag", "v1" });
    try w.write("upstream/p00.wasm", "module b");
    _ = try w.git(r, &.{ "commit", "--quiet", "-am", "b" });
    const b = try w.git(r, &.{ "rev-parse", "HEAD" });
    try u.expectFailed(try pk.sync(ctx, w.a(), &pinned, &p), 0);
    floating[5].source = .{ .git = .{ .url = w.path("nowhere") } };
    var found: std.ArrayList(pk.Outdated) = .empty;
    var notes: std.ArrayList([]const u8) = .empty;
    try pk.outdated(ctx, w.a(), &floating, &p, &found, &notes);
    try testing.expectEqual(11, found.items.len);
    var k: usize = 0;
    for (floating, 0..) |f, i| {
        if (i == 5) continue;
        try testing.expectEqualStrings(f.name, found.items[k].name);
        try testing.expect(found.items[k].applies and std.mem.eql(u8, found.items[k].to.commit, b));
        k += 1;
    }
    try testing.expectEqual(1, notes.items.len);
    try testing.expect(std.mem.startsWith(u8, notes.items[0], "p05: cannot check for updates"));
}

test "a git package fetches with the resolved git" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const log = w.path("argv.log");
    try w.write(
        "bin/my-git",
        try std.fmt.allocPrint(w.a(), "#!/bin/sh\necho \"$@\" >> '{s}'\nexit 1\n", .{log}),
    );
    try std.Io.Dir.cwd().setFilePermissions(u.io, w.path("bin/my-git"), .fromMode(0o755), .{});
    var p = w.paths();
    p.git = w.path("bin/my-git");
    const rep = try pk.sync(&w.ctx, w.a(), &.{spec("p", .{ .git = .{ .url = "file:///nowhere/repo" } })}, &p);
    try u.expectFailed(rep, 1);
    try testing.expect(u.has(try w.read(log), "clone"));
}

test "outdated: versions order numerically and skip pre-releases" {
    var arena: std.heap.ArenaAllocator = .init(u.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const od = pk.outdated_mod;
    try testing.expectEqualDeep(@as([]const u64, &.{ 0, 10, 2 }), (try od.version(a, "v0.10.2")).?);
    try testing.expectEqual(null, try od.version(a, "v1.0.0-rc1"));
    try testing.expectEqual(null, try od.version(a, "latest"));
    const tags = [_][2][]const u8{
        .{
            "release-2",
            "c",
        },
        .{ "v0.10.0", "c" },
        .{ "v0.3.0", "c" },
        .{ "v0.9.0", "c" },
        .{ "v1.0.0-rc1", "c" },
    };
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "v0.9.0", "v0.10.0" }),
        try od.newerVersions(a, &tags, "v0.3.0"),
    );
    try testing.expectEqual(0, (try od.newerVersions(a, &tags, "v0.10.0")).len);
}
