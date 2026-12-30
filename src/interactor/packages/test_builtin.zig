//! The built-ins are no longer embedded, so a built-in's module is the package installed under
//! `<pack>/<name>` and must hash to the pin; `list` shows every built-in `off` by default. The VCS
//! built-ins (git hg jj svn p4) moved to the Version-Control store package: their specs are refused
//! with a note. Oracles: the pin and manifest files (`builtin/<name>/`), and the
//! git module (`tests/fixtures/cli/builtin/git.wasm`) as a module with a known pin.

const std = @import("std");
const shipped = @import("../platform/shipped.zig");
const testing = std.testing;
const pk = @import("packages.zig");
const u = @import("test_util.zig");
const World = u.World;
const spec = u.spec;

const PINS = [_][2][]const u8{
    .{ @embedFile("builtin/gmid/pin"), @embedFile("builtin/gmid/schemify.project") },
};

fn pinField(pin: []const u8, key: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, pin, '\n');
    while (it.next()) |l| {
        const hit = std.mem.startsWith(u8, l, key) and l.len > key.len and l[key.len] == ' ';
        if (hit) return l[key.len + 1 ..];
    }
    @panic("no pin field");
}

fn builtin(name: []const u8) pk.PackSpec {
    return spec(name, .{ .builtin = name });
}

test "the table equals the golden pins and manifests" {
    var arena: std.heap.ArenaAllocator = .init(u.gpa);
    defer arena.deinit();
    const names = [_][]const u8{"gmid"};
    for (pk.builtins[0..PINS.len], PINS, names) |b, files, n| {
        try testing.expectEqualStrings(n, b.name);
        try testing.expectEqualStrings(pinField(files[0], "repo"), b.repo);
        try testing.expectEqualStrings(pinField(files[0], "commit"), b.commit);
        try testing.expectEqualStrings(pinField(files[0], "sha256"), b.sha256);
        try testing.expectEqualStrings(b.commit[0..12], b.version());
        try testing.expect(std.mem.startsWith(u8, b.repo, "github.com/Scouren/"));
        try testing.expect(b.summary.len > 0);
        const rec = (try pk.locate_mod.pluginRecord(arena.allocator(), files[1])).ok;
        try testing.expectEqualStrings(n, rec.name);
        try testing.expectEqualDeep(rec.requested, b.requested);
        try testing.expectEqual(rec.fuel, b.fuel);
    }
}

test "a first-party src without a rev is the built-in" {
    for ([_][]const u8{
        "https://github.com/Scouren/GmIdW",               "https://github.com/OpenFAT/GmIdW",
        "git@github.com:openfat/gmidw.git",               "https://github.com/OpenFAT/GmId-Visualizer",
        "https://github.com/OpenFAT/GmId-Visualizer.git", "https://github.com/openfat/gmid-visualizer/",
        "git@github.com:OpenFAT/GmId-Visualizer.git",     "ssh://git@github.com/OpenFAT/GmId-Visualizer",
    }) |url| {
        const s = spec("gmid", .{ .git = .{ .url = url } });
        try testing.expectEqualStrings("gmid", pk.builtinOf(&s).?.name);
    }
    const pinned = spec("gmid", .{ .git = .{ .url = "https://github.com/OpenFAT/GmId-Visualizer", .rev = "v0.3.0" } });
    try testing.expectEqual(null, pk.builtinOf(&pinned));
    // Interoperate is a store package, not a built-in: its repository is an ordinary source.
    for ([_][]const u8{ "https://github.com/Scouren/Interoperate", "git@github.com:OpenFAT/Interoperate" }) |url| {
        const s = spec("x", .{ .git = .{ .url = url } });
        try testing.expectEqual(null, pk.builtinOf(&s));
    }
    try testing.expectEqual(null, pk.builtinOf(&builtin("interop")));
    for ([_][]const u8{
        "https://github.com/someone/GmId-Visualizer",      "https://github.com/Scouren/GmId-Visualizer-fork",
        "https://github.com/OpenFAT/GmId-Visualizer-fork", "https://github.com/someone/GmIdW",
    }) |url| {
        const s = spec("gmid", .{ .git = .{ .url = url } });
        try testing.expectEqual(null, pk.builtinOf(&s));
    }
    try testing.expectEqual(null, pk.builtinOf(&spec("gmid", .{ .path = "/x/gmid" })));
}

/// A row whose pin is the git module, so that module is "the pinned one".
const GIT_PIN: pk.Builtin = .{
    .name = "pinned",
    .summary = "a test row",
    .repo = "github.com/Scouren/pinned",
    .commit = "b6e91463728d549cc31e592da00caa1763d82aad",
    .sha256 = "b3f67d15ca1f9be8265f6ffbc6ad27122837a486dc4646b4875f267f89363fa1",
    .requested = &.{},
};

test "a module that hashes to the pin is accepted, another is refused with the pin" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const wasm = try std.Io.Dir.cwd().readFileAlloc(
        u.io,
        "tests/fixtures/cli/builtin/git.wasm",
        w.a(),
        .unlimited,
    );
    try w.write("data/pack/pinned/pinned.wasm", wasm);
    const at = w.path("data/pack/pinned/pinned.wasm");
    try testing.expectEqual(null, try pk.locate_mod.pinRefusal(&w.ctx, w.a(), at, &GIT_PIN));
    try w.write("data/pack/pinned/pinned.wasm", "\x00asm changed");
    const why = (try pk.locate_mod.pinRefusal(&w.ctx, w.a(), at, &GIT_PIN)).?;
    try testing.expect(u.has(why, "is not the pinned b3f67d15ca1f"));
}

test "a shipped built-in locates with nothing under the pack; an unknown one lists the built-ins" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const p = w.paths();
    var s = builtin("gmid");
    s.grant = &.{"read_project"};
    const got = (try pk.locate(&w.ctx, w.a(), &s, &p)).ok;
    try testing.expectEqualStrings("", got.module.file);
    try testing.expectEqualStrings("gmid", got.builtin.?.name);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"read_project"}), got.grants);
    const e = (try pk.locate(&w.ctx, w.a(), &builtin("nosuch"), &p)).err;
    try testing.expect(u.has(e, "gmid, secular"));
    try testing.expect(!u.has(e, "interop"));
    try testing.expect(!u.has(e, "git"));
    // A stale module under the pack is not the bundle's: it is not read.
    try w.write("data/pack/gmid/gmid.wasm", "\x00asm changed");
    try testing.expect((try pk.locate(&w.ctx, w.a(), &s, &p)) == .ok);
}

test "a spec for a moved VCS built-in is refused with the Version-Control note, never dropped" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const ctx = &w.ctx;
    const p = w.paths();
    for ([_][]const u8{ "git", "hg", "jj", "svn", "p4" }) |name| {
        const s = builtin(name);
        try testing.expect(pk.builtin.movedToStore(&s));
        const got = (try pk.locate(ctx, w.a(), &s, &p)).err;
        try testing.expectEqualStrings(pk.builtin.MOVED_NOTE, got);
        try testing.expect(u.has(pk.builtin.MOVED_NOTE, "Version-Control"));
        try u.expectFailed(try pk.sync(ctx, w.a(), &.{s}, &p), 1);
        try u.expectFailed(try pk.status(ctx, w.a(), &.{s}, &p), 1);
    }
    for ([_][]const u8{
        "https://github.com/Scouren/Schemify-Git",  "git@github.com:Scouren/Schemify-Git.git",
        "https://github.com/scouren/schemify-git/",
    }) |url| {
        const s = spec("git", .{ .git = .{ .url = url } });
        try testing.expect(pk.builtin.movedToStore(&s));
        const got = (try pk.locate(ctx, w.a(), &s, &p)).err;
        try testing.expectEqualStrings(pk.builtin.MOVED_NOTE, got);
    }
    // The package that replaces them is an ordinary package.
    const vc = spec("version-control", .{ .git = .{ .url = "https://github.com/Scouren/Version-Control" } });
    try testing.expect(!pk.builtin.movedToStore(&vc));
    try testing.expectEqual(null, pk.builtinOf(&vc));
    try testing.expect(!pk.builtin.movedToStore(&builtin("gmid")));
    const listed = try pk.list(w.a(), &.{builtin("git")});
    try testing.expectEqual(pk.builtins.len + 1, listed.lines.items.len);
    const moved = listed.lines.items[pk.builtins.len];
    try testing.expect(u.has(moved, "moved: version control is no longer built in"));
    try testing.expectEqual(0, (try w.lockRows(&p)).len);
}

test "built-ins are never locked, and clean keeps no built-in directory" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const ctx = &w.ctx;
    const p = w.paths();
    const gmid = [_]pk.PackSpec{builtin("gmid")};
    try u.expectFailed(try pk.sync(ctx, w.a(), &gmid, &p), 0); // shipped: in the app's bundle
    try testing.expectEqual(0, (try w.lockRows(&p)).len);
    try u.expectFailed(try pk.status(ctx, w.a(), &gmid, &p), 0);
    try w.write("data/pack/gmid/gmid.wasm", "old module");
    try u.expectFailed(try pk.clean(ctx, w.a(), &gmid, &p), 0);
    try testing.expect(w.exists(w.path("data/pack/gmid/gmid.wasm")));
    var found: std.ArrayList(pk.Outdated) = .empty;
    var notes: std.ArrayList([]const u8) = .empty;
    try pk.outdated(ctx, w.a(), &gmid, &p, &found, &notes);
    try testing.expect(found.items.len == 0 and notes.items.len == 0);
    try u.expectFailed(try pk.sync(ctx, w.a(), &.{builtin("nosuch")}, &p), 1);
    try u.expectFailed(try pk.status(ctx, w.a(), &.{builtin("nosuch")}, &p), 1);
    try u.expectFailed(try pk.clean(ctx, w.a(), &.{}, &p), 0);
    try testing.expect(!w.exists(w.path("data/pack/gmid")));
}

test "list shows every built-in on or off, all off by default" {
    var arena: std.heap.ArenaAllocator = .init(u.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const off = try pk.list(a, &.{});
    const want_off = [_][]const u8{
        "gmid: built-in 2719c636401c off",
        "secular: built-in dba1561967dd off",
    };
    try testing.expectEqualDeep(@as([]const []const u8, &want_off), off.lines.items);
    var project_spec = builtin("gmid");
    project_spec.project = true;
    const on = try pk.list(a, &.{ project_spec, spec("dev", .{ .path = "/d" }) });
    try testing.expectEqualStrings("gmid: built-in 2719c636401c on (project)", on.lines.items[0]);
    try testing.expectEqualStrings("secular: built-in dba1561967dd off", on.lines.items[1]);
    try testing.expectEqualStrings("dev: path", on.lines.items[2]);
    try testing.expectEqual(3, on.lines.items.len);
}

test "Secular ships a module-less manifest with a skill" {
    var arena: std.heap.ArenaAllocator = .init(u.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const b = pk.builtinOf(&builtin("secular")).?;
    try testing.expectEqualStrings("secular_plugin", b.shipped);
    try testing.expectEqual(0, b.requested.len);
    const dir = std.Io.Dir.cwd();
    var env: std.process.Environ.Map = .init(a);
    const ctx: pk.Context = .{ .io = u.io, .gpa = a, .environ = &env };
    const manifest = try pk.sheets.manifestPath(&ctx, a, try shipped.path(a, "secular_plugin"));
    const text = (try pk.sheets.read(&ctx, a, .plugin, manifest)).ok;
    try testing.expect(u.has(text, "plugin secular\n"));
    try testing.expect(u.has(text, "  skill config/skill.md\n"));
    try testing.expect(!u.has(text, " path ") and !u.has(text, "grant"));
    const skill_path = try shipped.path(a, "secular_plugin/config/skill.md");
    const skill = try dir.readFileAlloc(u.io, skill_path, a, .limited(1 << 16));
    try testing.expect(skill.len <= 1024 and u.has(skill, "python.run"));
}
