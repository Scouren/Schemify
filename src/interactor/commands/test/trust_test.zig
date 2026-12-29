//! The project trust dialog over a real editor and a temporary project (run from the
//! repository root): a project with an untrusted init file asks once, its rows name the
//! packages, only a click on the dialog's own button answers, Trust records the digest in
//! the `trusted-projects` file and asks for a reload, Skip records nothing, a digest already
//! listed asks nothing, and a changed file asks again.

// tidy: allow-file(allocation-in-loop) fixtures built once per test

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const format = @import("../../../entity/format/format.zig");
const platform = @import("../../platform/platform.zig");
const session_mod = @import("../../../entity/session/session.zig");
const ed = @import("../editor.zig");
const dispatch = @import("../dispatch.zig");
const apply = @import("../apply.zig");
const trust_cmd = @import("../trust_cmd.zig");
const Editor = ed.Editor;
const gpa = t.allocator;

const MANIFEST = "schemify 1 project\n  init init.lua\n";
const PLAIN = "schemify.opt.snap = 5\n";
const WITH_PACK = "schemify.pack.add({ { path = 'plugins/x', name = 'x' } })\n";

const Bed = struct {
    tmp: t.TmpDir,
    root: [:0]u8,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    e: Editor,

    fn init(b: *Bed, init_lua: []const u8) !void {
        b.tmp = t.tmpDir(.{});
        errdefer b.tmp.cleanup();
        b.root = try b.tmp.dir.realPathFileAlloc(t.io, ".", gpa);
        errdefer gpa.free(b.root);
        try b.tmp.dir.writeFile(t.io, .{ .sub_path = "init.lua", .data = init_lua });
        var diags: std.ArrayList(format.Diagnostic) = .empty;
        defer diags.deinit(gpa);
        const p = try doc.project.Project.init(gpa, MANIFEST, null, 7, &diags);
        const s = try session_mod.Session.init(gpa, b.root, &.{b.root});
        b.e = .init(gpa, p, s);
        b.env = try t.environ.createMap(gpa);
        b.ctx = .{ .io = t.io, .gpa = gpa, .environ = &b.env };
        b.e.sim.ctx = &b.ctx;
    }

    fn deinit(b: *Bed) void {
        b.e.deinit();
        b.env.deinit();
        gpa.free(b.root);
        b.tmp.cleanup();
    }

    fn click(b: *Bed, name: []const u8, node: []const u8) !void {
        var reqs: apply.Reqs = .empty;
        defer reqs.deinit(gpa);
        _ = try dispatch.dispatch(&b.e, &reqs, name, "", node, .user);
    }
};

test "an untrusted init file asks, and only its own button answers" {
    var b: Bed = undefined;
    try b.init(WITH_PACK);
    defer b.deinit();
    const e = &b.e;
    try t.expect(try trust_cmd.prompt(e));
    try t.expect(e.dialogs.open == .plugins);
    try t.expectEqualStrings("core.trust", e.dialogs.shown.?);
    const init = e.trust.init.?;
    try t.expectEqualStrings("init.lua", init.rel);
    try t.expectEqual(@as(usize, 1), init.rows.len);
    try t.expect(std.mem.startsWith(u8, init.rows[0], "x (path "));
    try t.expect(std.mem.endsWith(u8, init.rows[0], "plugins/x): no grants; download"));
    try t.expect(init.missing());
    // Once per project: no second question while this one waits, nor after it.
    try t.expect(!try trust_cmd.prompt(e));
    // Never from another node, a key or a script.
    try b.click("core.trust.ok", "");
    try t.expectEqualStrings("core.trust.ok: answers only its dialog's button", e.status());
    try b.click("core.trust.ok", "some.plugin.button");
    try t.expect(e.dialogs.open == .plugins and !e.trust.granted);
    try t.expectEqual(@as(usize, 0), e.trust.trusted.items.len);
    // Skip: the plugins stay off, nothing is recorded.
    try b.click("core.trust.skip", "core.trust.skip");
    try t.expect(e.dialogs.open == .none and e.trust.init == null and !e.trust.granted);
    try t.expectEqual(@as(usize, 0), e.trust.trusted.items.len);
    try t.expectEqual(@as(usize, 0), e.saves.plain.items.len);
    const off = "project plugins off (x): values keep their cached results";
    try t.expectEqualStrings(off, e.status());
    try t.expectEqual(@as(usize, 0), e.trust.projectSpecs().len);
}

test "trust records the digest in the state file and asks for a reload" {
    var b: Bed = undefined;
    try b.init(PLAIN);
    defer b.deinit();
    const e = &b.e;
    const dir = try std.fs.path.join(gpa, &.{ b.root, "state" });
    defer gpa.free(dir);
    try e.trust.attach(gpa, dir, null);
    try t.expect(try trust_cmd.prompt(e));
    try t.expectEqual(@as(usize, 0), e.trust.init.?.rows.len);
    const digest = try gpa.dupe(u8, &e.trust.init.?.digest);
    defer gpa.free(digest);
    try b.click("core.trust.ok", "core.trust.ok");
    try t.expect(e.dialogs.open == .none and e.trust.granted and e.trust.init == null);
    try t.expect(e.trust.isTrusted(digest));
    try t.expect(e.saves.project_reload);
    try t.expectEqual(@as(usize, 1), e.saves.plain.items.len);
    const w = e.saves.plain.items[0];
    try t.expect(std.mem.endsWith(u8, w.path, "state/trusted-projects"));
    try t.expectEqualStrings(digest, w.bytes[0..64]);
    try t.expectEqual(@as(usize, 65), w.bytes.len);
    // A later session reads the file back: the same content asks nothing.
    var b2: Bed = undefined;
    try b2.init(PLAIN);
    defer b2.deinit();
    try b2.e.trust.attach(gpa, dir, w.bytes);
    try t.expect(!try trust_cmd.prompt(&b2.e));
    try t.expect(b2.e.trust.granted and b2.e.dialogs.open == .none);
    // Changed content is a new digest: asked again.
    var b3: Bed = undefined;
    try b3.init("schemify.opt.snap = 6\n");
    defer b3.deinit();
    try b3.e.trust.attach(gpa, dir, w.bytes);
    try t.expect(try trust_cmd.prompt(&b3.e));
    try t.expect(!b3.e.trust.granted and b3.e.dialogs.open == .plugins);
}

test "a project with no init file and no settings file asks nothing" {
    var b: Bed = undefined;
    try b.init(PLAIN);
    defer b.deinit();
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    b.e.project.deinit(gpa);
    b.e.project = try doc.project.Project.init(gpa, null, null, 7, &diags);
    try t.expect(!try trust_cmd.prompt(&b.e));
    try t.expect(b.e.dialogs.open == .none and b.e.trust.init == null);
}

/// Polls until the download lands (bounded: the path spec fails at once).
fn land(e: *Editor) !void {
    var n: usize = 0;
    while (e.trust.fetching() and n < 2000) : (n += 1) {
        _ = try trust_cmd.poll(e);
        t.io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    try t.expect(!e.trust.fetching());
}

test "the download runs on a worker; a failure keeps the question, a closed dialog trusts nothing" {
    var b: Bed = undefined;
    try b.init(WITH_PACK);
    defer b.deinit();
    const e = &b.e;
    try t.expect(try trust_cmd.prompt(e));
    // Trust returns at once with the download in flight and the dialog saying so.
    try b.click("core.trust.ok", "core.trust.ok");
    try t.expect(e.trust.fetching());
    try t.expectEqualStrings("core.trust", e.dialogs.shown.?);
    try t.expectEqualStrings("Downloading x...", e.dialogs.open.plugins.note);
    // Another click while it runs answers nothing; the frame does not re-ask either.
    try b.click("core.trust.skip", "core.trust.skip");
    try t.expect(e.dialogs.open == .plugins and e.trust.init != null);
    try t.expect(!try trust_cmd.prompt(e));
    try land(e);
    try t.expect(e.dialogs.open == .plugins and e.trust.init != null);
    const note = e.dialogs.open.plugins.note;
    try t.expect(std.mem.startsWith(u8, note, "Download failed: x: error: "));
    try t.expectEqual(@as(usize, 0), e.trust.trusted.items.len);
    try t.expect(!e.trust.granted and !e.saves.project_reload);
    // A dialog closed while the download runs: whatever lands trusts nothing.
    try b.click("core.trust.ok", "core.trust.ok");
    try t.expect(e.trust.fetching());
    e.closeDialog();
    try land(e);
    try t.expectEqualStrings("trust: the dialog was closed, nothing is trusted", e.status());
    try t.expectEqual(@as(usize, 0), e.trust.trusted.items.len);
    try t.expect(!e.trust.granted);
}

test "a trusted project's init file lays its options and steps over the user's config" {
    const config = @import("../../../entity/config/config.zig");
    var b: Bed = undefined;
    try b.init("schemify.opt.snap = 5\n" ++
        "schemify.step(\"drc\", { tool = \"calibre\", deck = \"/cad/drc.rul\", " ++
        "host = \"lab1\" })\n");
    defer b.deinit();
    const e = &b.e;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var reqs: std.ArrayList(config.Request) = .empty;
    const user = "schemify.opt.snap = 2\nschemify.step(\"drc\", { tool = \"magic\" })\n" ++
        "schemify.pack.add({ { path = '/u/mine', name = 'mine' } })\n";
    var cfg = try config.Config.fromSource(gpa, user, "/cfg", &.{}, arena.allocator(), &reqs);
    defer cfg.deinit();
    ed.settings_cmd.attach(e, &cfg);
    try t.expectEqualStrings("magic", cfg.table.steps[0].?.tool);
    try t.expect(try trust_cmd.prompt(e));
    try b.click("core.trust.ok", "core.trust.ok");
    try t.expect(e.trust.granted);
    try t.expectEqualStrings("calibre", cfg.table.steps[0].?.tool);
    try t.expectEqualStrings("lab1", cfg.table.steps[0].?.host);
    try t.expectEqual(config.settings.Layer.project, cfg.table.steps_src[0]);
    try t.expectEqual(@as(i32, 5000), e.opts.snap); // milli-units
    // The config's packages stay the user's (the plugin host has the project's).
    try t.expectEqual(@as(usize, 1), cfg.table.packs.items.len);
    try t.expect(ed.settings_cmd.projectOpen(e)); // trusted: Settings may write its scope
}

test "a project not trusted keeps its settings file: its tab asks again instead" {
    const config = @import("../../../entity/config/config.zig");
    const FILE = "-- the team's\nschemify.opt.snap = 2.5\n";
    var b: Bed = undefined;
    try b.init(PLAIN);
    defer b.deinit();
    const e = &b.e;
    e.project.manifest.init = null; // only the settings file is there to trust
    try b.tmp.dir.createDirPath(t.io, "lua");
    try b.tmp.dir.writeFile(t.io, .{ .sub_path = config.settings.FILE, .data = FILE });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var reqs: std.ArrayList(config.Request) = .empty;
    var cfg = try config.Config.fromSource(gpa, "", null, &.{}, arena.allocator(), &reqs);
    defer cfg.deinit();
    ed.settings_cmd.attach(e, &cfg);
    const Now = struct {
        fn file(w: *Bed, want: []const u8) !void {
            const max: std.Io.Limit = .limited(1 << 16);
            const got = try w.tmp.dir.readFileAlloc(t.io, config.settings.FILE, gpa, max);
            defer gpa.free(got);
            try t.expectEqualStrings(want, got);
        }
    };
    try t.expect(try trust_cmd.prompt(e));
    try b.click("core.trust.skip", "core.trust.skip");
    try b.click("view.settings", "");
    try b.click("settings.scope.project", "");
    try t.expect(e.dialogs.open == .none);
    try ed.settings_cmd.write(e, .project, "grid", "25");
    try Now.file(&b, FILE);
    try t.expect(try trust_cmd.prompt(e));
    try b.click("core.trust.ok", "core.trust.ok");
    try t.expectEqual(@as(i32, 2500), e.opts.snap);
    try ed.settings_cmd.write(e, .project, "grid", "25");
    try Now.file(&b, FILE ++ "schemify.opt.grid = 25\n");
}

test "Settings writing a trusted project's file trusts what it wrote: no question next time" {
    const config = @import("../../../entity/config/config.zig");
    var b: Bed = undefined;
    try b.init(PLAIN);
    defer b.deinit();
    const e = &b.e;
    const dir = try std.fs.path.join(gpa, &.{ b.root, "state" });
    defer gpa.free(dir);
    try e.trust.attach(gpa, dir, null);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var reqs: std.ArrayList(config.Request) = .empty;
    var cfg = try config.Config.fromSource(gpa, "", null, &.{}, arena.allocator(), &reqs);
    defer cfg.deinit();
    ed.settings_cmd.attach(e, &cfg);
    try t.expect(try trust_cmd.prompt(e));
    try b.click("core.trust.ok", "core.trust.ok");
    try t.expectEqual(@as(usize, 1), e.trust.trusted.items.len);
    try b.click("view.settings.layout", "");
    try b.click("settings.scope.project", "");
    var reqs2: apply.Reqs = .empty;
    defer reqs2.deinit(gpa);
    _ = try dispatch.dispatch(e, &reqs2, "settings.step", "erc-tool-klayout", "", .user);
    const written = try b.tmp.dir.readFileAlloc(t.io, "lua/tools.lua", gpa, .limited(1 << 16));
    defer gpa.free(written);
    const row = "schemify.step(\"erc\", { tool = \"klayout\" })";
    try t.expect(std.mem.indexOf(u8, written, row) != null);
    try t.expectEqual(@as(usize, 2), e.trust.trusted.items.len);
    // Opening the project again asks nothing: the digest with the new file is trusted.
    gpa.free(e.trust.asked.?);
    e.trust.asked = null;
    e.closeDialog();
    try t.expect(!try trust_cmd.prompt(e));
    try t.expect(e.trust.granted);
}
