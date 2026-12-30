//! How plugins get into the host and out of it: the default UI plugin loads first from the embedded
//! wasm, and a package the store writes into `lua/store.lua` loads without a restart and unloads
//! when it is gone (`hot.zig`).
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const config = @import("../../../entity/config/config.zig");
const packages = @import("../../packages/packages.zig");
const platform = @import("../../platform/platform.zig");
const bridge = @import("bridge.zig");
const guest = @import("test_guest.zig");
const hosts = @import("test_host.zig");
const hot = @import("hot.zig");
const lazy = @import("lazy.zig");
const doc = @import("../../../entity/doc/doc.zig");
const editor = @import("../../commands/editor.zig");
const palette = @import("../../commands/palette.zig");

const World = hosts.World;
const SHIM = @embedFile("pyshim.wasm");
const gpa = t.allocator;

test "~/.ssh goes to the shipped checks alone, the kit to the children granted it" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try t.environ.createMap(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    for ([_][2][]const u8{
        .{ "checks", "  grant read:PDK_ROOT\n" },
        .{ "gmid", "  grant read:PDK_ROOT\n" },
        .{ "cktimg", "" },
    }) |p| {
        const dir = packages.builtin.byName(p[0]).?.shipped;
        try tmp.dir.createDirPath(t.io, dir);
        const fmt = "schemify 1 project\n\nplugin {s} path pyshim.wasm\n  prefix {s}\n" ++
            "  child python3 plugin.py\n  grant spawn:python3\n{s}";
        const text = try std.fmt.allocPrint(a, fmt, .{ p[0], p[0], p[1] });
        const file = try std.fmt.allocPrint(a, "{s}/schemify.project", .{dir});
        try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = text });
    }
    var notes: std.ArrayList([]const u8) = .empty;
    var got: std.ArrayList(bridge.load.Pkg) = .empty;
    try bridge.load.processes(&ctx, a, .{
        .specs = &.{
            .{ .name = "checks", .source = .{ .builtin = "checks" } },
            .{ .name = "gmid", .source = .{ .builtin = "gmid" } },
            .{ .name = "cktimg", .source = .{ .builtin = "cktimg" } },
        },
        .pydirs = &.{try tmp.dir.realPathFileAlloc(t.io, ".", a)},
        .ro = &.{"/g"},
        .kit = &.{"/kit"},
        .checks = &.{"/ssh"},
        .notes = &notes,
    }, &got);
    try t.expectEqual(@as(usize, 3), got.items.len);
    try t.expectEqual(2, got.items[0].grants.len); // no `grant`: all it asks for
    const want = [_][]const []const u8{ &.{ "/g", "/kit", "/ssh" }, &.{ "/g", "/kit" }, &.{"/g"} };
    for (want, got.items) |x, p| {
        try t.expectEqual(x.len, p.child.?.ro.len);
        for (x, p.child.?.ro) |e, r| try t.expectEqualStrings(e, r);
    }
}

fn storeText(a: std.mem.Allocator, dir: []const u8, with_spec: bool) ![]const u8 {
    return storeSpec(a, .{ .name = "hot", .source = .{ .path = dir } }, with_spec);
}

fn storeSpec(a: std.mem.Allocator, spec: config.table.PackSpec, with_spec: bool) ![]const u8 {
    var file: config.store.StoreFile = .{};
    if (with_spec) try file.specs.append(a, spec);
    var out: std.ArrayList(u8) = .empty;
    try config.store.write(a, &file, &out);
    return out.items;
}

/// A project folder with the test guest as package `eye`, and the start's paths.
const Eye = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    spec: packages.PackSpec,
    paths: packages.Paths,

    fn init(x: *Eye, commands: []const []const u8, events: []const config.Event) !void {
        x.tmp = t.tmpDir(.{});
        x.arena = .init(gpa);
        const a = x.arena.allocator();
        try x.tmp.dir.createDirPath(t.io, "pkg");
        const base = try x.tmp.dir.realPathFileAlloc(t.io, ".", a);
        x.env = try t.environ.createMap(a);
        x.ctx = .{ .io = t.io, .gpa = gpa, .environ = &x.env };
        x.spec = .{
            .name = "eye",
            .source = .{ .path = try std.fs.path.join(a, &.{ base, "pkg" }) },
            .lazy_command = commands,
            .lazy_event = events,
        };
        x.paths = .{ .pack = base, .lock = base, .git = "git" };
    }

    fn deinit(x: *Eye) void {
        x.arena.deinit();
        x.tmp.cleanup();
    }

    fn install(x: *Eye) !void {
        const wasm = try guest.build(x.arena.allocator());
        try x.tmp.dir.writeFile(t.io, .{ .sub_path = "pkg/eye.wasm", .data = wasm });
    }

    /// The window at its start: the package is held, not loaded.
    fn world(x: *Eye, w: *World) !void {
        try w.initWith(.{ .load = false });
        errdefer w.deinit();
        w.b.io.ctx = &x.ctx;
        var notes: std.ArrayList([]const u8) = .empty;
        const a = x.arena.allocator();
        const specs: []const packages.PackSpec = &.{x.spec};
        const n = try bridge.load.user(&w.b.plugins, &x.ctx, a, specs, &x.paths, &notes);
        try t.expectEqual(0, n);
        try lazy.hold(w.b, specs, &x.paths, false);
        try w.frame(1000);
        try t.expectEqual(0, w.b.plugins.ids().len);
    }
};

test "a lazy package loads with its first command, which it answers" {
    var x: Eye = undefined;
    try x.init(&.{"gmid.hello"}, &.{});
    defer x.deinit();
    var w: World = undefined;
    try x.world(&w);
    defer w.deinit();
    try t.expect(w.e.commands.plugin.find("gmid.hello") != null);
    const rows = try palette.extra(&w.e, w.e.frame.allocator());
    try t.expectEqualStrings("gmid.hello", rows[rows.len - 1][0]); // the palette offers it
    // Its file is not there: the reason is said, and the package goes on waiting.
    const lost = try editor.queue.commandAnswered(&w.e, "gmid.hello", "");
    try w.frame(1100);
    try w.frame(1200);
    try t.expect(w.b.lazy.any());
    try t.expect(std.mem.indexOf(u8, w.e.status(), "eye") != null);
    gpa.free((try editor.queue.takeSaid(&w.e, lost)).?);
    try x.install();
    const ticket = try editor.queue.commandAnswered(&w.e, "gmid.hello", "");
    try w.frame(2000);
    try w.frame(2100);
    try t.expectEqual(1, w.b.plugins.ids().len);
    try t.expect(!w.b.lazy.any());
    const said = (try editor.queue.takeSaid(&w.e, ticket)).?;
    defer gpa.free(said);
    try t.expectEqualStrings("eye: hi", said); // the guest logs `hi` on every event
    try t.expect(w.e.commands.plugin.find("gmid.hello") != null); // its own row now
}

test "a lazy package loads with the first event it waits for, and with no other" {
    var x: Eye = undefined;
    try x.init(&.{}, &.{ .doc_opened, .saved });
    defer x.deinit();
    try x.install();
    var w: World = undefined;
    try x.world(&w);
    defer w.deinit();
    w.e.flags.sel_moved = true;
    try w.frame(2000);
    try t.expectEqual(0, w.b.plugins.ids().len);
    _ = try w.open("b.shcomp");
    try w.frame(3000);
    try t.expectEqual(1, w.b.plugins.ids().len);
}

test "a lazy package whose spec goes is held no more" {
    var x: Eye = undefined;
    try x.init(&.{"gmid.hello"}, &.{});
    defer x.deinit();
    var w: World = undefined;
    try x.world(&w);
    defer w.deinit();
    lazy.keepOnly(w.b, &.{}, false);
    try w.frame(2000);
    try w.frame(2100);
    try t.expect(!w.b.lazy.any());
    try t.expectEqual(null, w.e.commands.plugin.find("gmid.hello"));
}

test "a package the store installs loads at once and unloads when it is removed" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(t.io, "pkg");
    try tmp.dir.createDirPath(t.io, "cfg/lua");
    const wasm = try guest.build(a);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "pkg/hot.wasm", .data = wasm });
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const dir = try std.fs.path.join(a, &.{ base, "pkg" });
    const file = try std.fs.path.join(a, &.{ base, "cfg", config.store.FILE });
    var env = try t.environ.createMap(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    var w: World = undefined;
    try w.initWith(.{ .load = false });
    defer w.deinit();
    w.b.io.ctx = &ctx;
    const paths: packages.Paths = .{
        .pack = try std.fs.path.join(a, &.{ base, "pack" }),
        .lock = try std.fs.path.join(a, &.{ base, "lock" }),
        .git = "git",
    };
    try hot.watch(w.b, &ctx, std.fs.path.dirname(std.fs.path.dirname(file).?).?, &.{}, paths, &.{});
    try w.frame(2000);
    try t.expectEqual(@as(usize, 0), w.b.plugins.ids().len); // nothing written yet
    const with = try storeText(a, dir, true);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "cfg/lua/store.lua", .data = with });
    try w.frame(4000);
    try t.expectEqual(@as(usize, 1), w.b.plugins.ids().len);
    try t.expectEqualStrings("hot", w.b.plugins.name(w.b.plugins.ids()[0]).?);
    try w.frame(6000); // the load event: its commands are composed
    try t.expect(w.e.commands.plugin.find("gmid.hello") != null);
    const without = try storeText(a, dir, false);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "cfg/lua/store.lua", .data = without });
    try w.frame(8000);
    try t.expectEqual(@as(usize, 0), w.b.plugins.ids().len);
}

test "a package that comes or goes leaves the parts of the app loaded, which no spec names" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(t.io, "lua");
    try tmp.dir.writeFile(t.io, .{ .sub_path = config.store.FILE, .data = "" });
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const file = try std.fs.path.join(a, &.{ base, config.store.FILE });
    var env = try t.environ.createMap(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    var w: World = undefined;
    try w.initWith(.{}); // its plugin has no spec, as the Simulators page's module
    defer w.deinit();
    w.b.io.ctx = &ctx;
    const paths: packages.Paths = .{ .pack = base, .lock = file, .git = "git" };
    try hot.watch(w.b, &ctx, std.fs.path.dirname(std.fs.path.dirname(file).?).?, &.{}, paths, &.{});
    try w.frame(2000);
    try t.expectEqual(@as(usize, 1), w.b.plugins.ids().len);
}

test "an edit then its undo, with a plugin loaded, delivers without a panic" {
    var w: World = undefined;
    try w.initWith(.{});
    defer w.deinit();
    try w.frame(1);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ops = (try doc.optext.opsFromText(
        arena.allocator(),
        "insert wire n5aaaa 0 0 10 0\n",
        .shcomp,
    )).ok;
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    try editor.apply.commit(&w.e, &reqs, w.h, "a wire", ops);
    _ = try editor.apply.applyReqs(&w.e, &reqs);
    try w.frame(2);
    try editor.apply.pushReq(&w.e, &reqs, w.h, .undo);
    _ = try editor.apply.applyReqs(&w.e, &reqs);
    try w.frame(3);
    try w.frame(4);
    try t.expectEqual(@as(u32, 1), w.b.snapshots.rows(.wires));
    try t.expect(w.b.snapshots.check() == null);
}

test "a request the editor queued before the host's step is applied there (Undo from the toolbar)" {
    var w: World = undefined;
    try w.initWith(.{});
    defer w.deinit();
    try w.frame(1);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ops = (try doc.optext.opsFromText(
        arena.allocator(),
        "insert wire n5aaaa 0 0 10 0\n",
        .shcomp,
    )).ok;
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    try editor.apply.commit(&w.e, &reqs, w.h, "a wire", ops);
    _ = try editor.apply.applyReqs(&w.e, &reqs);
    try w.frame(2);
    // The frame's own list holds the Undo when step 11 runs, and nothing else is pending.
    try editor.apply.pushReq(&w.e, &reqs, w.h, .undo);
    _ = try w.b.deliver(&w.e, &reqs, 3);
    try t.expectEqual(@as(usize, 0), reqs.items.len);
    try t.expectEqual(@as(usize, 0), w.e.out.doc_changed.items.len); // delivered in the same call
}

test "a package with a child the store installs is there at once, its child not started" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(t.io, "pkg");
    try tmp.dir.createDirPath(t.io, "cfg/lua");
    const sh =
        \\read hello
        \\echo '{"abi":1,"prefix":"hp","functions":[],"tools":[]}'
        \\cat > /dev/null
        \\
    ;
    const manifest =
        \\schemify 1 project
        \\
        \\plugin hotp path pyshim.wasm
        \\  child /bin/sh plugin.sh
        \\  prefix hp
        \\  grant spawn:sh
        \\
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "pkg/plugin.sh", .data = sh });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "pkg/schemify.project", .data = manifest });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "pkg/pyshim.wasm", .data = SHIM });
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const dir = try std.fs.path.join(a, &.{ base, "pkg" });
    const file = try std.fs.path.join(a, &.{ base, "cfg", config.store.FILE });
    var env = try t.environ.createMap(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    var w: World = undefined;
    try w.initWith(.{ .load = false, .root = base });
    defer w.deinit();
    w.b.io.ctx = &ctx;
    const paths: packages.Paths = .{
        .pack = try std.fs.path.join(a, &.{ base, "pack" }),
        .lock = try std.fs.path.join(a, &.{ base, "lock" }),
        .git = "git",
    };
    try hot.watch(w.b, &ctx, std.fs.path.dirname(std.fs.path.dirname(file).?).?, &.{}, paths, &.{});
    const spec: config.table.PackSpec = .{
        .name = "hotp",
        .source = .{ .path = dir },
        .grant = &.{"spawn:sh"},
    };
    const text = try storeSpec(a, spec, true);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "cfg/lua/store.lua", .data = text });
    try w.frame(2000);
    try t.expect(w.b.runsProcess("hotp"));
    // No fault, and the package is listed for the agent.
    try w.frame(2100);
    try t.expect(!w.b.procs.?.isUp(0) and !w.b.procs.?.starting());
    try t.expectEqual(@as(u64, 0), w.b.plugins.health().recorded());
    try t.expectEqualStrings("hotp", w.b.packageList()[0].name);
}

test "a trusted project's packages load, and unload when it is no longer trusted" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(t.io, "pkg");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "pkg/proj.wasm", .data = try guest.build(a) });
    const dir = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "pkg" });
    var env = try t.environ.createMap(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    var w: World = undefined;
    try w.initWith(.{ .load = false });
    defer w.deinit();
    w.b.io.ctx = &ctx;
    var preview: config.Config = .{ .gpa = gpa, .arena_state = .init(gpa) };
    const spec: config.table.PackSpec = .{
        .name = "proj",
        .source = .{ .path = dir },
        .project = true,
    };
    try preview.table.packs.append(preview.arena_state.allocator(), spec);
    w.e.trust.preview = preview;
    try w.frame(1);
    try t.expectEqual(@as(usize, 0), w.b.plugins.ids().len); // asking: nothing is trusted
    w.e.trust.granted = true;
    try w.frame(2);
    try t.expectEqual(@as(usize, 1), w.b.plugins.ids().len);
    try t.expectEqualStrings("proj", w.b.plugins.name(w.b.plugins.ids()[0]).?);
    w.e.trust.granted = false; // Skip, or another project
    try w.frame(3);
    try t.expectEqual(@as(usize, 0), w.b.plugins.ids().len);
}

test "a package with a child the store drops stops, and the same name starts again" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(t.io, "pkg");
    try tmp.dir.createDirPath(t.io, "cfg/lua");
    const sh =
        \\read hello
        \\echo '{"abi":1,"prefix":"hp","functions":[],"tools":[]}'
        \\cat > /dev/null
        \\
    ;
    const manifest =
        \\schemify 1 project
        \\
        \\plugin hotp path pyshim.wasm
        \\  child /bin/sh plugin.sh
        \\  prefix hp
        \\  grant spawn:sh
        \\
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "pkg/plugin.sh", .data = sh });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "pkg/schemify.project", .data = manifest });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "pkg/pyshim.wasm", .data = SHIM });
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const dir = try std.fs.path.join(a, &.{ base, "pkg" });
    const file = try std.fs.path.join(a, &.{ base, "cfg", config.store.FILE });
    var env = try t.environ.createMap(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    var w: World = undefined;
    try w.initWith(.{ .load = false, .root = base });
    defer w.deinit();
    w.b.io.ctx = &ctx;
    const paths: packages.Paths = .{
        .pack = try std.fs.path.join(a, &.{ base, "pack" }),
        .lock = try std.fs.path.join(a, &.{ base, "lock" }),
        .git = "git",
    };
    try hot.watch(w.b, &ctx, std.fs.path.dirname(std.fs.path.dirname(file).?).?, &.{}, paths, &.{});
    const spec: config.table.PackSpec = .{
        .name = "hotp",
        .source = .{ .path = dir },
        .grant = &.{"spawn:sh"},
    };
    const on = try storeSpec(a, spec, true);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "cfg/lua/store.lua", .data = on });
    try w.frame(2000);
    try t.expect(w.b.runsProcess("hotp"));
    const slot = w.b.processIndex("hotp").?;
    const off = try storeSpec(a, spec, false);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "cfg/lua/store.lua", .data = off });
    try w.frame(4000);
    try t.expect(!w.b.runsProcess("hotp"));
    try t.expect(hot.idOf(w.b, "hotp") == null); // its module unloaded with it
    try t.expectEqual(@as(?u32, slot), w.b.processIndex("hotp")); // the slot stays
    // A start leaves out what an `off` line names, whichever file declares the spec.
    try t.expectEqual(1, (try hot.on(a, &.{spec}, &.{"other"})).len);
    try t.expectEqual(0, (try hot.on(a, &.{spec}, &.{ "other", "hotp" })).len);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "cfg/lua/store.lua", .data = on });
    try w.frame(6000);
    try t.expect(w.b.runsProcess("hotp"));
    try t.expectEqual(@as(?u32, slot), w.b.processIndex("hotp"));
}

test "a hostile guest (clipboard_set, a 5 KB run name) is answered, never a panic" {
    for ([_][]const u8{ "hostile_clipboard", "hostile_run" }) |name| {
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const rel = try std.fmt.allocPrint(a, "tests/fixtures/plugin/wat/{s}.wasm", .{name});
        const wasm = try std.Io.Dir.cwd().readFileAlloc(t.io, rel, a, .limited(1 << 20));
        var env = try t.environ.createMap(a);
        const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &env };
        var w: hosts.World = undefined;
        try w.initWith(.{ .wasm = wasm, .name = "bug", .grants = &.{"clipboard"} });
        defer w.deinit();
        w.b.io.ctx = &ctx;
        for (1..4) |f| try w.frame(f);
    }
}

test "a package is revoked by its commit: no module of its own, and a skill alone" {
    const COMMIT = "c78ff328585c6f98bf852c6685945255244fe315";
    const child = "\nplugin pk path pyshim.wasm\n  child /bin/sh plugin.sh\n  prefix pk\n  grant spawn:sh\n";
    const skill = "\nplugin pk\n  skill skill.md\n";
    const Case = struct { manifest: []const u8, head: []const u8, revoked: []const u8, loads: bool };
    const other = "1111111111111111111111111111111111111111";
    for ([_]Case{
        .{ .manifest = child, .head = COMMIT, .revoked = other, .loads = true },
        .{ .manifest = child, .head = COMMIT, .revoked = COMMIT, .loads = false },
        .{ .manifest = skill, .head = COMMIT, .revoked = other, .loads = true },
        .{ .manifest = skill, .head = COMMIT, .revoked = COMMIT, .loads = false },
        .{ .manifest = skill, .head = "ref: refs/heads/main", .revoked = COMMIT, .loads = false },
        .{ .manifest = skill, .head = "ref: refs/heads/old", .revoked = COMMIT, .loads = false },
        .{ .manifest = skill, .head = "ref: refs/heads/none", .revoked = COMMIT, .loads = true },
    }) |c| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        for ([_][]const u8{ "pkg/.git/refs/heads", "cfg/lua", "state/schemify/store" }) |d| {
            try tmp.dir.createDirPath(t.io, d);
        }
        const sh = "read h\necho '{\"abi\":1,\"prefix\":\"pk\",\"functions\":[],\"tools\":[]}'\n" ++
            "cat > /dev/null\n";
        for ([_][2][]const u8{
            .{ "pkg/plugin.sh", sh },
            .{ "pkg/skill.md", "# A skill\n" },
            .{ "pkg/schemify.project", try std.mem.concat(a, u8, &.{
                "schemify 1 project\n", c.manifest,
            }) },
            .{ "pkg/.git/HEAD", try std.mem.concat(a, u8, &.{ c.head, "\n" }) },
            .{ "pkg/.git/refs/heads/main", COMMIT ++ "\n" },
            .{ "pkg/.git/packed-refs", "# pack-refs\n" ++ COMMIT ++ " refs/heads/old\n" },
            .{ "state/schemify/store/revoked", try std.mem.concat(a, u8, &.{ c.revoked, "\n" }) },
        }) |f| try tmp.dir.writeFile(t.io, .{ .sub_path = f[0], .data = f[1] });
        const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
        var env = try t.environ.createMap(a);
        try env.put("XDG_STATE_HOME", try std.fs.path.join(a, &.{ base, "state" }));
        const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
        var w: World = undefined;
        try w.initWith(.{ .load = false, .root = base });
        defer w.deinit();
        w.b.io.ctx = &ctx;
        const spec: config.table.PackSpec = .{
            .name = "pk",
            .source = .{ .path = try std.fs.path.join(a, &.{ base, "pkg" }) },
            .grant = &.{"spawn:sh"},
        };
        try hot.watch(w.b, &ctx, try std.fs.path.join(a, &.{ base, "cfg" }), &.{}, .{
            .pack = try std.fs.path.join(a, &.{ base, "pack" }),
            .lock = try std.fs.path.join(a, &.{ base, "lock" }),
            .git = "git",
        }, &.{});
        const text = try storeSpec(a, spec, true);
        try tmp.dir.writeFile(t.io, .{ .sub_path = "cfg/lua/store.lua", .data = text });
        try w.frame(2000);
        try w.frame(2100);
        const listed = for (w.b.packageList()) |p| {
            // Where its on-demand skills are read from.
            if (std.mem.eql(u8, p.name, "pk")) break std.mem.endsWith(u8, p.dir, "/pkg");
        } else false;
        if (listed != c.loads) std.debug.print("{s} at {s}\n", .{ c.manifest, c.head });
        try t.expectEqual(c.loads, listed);
    }
}
