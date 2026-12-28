//! A program a package offers, from core's dialog to the installed file: the dialog names the
//! site, the size and the licence and nothing downloads before Allow; what is allowed is the file
//! shown; another package cannot offer a Rack's name.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks

const std = @import("std");
const packages = @import("../packages/packages.zig");
const plugin_host = @import("../plugin/bridge/bridge.zig");
const overlay_test = @import("test_overlay.zig");

const t = std.testing;
const World = overlay_test.World;

/// Starts packages of only records, named and given by their `programs.records`.
fn start(w: *World, b: *plugin_host.Bridge, packs: []const [2][]const u8) !void {
    const a = w.arena.allocator();
    const specs = try a.alloc(packages.PackSpec, packs.len);
    for (specs, packs) |*s, p| {
        try w.tmp.dir.createDirPath(t.io, p[0]);
        try w.tmp.dir.writeFile(t.io, .{
            .sub_path = try std.fs.path.join(a, &.{ p[0], "schemify.project" }),
            .data = try std.fmt.allocPrint(a, "schemify 1 project\n\nplugin {s}\n" ++
                "  programs programs.records\n", .{p[0]}),
        });
        try w.tmp.dir.writeFile(t.io, .{
            .sub_path = try std.fs.path.join(a, &.{ p[0], "programs.records" }),
            .data = p[1],
        });
        s.* = .{ .name = p[0], .source = .{ .path = try w.path(p[0]) } };
    }
    var notes: std.ArrayList([]const u8) = .empty;
    const paths: packages.Paths = .{ .pack = "/none", .lock = "/none", .git = "git" };
    _ = try b.enableProcesses(&w.ctx, a, w.root, .{
        .specs = specs,
        .paths = &paths,
        .notes = &notes,
    });
    try t.expectEqual(0, notes.items.len);
    w.sc().store.?.setup.host = b;
}

test "Install of an offered program asks with its site, size and licence, then installs that file" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const b = try plugin_host.Bridge.create(t.allocator);
    defer b.destroy();
    const sum = try w.hello(a); // hello.tar.gz of the fixture
    const rows = try std.fmt.allocPrint(a, "schemify 1 programs\n" ++
        "program fast\n  title \"Fast one\"\n  group simulator\n  license MIT\n" ++
        "  release 2.1\n  program hello\n" ++
        "  archive {s} any file://{s}/hello.tar.gz {s} bytes 1300000 bin hello-1.0.0/bin\n", .{
        @tagName(@import("builtin").os.tag), w.root, sum,
    });
    const thief = try std.mem.replaceOwned(u8, a, rows, "program fast", "program ngspice");
    try start(&w, b, &.{ .{ "acme", rows }, .{ "thief", thief } });
    var s = try w.frame();
    s = try w.click(&s, "activity.packages");
    try t.expectEqual(1, w.sc().ed.store.offers.len);
    try w.cmd("sim.install", "fast", "");
    s = try w.frame();
    try t.expectEqualStrings("core.grants", w.sc().ed.dialogs.shown.?);
    const c = w.sc().ed.store.consent.?;
    try t.expectEqualStrings("Offered by", c.rows[0].word);
    try t.expectEqualStrings("a file on this computer", c.rows[1].reason);
    try t.expect(std.mem.indexOf(u8, c.rows[2].reason, "hello.tar.gz, 1.3 MB, sha256 ") != null);
    try t.expectEqualStrings("MIT", c.rows[3].reason);
    s = try w.click(&s, "core.grants.cancel");
    s = try w.frame();
    try t.expect(!w.exists("xdg/schemify/tools"));
    // Allowed: another file than the one shown is not it.
    var other: [64]u8 = @splat('0');
    try w.sc().ed.store.reqs.append(t.allocator, .{ .program = .{
        .id = "fast",
        .sha256 = &other,
        .remove = false,
    } });
    s = try w.frame();
    try t.expect(std.mem.indexOf(u8, w.sc().ed.status(), "the package changed") != null);
    try w.cmd("sim.install", "fast", "");
    s = try w.frame();
    s = try w.click(&s, "core.grants.ok");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return std.mem.startsWith(u8, x.sc().ed.status(), "Installed Fast one 2.1");
        }
    }.f);
    // It is the package's own: installed under its name, never on PATH.
    try t.expect(w.exists("xdg/schemify/tools/acme.fast-2.1/hello-1.0.0/bin/hello"));
    try t.expect(std.mem.indexOf(u8, w.env.get("PATH").?, "acme.fast") == null);
    s = try w.frame();
    const o = w.sc().ed.store.offers[0];
    try t.expectEqualStrings("2.1", o.installed);
    try t.expect(std.mem.endsWith(u8, o.found, "/hello-1.0.0/bin/hello"));
}

test "a Python environment: the dialog shows the lock file's sha256, and a changed one asks again" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const b = try plugin_host.Bridge.create(t.allocator);
    defer b.destroy();
    const hash: [64]u8 = @splat('a');
    const lock = "x==1.0 --hash=sha256:" ++ hash ++ "\n";
    const rows = "schemify 1 programs\nprogram envy\n  title Envy\n  group compiler\n" ++
        "  release 1\n  program envy\n  pip " ++ @tagName(@import("builtin").os.tag) ++
        " any script lock.txt\n";
    try start(&w, b, &.{.{ "acme", rows }});
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "acme/lock.txt", .data = "x @ file:///e.zip\n" });
    var s = try w.frame();
    s = try w.click(&s, "activity.packages");
    // One that pip could be turned with is refused before any dialog.
    try w.cmd("sim.install", "envy", "");
    s = try w.frame();
    try t.expect(std.mem.indexOf(u8, w.sc().ed.status(), "lock.txt: line 1: not `name==") != null);
    try t.expectEqual(null, w.sc().ed.store.consent);
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "acme/lock.txt", .data = lock });
    w.sc().store.?.offers_stale = true;
    s = try w.frame();
    const was = try asked(&w);
    // It changes while the dialog is open: what was allowed is not there any more.
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "acme/lock.txt", .data = "# new\n" ++ lock });
    s = try w.frame();
    s = try w.click(&s, "core.grants.ok");
    s = try w.until(struct {
        fn f(x: *World) bool {
            const said = x.sc().ed.status();
            return std.mem.indexOf(u8, said, "its lock file changed since you allowed it") != null;
        }
    }.f);
    try t.expect(!w.exists("xdg/schemify/tools/acme.envy-1"));
    s = try w.frame();
    const now = try asked(&w);
    try t.expect(!std.mem.eql(u8, was, now));
}

/// Presses Install of `envy`: the sha256 the dialog's answer is tied to.
fn asked(w: *World) ![]const u8 {
    try w.cmd("sim.install", "envy", "");
    _ = try w.frame();
    const c = w.sc().ed.store.consent orelse return error.NotAsked;
    try t.expectEqualStrings("Packages", c.rows[2].word);
    const shown = try std.fmt.allocPrint(w.arena.allocator(), "1 in lock.txt, sha256 {s}…{s}", .{
        c.program[0..8], c.program[56..],
    });
    try t.expectEqualStrings(shown, c.rows[2].reason);
    return w.arena.allocator().dupe(u8, c.program);
}
