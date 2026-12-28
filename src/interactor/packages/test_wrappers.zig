//! Wrapper packages (plan decisions 9–11): a directory with `simulator.records` locks as a
//! `simulator` row, installs off until its grant is given, and a project's pinned wrapper
//! runs only while its records file still hashes to the project lock.

const std = @import("std");
const testing = std.testing;
const pk = @import("packages.zig");
const u = @import("test_util.zig");

const World = u.World;
const spec = u.spec;

const RECORDS = "simulator espice\n";

test "a simulator wrapper locks by kind and stays off until consented" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const p = w.paths();
    try w.write("wrap/simulator.records", RECORDS);
    var s = spec("espice", .{ .path = w.path("wrap") });
    const off = try pk.sync(&w.ctx, w.a(), &.{s}, &p);
    try u.expectFailed(off, 1);
    try testing.expect(u.has(off.lines.items[0], "wrapper installed but off"));
    try testing.expect(u.has(off.lines.items[0], "grant = { 'run_python' }"));
    try testing.expect(u.has(try w.read(p.lock), "locked simulator espice path"));
    var got = try pk.wrappers(&w.ctx, w.a(), &.{s}, &p, null, .simulator);
    try testing.expectEqual(1, got.installed.len);
    try testing.expectEqual(0, got.consented.len);
    s.grant = &.{pk.RUN_PYTHON};
    try u.expectFailed(try pk.sync(&w.ctx, w.a(), &.{s}, &p), 0);
    got = try pk.wrappers(&w.ctx, w.a(), &.{s}, &p, null, .simulator);
    try testing.expectEqualStrings("espice", got.consented[0]);
    try testing.expectEqualStrings(w.path("wrap"), got.installed[0].dir);
    const none = try pk.wrappers(&w.ctx, w.a(), &.{s}, &p, null, .layout);
    try testing.expectEqual(0, none.installed.len);
}

test "a project's pinned wrapper runs only while it hashes to the lock" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const proj: pk.Paths = .{
        .pack = w.path("proj/.schemify/pack"),
        .lock = w.path("proj/schemify-pack.lock"),
        .git = "git",
    };
    try w.write("proj/.schemify/pack/espice/simulator.records", RECORDS);
    const hash = pk.sha256Hex(RECORDS);
    try w.write("proj/schemify-pack.lock", try std.fmt.allocPrint(
        w.a(),
        "schemify 1 lock\n\nlocked simulator espice path - {s}\n",
        .{&hash},
    ));
    const ok = try pk.wrappers(&w.ctx, w.a(), &.{}, null, .{ .paths = proj }, .simulator);
    try testing.expectEqualStrings("espice", ok.consented[0]);
    try testing.expectEqual(0, ok.notes.len);
    try w.write("proj/.schemify/pack/espice/simulator.records", "simulator espice\n# moved\n");
    const moved = try pk.wrappers(&w.ctx, w.a(), &.{}, null, .{ .paths = proj }, .simulator);
    try testing.expectEqual(0, moved.installed.len);
    try testing.expect(u.has(moved.notes[0], "differs from the project lock"));
}

test "a layout wrapper is the layout kind and asks for run_tools" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const p = w.paths();
    try w.write("lay/layout.records", "layout magic\n");
    var s = spec("mag", .{ .path = w.path("lay") });
    const off = try pk.sync(&w.ctx, w.a(), &.{s}, &p);
    try u.expectFailed(off, 1);
    try testing.expect(u.has(off.lines.items[0], "grant = { 'run_tools' }"));
    try testing.expect(u.has(try w.read(p.lock), "locked layout mag path"));
    s.grant = &.{pk.RUN_TOOLS};
    const got = try pk.wrappers(&w.ctx, w.a(), &.{s}, &p, null, .layout);
    try testing.expectEqualStrings("mag", got.consented[0]);
    const sims = try pk.wrappers(&w.ctx, w.a(), &.{s}, &p, null, .simulator);
    try testing.expectEqual(0, sims.installed.len);
}

const CHILD = "schemify 1 project\n\nplugin mysize path pyshim.wasm\n  prefix mysize\n" ++
    "  tools tools.records\n  skill skill.md\n  child python3 plugin.py\n" ++
    "  grant spawn:python3\n  grant read_project\n";

test "a plugin's child names its command, and its consent is the spawn grant" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const p = w.paths();
    try w.write("proc/schemify.project", CHILD);
    try w.write("proc/pyshim.wasm", "\x00asm");
    var s = spec("mysize", .{ .path = w.path("proc") });
    const got = (try pk.locate(&w.ctx, w.a(), &s, &p)).ok;
    try testing.expectEqualStrings("mysize", got.child.?.prefix);
    try testing.expectEqual(2, got.child.?.argv.len);
    try testing.expectEqualStrings("python3", got.child.?.argv[0]);
    try testing.expectEqualStrings(w.path("proc/tools.records"), got.child.?.tools);
    try testing.expectEqualStrings(w.path("proc/skill.md"), got.extras.skill);
    try testing.expectEqual(2, got.denied.len); // spawn:python3, read_project
    s.grant = &.{ "read_project", "spawn:python3" };
    const ok = (try pk.locate(&w.ctx, w.a(), &s, &p)).ok;
    try testing.expectEqual(0, ok.denied.len);
    // A package need not ship the shim: the app supplies it. Any other missing module is not
    // installed.
    try w.write("proc/pyshim.wasm", "");
    try std.Io.Dir.cwd().deleteFile(w.ctx.io, w.path("proc/pyshim.wasm"));
    try testing.expect((try pk.locate(&w.ctx, w.a(), &s, &p)) == .ok);
    const other = "schemify 1 project\n\nplugin mysize path mod.wasm\n";
    try w.write("proc/schemify.project", other);
    try testing.expect(u.has((try pk.locate(&w.ctx, w.a(), &s, &p)).err, "not installed"));
    // The old process form is refused, a child needs a module and a prefix, and a package
    // with no module needs a skill or Python.
    const old = "schemify 1 project\n\nplugin mysize path plugin.py\n  runtime process\n";
    try w.write("proc/schemify.project", old);
    try testing.expect((try pk.locate(&w.ctx, w.a(), &s, &p)) == .err);
    try w.write("proc/schemify.project", "schemify 1 project\n\nplugin m\n  child python3 x.py\n");
    try testing.expect(u.has((try pk.locate(&w.ctx, w.a(), &s, &p)).err, "needs the module"));
    try w.write("proc/schemify.project", "schemify 1 project\n\nplugin m\n");
    try testing.expect(u.has((try pk.locate(&w.ctx, w.a(), &s, &p)).err, "a `skill`, `python`"));
    try w.write("proc/schemify.project", "schemify 1 project\n\nplugin m\n  skill s.md\n");
    const bare = (try pk.locate(&w.ctx, w.a(), &s, &p)).ok;
    try testing.expectEqualStrings("", bare.module.file);
    try testing.expectEqualStrings(w.path("proc/s.md"), bare.extras.skill);
}
