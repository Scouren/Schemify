//! Replay tests of the private installs: the Plugins tab's buttons over a package file, a local
//! bare repository standing in for a company's server, and a bundle; the organisation's policy; and
//! that no one but a click runs them.
// tidy: allow-file(missing-assertion) replay tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const packages = @import("../packages/packages.zig");
const platform = @import("../platform/platform.zig");
const config = @import("../../entity/config/config.zig");
const editor = @import("../commands/editor.zig");
const over = @import("test_overlay.zig");
const World = over.World;

fn git(w: *World, dir: []const u8, args: []const []const u8) ![]const u8 {
    const a = w.arena.allocator();
    const argv = try std.mem.concat(a, []const u8, &.{
        &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-C", dir }, args,
    });
    var out = try platform.process.spawn(&w.ctx, w.root, argv, "", &.{});
    defer out.deinit(t.allocator);
    if (out.status != 0) return error.Git;
    return a.dupe(u8, std.mem.trim(u8, out.bytes, " \n"));
}

/// Plugin folder `name` at `version` with `grants`, under the root.
fn plugin(
    w: *World,
    name: []const u8,
    version: []const u8,
    grants: []const []const u8,
) ![]const u8 {
    const a = w.arena.allocator();
    try w.tmp.dir.createDirPath(t.io, name);
    const put = struct {
        fn f(x: *World, n: []const u8, file: []const u8, text: []const u8) !void {
            const p = try std.fs.path.join(x.arena.allocator(), &.{ n, file });
            try x.tmp.dir.writeFile(t.io, .{ .sub_path = p, .data = text });
        }
    }.f;
    var m: std.ArrayList(u8) = .empty;
    var l: std.ArrayList(u8) = .empty;
    try m.print(a, "schemify 1 project\n\nplugin {s} path {s}.wasm\n", .{ name, name });
    try l.appendSlice(a, "schemify-listing 1\npublisher acme\n");
    for (grants) |g| {
        try m.print(a, "  grant {s}\n", .{g});
        try l.print(a, "grant {s} Reads what the sizing tables need\n", .{g});
    }
    const wasm = try std.Io.Dir.cwd().readFileAlloc(
        t.io,
        "tests/fixtures/plugin/hello.wasm",
        a,
        .unlimited,
    );
    try put(w, name, try std.fmt.allocPrint(a, "{s}.wasm", .{name}), wasm);
    try put(w, name, "schemify.project", m.items);
    try put(w, name, "listing", l.items);
    try put(w, name, "CHANGELOG.md", try std.fmt.allocPrint(a, "## {s}\n\n- x\n", .{version}));
    return w.path(name);
}

/// Commits `work`, tags it `tag` and pushes it to the bare repository `server`; the commit.
fn push(w: *World, work: []const u8, server: []const u8, tag: []const u8) ![]const u8 {
    if (!platform.fs.exists(t.io, server)) {
        _ = try git(w, w.root, &.{ "init", "-q", "--bare", "-b", "main", server });
        _ = try git(w, work, &.{ "init", "-q", "-b", "main" });
        _ = try git(w, work, &.{ "remote", "add", "origin", server });
    }
    _ = try git(w, work, &.{ "add", "-A" });
    _ = try git(w, work, &.{ "commit", "-q", "-m", tag });
    _ = try git(w, work, &.{ "tag", tag });
    _ = try git(w, work, &.{ "push", "-q", "origin", "main", "--tags" });
    return git(w, work, &.{ "rev-parse", "HEAD" });
}

fn open(w: *World) !void {
    w.sc().store.?.setup.url = ""; // private installs need no index
    var s = try w.frame();
    s = try w.click(&s, "activity.packages");
    _ = try w.frame();
}

fn status(w: *World, comptime prefix: []const u8) !void {
    _ = try w.until(struct {
        fn f(x: *World) bool {
            return std.mem.startsWith(u8, x.sc().ed.status(), prefix);
        }
    }.f);
}

fn asks(w: *World) !void {
    _ = try w.until(struct {
        fn f(x: *World) bool {
            return x.sc().ed.dialogs.open == .grants;
        }
    }.f);
}

fn press(w: *World, name: []const u8) !void {
    try w.cmd(name, "", name);
}

test "a package file installs after the dialog; Cancel, and any other caller, installs nothing" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const dir = try plugin(&w, "opamp", "1.2.0", &.{"read_project"});
    const p = (try packages.packDir(&w.ctx, a, dir, null)).ok;
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "the share.schemify-plugin", .data = p.bytes });
    try open(&w);
    // A path with a space, relative to the project.
    try w.cmd("store.from", "the share.schemify-plugin", "dialog.store.from");
    // Not from a plugin, a key or the command stream.
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    _ = try editor.dispatch.dispatch(
        &w.sc().ed,
        &reqs,
        "core.store.file",
        "",
        "core.store.file",
        .agent,
    );
    _ = try w.frame();
    try t.expect(w.sc().store.?.asking == null);
    try press(&w, "core.store.file");
    try asks(&w);
    const c = w.sc().ed.store.consent.?;
    try t.expectEqualStrings("opamp", c.name);
    try t.expectEqualStrings("Reads what the sizing tables need", c.rows[0].reason);
    try press(&w, "core.grants.cancel");
    _ = try w.frame();
    try t.expectEqualStrings("", try w.storeFile());
    try press(&w, "core.store.file");
    try asks(&w);
    try press(&w, "core.grants.ok");
    try status(&w, "Installed opamp 1.2.0");
    try t.expect(std.mem.indexOf(u8, try w.storeFile(), "file = ") != null);
    try t.expect(w.exists("data/pack/opamp"));
    try w.cmd("store.pick", "opamp", "store.pick");
    _ = try w.frame();
    const note = over.labelOf(w.sc(), "core.store.note.0");
    try t.expectEqualStrings("Installed from a file, not from the store", note);
    try press(&w, "core.store.uninstall");
    try status(&w, "Uninstalled opamp");
    try t.expectEqualStrings("", try w.storeFile());
}

test "a git install pins the tag's commit; a newer tag updates it, its new grant asked" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const dir = try plugin(&w, "bias", "1.0.0", &.{"read_project"});
    const server = try w.path("server.git");
    const first = try push(&w, dir, server, "v1.0.0");
    try open(&w);
    try w.cmd(
        "store.from",
        try std.fmt.allocPrint(a, "{s} v1.0.0", .{server}),
        "dialog.store.from",
    );
    try press(&w, "core.store.git");
    try asks(&w);
    try press(&w, "core.grants.ok");
    try status(&w, "Installed bias v1.0.0");
    try t.expect(std.mem.indexOf(u8, try w.storeFile(), first) != null);
    _ = try plugin(&w, "bias", "1.1.0", &.{ "read_project", "network" });
    const second = try push(&w, dir, server, "v1.1.0");
    try w.cmd("pkg.check", "", "");
    _ = try w.until(struct {
        fn f(x: *World) bool {
            return x.sc().store.?.shown_tags != null;
        }
    }.f);
    try w.cmd("store.pick", "bias", "store.pick");
    _ = try w.frame();
    try t.expectEqualStrings("Update to v1.1.0", over.labelOf(w.sc(), "core.store.update"));
    try press(&w, "core.store.update");
    try asks(&w);
    const rows = w.sc().ed.store.consent.?.rows;
    try t.expect(!rows[0].new and rows[1].new);
    try press(&w, "core.grants.ok");
    try status(&w, "Updated bias v1.1.0");
    try t.expect(std.mem.indexOf(u8, try w.storeFile(), second) != null);
    try w.cmd("store.from", "/nonexistent/repo.git", "dialog.store.from");
    try press(&w, "core.store.git");
    try status(&w, "cannot reach /nonexistent/repo.git");
}

test "a bundle installs, updates and uninstalls as one; a repeat is up to date" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const dir1 = try plugin(&w, "one", "1.0.0", &.{"read_project"});
    const one = (try packages.packDir(&w.ctx, a, dir1, null)).ok;
    const dir2 = try plugin(&w, "two", "2.0.0", &.{});
    const two = (try packages.packDir(&w.ctx, a, dir2, null)).ok;
    try w.tmp.dir.createDirPath(t.io, "repo");
    for ([_]@TypeOf(one){ one, two }) |p| {
        const f = try std.fmt.allocPrint(a, "repo/{s}", .{p.name});
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = f, .data = p.bytes });
    }
    const line = "plugin {s} file {s} {s}\n";
    const l1 = try std.fmt.allocPrint(
        a,
        line,
        .{ "one", one.name, &packages.sha256Hex(one.bytes) },
    );
    const l2 = try std.fmt.allocPrint(
        a,
        line,
        .{ "two", two.name, &packages.sha256Hex(two.bytes) },
    );
    const v1 = try std.fmt.allocPrint(a, "bundle acme 1.0.0\n{s}", .{l1});
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "repo/schemify.bundle", .data = v1 });
    const server = try w.path("acme.git");
    _ = try push(&w, try w.path("repo"), server, "v1");
    try open(&w);
    try w.cmd("store.from", server, "dialog.store.from");
    try press(&w, "core.store.bundle");
    try asks(&w);
    try press(&w, "core.grants.ok");
    try status(&w, "Installed bundle acme 1.0.0");
    try w.cmd("store.pick", "acme", "store.pick");
    _ = try w.frame();
    const it = w.sc().ed.store.picked().?;
    try t.expect(it.bundle);
    try t.expect(@import("../../entity/store/store.zig").items.byNameIn(w.sc().ed.store.items, "one") == null); // folded
    try press(&w, "core.store.bundle_update");
    try status(&w, "acme 1.0.0 is up to date");
    const v2 = try std.fmt.allocPrint(a, "bundle acme 1.1.0\n{s}", .{l2});
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "repo/schemify.bundle", .data = v2 });
    _ = try push(&w, try w.path("repo"), server, "v2");
    try press(&w, "core.store.bundle_update");
    try asks(&w);
    const rows = w.sc().ed.store.consent.?.rows;
    try t.expectEqualStrings("2.0.0: added", rows[0].reason);
    try t.expectEqualStrings("removed from the bundle", rows[rows.len - 1].reason);
    try press(&w, "core.grants.ok");
    try status(&w, "Updated bundle acme 1.1.0");
    const file = try w.storeFile();
    try t.expect(std.mem.indexOf(u8, file, "name = \"one\"") == null);
    try t.expect(std.mem.indexOf(u8, file, "bundle = \"acme\"") != null);
    const bundles = try w.tmp.dir.readFileAlloc(t.io, "user/lua/store.lua", a, .limited(1 << 12));
    try t.expect(std.mem.indexOf(u8, bundles, "-- bundle acme 1.1.0 ") != null);
    try w.cmd("store.pick", "acme", "store.pick");
    _ = try w.frame();
    try press(&w, "core.store.uninstall");
    try status(&w, "Uninstalled bundle acme");
    try t.expectEqualStrings("", try w.storeFile());
}

test "the organisation's policy: source, grant, approved bundle, publisher" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const dir = try plugin(&w, "bias", "1.0.0", &.{"network"});
    const server = try w.path("server.git");
    const commit = try push(&w, dir, server, "v1.0.0");
    const s = w.sc().store.?;
    const policy = struct {
        fn f(x: *World, text: []const u8) !void {
            const full = try std.mem.concat(
                x.arena.allocator(),
                u8,
                &.{ "schemify-policy 1\n", text },
            );
            const p = try config.policy.Policy.parse(x.arena.allocator(), full, .dev);
            x.sc().store.?.setup.policy = p.ok;
        }
    }.f;
    const url = s.setup.url;
    try open(&w);
    try w.cmd("store.from", server, "dialog.store.from");
    try policy(&w, "source index\n");
    try press(&w, "core.store.git");
    try status(&w, "bias: your organisation's policy does not allow git packages");
    try policy(&w, "grant read_project\n");
    try press(&w, "core.store.git");
    try status(&w, "bias: your organisation's policy does not allow the permission network");
    // A bundle from the approved place installs though git itself is closed; another does not.
    const text = try std.fmt.allocPrint(
        a,
        "bundle acme 1.0.0\nplugin bias git {s} {s}\n",
        .{ server, commit },
    );
    for ([_][]const u8{ "good.bundle", "bad.bundle" }) |f| {
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = f, .data = text });
    }
    try policy(&w, try std.fmt.allocPrint(a, "source bundle\nbundle {s}/good.bundle\n", .{w.root}));
    try w.cmd("store.from", "bad.bundle", "dialog.store.from");
    try press(&w, "core.store.bundle");
    try status(&w, "bias: your organisation's policy does not allow this bundle's packages");
    try w.cmd("store.from", "good.bundle", "dialog.store.from");
    try press(&w, "core.store.bundle");
    try asks(&w);
    try press(&w, "core.grants.cancel");
    _ = try w.frame();
    try t.expectEqualStrings("", try w.storeFile());
    // A listed package of a publisher that is not allowed: refused at the session too.
    s.setup.url = url;
    try policy(&w, "publisher acme\n");
    try w.cmd("pkg.check", "", "");
    _ = try w.until(struct {
        fn f(x: *World) bool {
            return std.mem.startsWith(u8, x.sc().ed.store.note, "Index serial 1");
        }
    }.f);
    try w.cmd("store.pick", "sizer", "store.pick");
    try press(&w, "core.store.install");
    _ = try w.frame();
    try press(&w, "core.grants.ok");
    try status(&w, "sizer: your organisation's policy does not allow packages from openfat");
    try t.expectEqualStrings("", try w.storeFile());
}

test "a built-in's page: its shipped logo, version, README and changelog, and its Disable" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const png = "\x89PNG\r\n\x1a\n" ++ @as([32]u8, @splat(0));
    for ([_][]const u8{ "simulators_plugin", "checks_plugin" }) |d| {
        const dir = try std.fmt.allocPrint(a, "py/{s}", .{d});
        try w.tmp.dir.createDirPath(t.io, dir);
        for ([_][2][]const u8{
            .{ "icon.png", png },
            .{ "README.md", "# It\n\n![x](https://tracker.example/x.png)\n" },
            .{ "CHANGELOG.md", "# Changelog\n\n## 1.4.2\n\n- Better.\n" },
        }) |f| try w.tmp.dir.writeFile(t.io, .{
            .sub_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, f[0] }),
            .data = f[1],
        });
    }
    const store = @import("overlay.zig");
    var set = w.sc().store.?.setup;
    set.pydirs = try a.dupe([]const u8, &.{try w.path("py")});
    w.sc().store.?.destroy();
    w.sc().store = try store.Session.create(t.allocator, &w.ctx, set);
    const lua = "return { builtin = \"checks\" }\n";
    try w.tmp.dir.createDirPath(t.io, "user/lua/plugins");
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "user/lua/plugins/checks.lua", .data = lua });
    try w.sc().store.?.readFile();
    try open(&w);
    try w.cmd("store.pick", "checks", "store.pick");
    _ = try w.frame();
    _ = try w.frame();
    const it = w.sc().ed.store.picked().?;
    try t.expect(it.have.installed());
    try t.expect(it.shown.icon != null);
    try t.expectEqualStrings("1.4.2, built-in", over.labelOf(w.sc(), "dialog.store.d.ver"));
    try t.expectEqualStrings("Built-in", over.labelOf(w.sc(), "core.store.note"));
    const md = over.valueOf(w.sc(), "dialog.store.d.readme");
    try t.expect(std.mem.startsWith(u8, md, "# It"));
    try t.expect(std.mem.indexOf(u8, md, "tracker") == null); // no image is ever fetched
    try w.cmd("store.page", "changelog", "dialog.store.page.changelog");
    _ = try w.frame();
    const log = over.valueOf(w.sc(), "dialog.store.d.readme");
    try t.expect(std.mem.indexOf(u8, log, "- Better.") != null);
    try press(&w, "core.store.disable");
    _ = try w.frame();
    try t.expect(std.mem.indexOf(u8, try w.storeFile(), "enabled = false") != null);
}
