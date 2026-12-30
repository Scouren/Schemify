//! The plugins that ship with the app: the table says what their manifests do, a `src` of a
//! repository without a rev is the shipped plugin, `list` shows each on or off, and none is locked
//! or fetched. The VCS built-ins (git hg jj svn p4) moved to the Version-Control store package: their
//! specs are refused with a note.

const std = @import("std");
const shipped = @import("../platform/shipped.zig");
const testing = std.testing;
const pk = @import("packages.zig");
const u = @import("test_util.zig");
const World = u.World;
const spec = u.spec;

fn builtin(name: []const u8) pk.PackSpec {
    return spec(name, .{ .builtin = name });
}

test "the table says what each plugin's manifest asks for, and why" {
    var arena: std.heap.ArenaAllocator = .init(u.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    const ctx: pk.Context = .{ .io = u.io, .gpa = a, .environ = &env };
    for (&pk.builtins) |*b| {
        const dir = try shipped.path(a, b.shipped);
        const m = (try pk.manifest(&ctx, a, dir)).ok;
        try testing.expectEqualStrings(b.name, m.name);
        try testing.expectEqualDeep(m.requested, try b.words(a));
        for (b.asks) |x| try testing.expect(x[1].len > 0);
        try testing.expect(b.summary.len > 0 and b.categories.len > 0);
        try testing.expect(std.mem.startsWith(u8, b.repo, "github.com/Scouren/"));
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
    const interop = spec("x", .{ .git = .{ .url = "https://github.com/Scouren/Interoperate" } });
    try testing.expectEqualStrings("interop", pk.builtinOf(&interop).?.name);
    for ([_][]const u8{
        "https://github.com/someone/GmId-Visualizer",      "https://github.com/Scouren/GmId-Visualizer-fork",
        "https://github.com/OpenFAT/GmId-Visualizer-fork", "https://github.com/someone/GmIdW",
    }) |url| {
        const s = spec("gmid", .{ .git = .{ .url = url } });
        try testing.expectEqual(null, pk.builtinOf(&s));
    }
    try testing.expectEqual(null, pk.builtinOf(&spec("gmid", .{ .path = "/x/gmid" })));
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
    // Without a grant line it has all it asks for: it is the app's own.
    s.grant = &.{};
    try testing.expectEqual(8, (try pk.locate(&w.ctx, w.a(), &s, &p)).ok.grants.len);
    const e = (try pk.locate(&w.ctx, w.a(), &builtin("nosuch"), &p)).err;
    try testing.expect(u.has(e, "gmid, interop, secular"));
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

test "list shows every built-in, on or off" {
    var arena: std.heap.ArenaAllocator = .init(u.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const off = try pk.list(a, &.{});
    try testing.expectEqual(pk.builtins.len, off.lines.items.len);
    for (off.lines.items) |l| try testing.expect(std.mem.endsWith(u8, l, ": built-in off"));
    var project_spec = builtin("gmid");
    project_spec.project = true;
    const dev = spec("dev", .{ .path = "/d" });
    const on = try pk.list(a, &.{ builtin("checks"), project_spec, dev });
    try testing.expectEqualStrings("checks: built-in on", on.lines.items[0]);
    try testing.expectEqualStrings("gmid: built-in on (project)", on.lines.items[2]);
    try testing.expectEqualStrings("dev: path", on.lines.items[pk.builtins.len]);
}

test "Secular ships a module-less manifest with a skill" {
    var arena: std.heap.ArenaAllocator = .init(u.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const b = pk.builtinOf(&builtin("secular")).?;
    try testing.expectEqualStrings("secular_plugin", b.shipped);
    try testing.expectEqual(0, b.asks.len);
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
