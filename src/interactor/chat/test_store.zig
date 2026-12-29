//! The agent's store requests over the real app: `store.list` from a cold start fetches the index
//! on the store's worker and answers as a task; `store.install` asks the person (Deny and Ask mode
//! refuse), then the store's own permission dialog asks again (only the person's click installs,
//! never the agent's), then the install runs on the store's worker and the task answers;
//! `store.remove` and the PDK path follow the same door. The index is a signed file served from a
//! temporary directory (never the internet).
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const replay = @import("lcgf_app").replay;
const harness = @import("../harness/harness.zig");
const signed = @import("../../entity/signed/signed.zig");
const store = @import("../../entity/store/store.zig");
const platform = @import("../platform/platform.zig");
const editor = @import("../commands/editor.zig");
const plugin_host = @import("../plugin/bridge/bridge.zig");
const app_mod = @import("../../app.zig");

const App = app_mod.App;
const Screen = app_mod.Screen;
const Ed25519 = std.crypto.sign.Ed25519;

/// 2026-11-06 00:00 UTC.
const NOW: i64 = 1_793_923_200;
const WASM = "\x00asm\x01\x00\x00\x00";

fn pair() Ed25519.KeyPair {
    return Ed25519.KeyPair.generateDeterministic(@splat(9)) catch unreachable;
}

/// The store file a `World.init` starts with ("": none).
var preset: []const u8 = "";

const World = struct {
    arena: std.heap.ArenaAllocator,
    tmp: t.TmpDir,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    app: App,
    root: []const u8,

    /// The app over the fixture project; `session` also attaches the store's worker session
    /// on a local signed index of the plugin `sizer`.
    fn init(w: *World, session: bool) !void {
        w.arena = .init(t.allocator);
        const a = w.arena.allocator();
        w.tmp = t.tmpDir(.{});
        for ([_][]const u8{ "schemify.project", "amp.shcomp" }) |name| {
            const from = try std.fmt.allocPrint(a, "tests/fixtures/draw/proj/{s}", .{name});
            const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, from, a, .limited(1 << 20));
            try w.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = bytes });
        }
        w.root = try w.tmp.dir.realPathFileAlloc(t.io, ".", a);
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = "sizer.wasm", .data = WASM });
        try w.tmp.dir.createDirPath(t.io, "user/lua");
        if (preset.len > 0) {
            try w.tmp.dir.writeFile(t.io, .{ .sub_path = "user/lua/store.lua", .data = preset });
        }
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = "index", .data = try w.index(a) });
        w.env = try t.environ.createMap(t.allocator);
        w.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &w.env };
        const cell = try std.fs.path.join(a, &.{ w.root, "amp.shcomp" });
        w.app = .{ .ed = try Screen.create(&w.ctx, a, cell) };
        const screen = w.sc();
        screen.chat = try .create(t.allocator, &w.ctx, &screen.ed, .{ .root = w.root });
        if (!session) return;
        screen.store = try .create(t.allocator, &w.ctx, .{
            .root = try w.path("user"),
            .url = try std.fmt.allocPrint(a, "file://{s}/index", .{w.root}),
            .keys = try a.dupe(store.Key, &.{.{ .id = 1, .public = pair().public_key.toBytes() }}),
            .state = try w.path("state"),
            .paths = .{
                .pack = try w.path("data/pack"),
                .lock = try w.path("user/schemify-pack.lock"),
                .git = "git",
            },
            .now = NOW,
        });
    }

    fn index(w: *World, a: std.mem.Allocator) ![]const u8 {
        var sha: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(WASM, &sha, .{});
        const body = try std.fmt.allocPrint(a,
            \\schemify-index 1
            \\serial 1
            \\published 2026-11-01
            \\expires 2099-12-31
            \\entry lay
            \\publisher openfat
            \\kind tool
            \\license MIT
            \\categories layout
            \\summary A layout tool.
            \\readme
            \\release 1.0.0 url file://{s}/sizer.wasm {s}
            \\grant run_tools Needed to run its programs
            \\entry sizer
            \\publisher openfat
            \\kind plugin
            \\license MIT
            \\categories sizing docs
            \\summary gm/Id lookup tables, sizing and design-centering.
            \\readme
            \\release 0.4.1 url file://{s}/sizer.wasm {s}
            \\grant read_project Needed to read_project for the sizing tables
            \\release 0.3.0 url file://{s}/sizer.wasm {s}
            \\grant read_project Needed to read_project for the sizing tables
            \\key 1
            \\
        , .{
            w.root, &std.fmt.bytesToHex(sha, .lower),
            w.root, &std.fmt.bytesToHex(sha, .lower),
            w.root, &std.fmt.bytesToHex(sha, .lower),
        });
        return signed.sign(pair(), body, try a.alloc(u8, body.len + 139));
    }

    fn deinit(w: *World) void {
        w.app.deinit();
        w.env.deinit();
        w.tmp.cleanup();
        w.arena.deinit();
    }

    fn sc(w: *World) *Screen {
        return w.app.ed.?;
    }

    fn path(w: *World, rel: []const u8) ![]const u8 {
        return std.fs.path.join(w.arena.allocator(), &.{ w.root, rel });
    }

    fn exists(w: *World, rel: []const u8) bool {
        return platform.fs.exists(t.io, w.path(rel) catch unreachable);
    }

    fn storeFile(w: *World) ![]const u8 {
        const p = try w.path("user/lua/store.lua");
        return switch (try platform.fs.read(t.io, w.arena.allocator(), p)) {
            .ok => |b| b,
            .err => "",
        };
    }

    /// One frame (the screen's: the chat's door advances, then the store's session).
    fn frame(w: *World) !void {
        _ = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
        try w.sc().chat.?.h.tick();
    }

    /// Frames until `done` holds, at most ~5 s.
    fn until(w: *World, done: *const fn (*World) bool) !void {
        var n: usize = 0;
        while (!done(w)) : (n += 1) {
            if (n == 1000) {
                std.debug.print("status: {s}\n", .{w.sc().ed.status()});
                return error.Timeout;
            }
            try t.io.sleep(.fromMilliseconds(5), .awake);
            try w.frame();
        }
    }

    fn call(w: *World, name: []const u8, args: []const u8) !harness.Reply {
        return w.sc().chat.?.h.call(w.arena.allocator(), name, args);
    }

    /// The task `id`'s `task.status` text.
    fn status(w: *World, id: []const u8) ![]const u8 {
        const args = try std.fmt.allocPrint(w.arena.allocator(), "{{\"task\":\"{s}\"}}", .{id});
        return (try w.call("task.status", args)).done;
    }

    /// Whether task `id` left the running state.
    fn settled(w: *World, id: []const u8) bool {
        const s = w.status(id) catch return false;
        return std.mem.indexOf(u8, s, "\"state\":\"running\"") == null;
    }

    /// Runs a call that asks, and answers the person's `yes`; its reply.
    fn asked(w: *World, name: []const u8, args: []const u8, yes: bool) !harness.Reply {
        const q = try w.call(name, args);
        try t.expect(q == .ask);
        return w.sc().chat.?.h.answer(w.arena.allocator(), q.ask.id, yes);
    }
};

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

const SIZER = "{\"kind\":\"plugin\",\"name\":\"sizer\"}";

test "a cold store.list fetches the index on the worker and answers as a task" {
    var w: World = undefined;
    try w.init(true);
    defer w.deinit();
    const r = try w.call("store.list", "{}");
    try t.expect(has(r.done, "\"task\":\"t1\""));
    try t.expect(w.sc().ed.store.reqs.items.len == 1); // the refresh, queued for the worker
    try w.until(struct {
        fn f(x: *World) bool {
            return x.settled("t1");
        }
    }.f);
    const done = try w.status("t1");
    try t.expect(has(done, "\"state\":\"done\""));
    try t.expect(has(done, "\"name\":\"sizer\""));
    try t.expect(has(done, "\"installed\":false"));
    // Warm, the same read answers at once.
    try t.expect(has((try w.call("store.list", "{}")).done, "\"name\":\"sizer\""));
    const info = try w.call("store.info", "{\"kind\":\"plugin\",\"name\":\"sizer\"}");
    try t.expect(has(info.done, "\"latest\":\"0.4.1\""));
}

test "store.install: the person's yes, the store's permission dialog, then the worker" {
    var w: World = undefined;
    try w.init(true);
    defer w.deinit();
    const e = &w.sc().ed;
    // Deny: nothing is queued, no dialog opens.
    const no = try w.asked("store.install", SIZER, false);
    try t.expectEqualStrings("denied by you: store.install", no.err);
    try t.expect(e.store.reqs.items.len == 0 and e.dialogs.open == .none);
    // Allow: the index loads, the store's permission dialog asks, nothing installs yet.
    const yes = try w.asked("store.install", SIZER, true);
    try t.expect(has(yes.done, "\"task\":\"t1\""));
    try w.until(struct {
        fn f(x: *World) bool {
            return x.sc().ed.dialogs.open == .grants;
        }
    }.f);
    try t.expectEqualStrings("sizer", e.store.consent.?.name);
    try t.expect(has(try w.status("t1"), "\"state\":\"running\""));
    try t.expectEqualStrings("", try w.storeFile());
    // The agent cannot press the dialog's Allow: the command needs the person.
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    _ = try editor.dispatch.dispatch(e, &reqs, "core.grants.ok", "", "core.grants.ok", .agent);
    try t.expect(has(e.status(), "needs you"));
    try t.expect(e.store.consent != null and e.store.reqs.items.len == 0);
    try w.frame();
    try t.expectEqualStrings("", try w.storeFile());
    // The person's Allow queues the install; the worker writes the spec and the package.
    _ = try editor.dispatch.dispatch(e, &reqs, "core.grants.ok", "", "core.grants.ok", .user);
    try w.until(struct {
        fn f(x: *World) bool {
            return x.settled("t1");
        }
    }.f);
    const done = try w.status("t1");
    try t.expect(has(done, "\"state\":\"done\""));
    try t.expect(has(done, "Installed sizer 0.4.1"));
    try t.expect(has(try w.storeFile(), "read_project"));
    try t.expect(w.exists("data/pack/sizer"));
    // Remove: ask, then the worker drops the spec and the files.
    const rm = try w.asked("store.remove", SIZER, true);
    try t.expect(has(rm.done, "\"task\":\"t2\""));
    try w.until(struct {
        fn f(x: *World) bool {
            return x.settled("t2");
        }
    }.f);
    try t.expect(has(try w.status("t2"), "\"state\":\"done\""));
    try t.expectEqualStrings("", try w.storeFile());
    try t.expect(!w.exists("data/pack/sizer"));
}

test "the person cancelling the store's dialog fails the task; Ask mode refuses the call" {
    var w: World = undefined;
    try w.init(true);
    defer w.deinit();
    const e = &w.sc().ed;
    _ = try w.asked("store.install", SIZER, true);
    try w.until(struct {
        fn f(x: *World) bool {
            return x.sc().ed.dialogs.open == .grants;
        }
    }.f);
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    const cancel = "core.grants.cancel";
    _ = try editor.dispatch.dispatch(e, &reqs, cancel, "", cancel, .user);
    try w.until(struct {
        fn f(x: *World) bool {
            return x.settled("t1");
        }
    }.f);
    const failed = try w.status("t1");
    try t.expect(has(failed, "\"state\":\"failed\""));
    try t.expect(has(failed, "nothing installed"));
    try t.expectEqualStrings("", try w.storeFile());
    // Ask mode: only reads run; the install is refused before it asks.
    w.sc().chat.?.h.ports.ask_mode = true;
    const refused = try w.call("store.install", SIZER);
    try t.expect(refused == .err and has(refused.err, "denied in Ask"));
    try t.expect(try w.call("store.list", "{}") == .done);
}

test "Dangerously Allow does not lift the Store's permission window" {
    var w: World = undefined;
    try w.init(true);
    defer w.deinit();
    const e = &w.sc().ed;
    const c = w.sc().chat.?;
    c.programs.here = @splat(true);
    _ = try c.conv.rows.push(t.allocator, .note, .ok, "on", "");
    c.pane.allow = .on;
    _ = try w.asked("store.install", SIZER, true); // what the mode answers
    try w.until(struct {
        fn f(x: *World) bool {
            return x.sc().ed.dialogs.open == .grants;
        }
    }.f);
    for (0..20) |_| _ = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    try t.expect(c.pane.allow == .on and e.dialogs.open == .grants);
    try t.expectEqualStrings("", try w.storeFile());
    try t.expect(!w.settled("t1"));
}

test "a PDK install queues the PDKs tab's request" {
    var w: World = undefined;
    try w.init(false);
    defer w.deinit();
    const e = &w.sc().ed;
    const pdk_args = "{\"kind\":\"pdk\",\"name\":\"sky130\",\"version\":\"2025.01\"}";
    const r = try w.asked("store.install", pdk_args, true);
    try t.expect(has(r.done, "\"task\":\"t1\""));
    try t.expectEqual(@as(usize, 1), e.store.reqs.items.len);
    try t.expectEqualStrings("pdk.install", e.store.reqs.items[0].pdk.name);
    try t.expectEqualStrings("sky130 2025.01", e.store.reqs.items[0].pdk.args);
}

test "store.install with a version installs that release; an unknown one fails the task" {
    var w: World = undefined;
    try w.init(true);
    defer w.deinit();
    const e = &w.sc().ed;
    const old = "{\"kind\":\"plugin\",\"name\":\"sizer\",\"version\":\"0.3.0\"}";
    _ = try w.asked("store.install", old, true);
    try w.until(struct {
        fn f(x: *World) bool {
            return x.sc().ed.dialogs.open == .grants;
        }
    }.f);
    try t.expectEqualStrings("0.3.0", e.store.consent.?.version);
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    _ = try editor.dispatch.dispatch(e, &reqs, "core.grants.ok", "", "core.grants.ok", .user);
    try w.until(struct {
        fn f(x: *World) bool {
            return x.settled("t1");
        }
    }.f);
    try t.expect(has(try w.status("t1"), "Installed sizer 0.3.0"));
    try t.expect(has(try w.storeFile(), "0.3.0"));
    const bad = "{\"kind\":\"plugin\",\"name\":\"sizer\",\"version\":\"9.9.9\"}";
    _ = try w.asked("store.install", bad, true);
    try w.until(struct {
        fn f(x: *World) bool {
            return x.settled("t2");
        }
    }.f);
    const failed = try w.status("t2");
    try t.expect(has(failed, "\"state\":\"failed\"") and has(failed, "no release 9.9.9"));
}

test "packages.enable turns a built-in off in the store file, and asks for its grants to turn it on" {
    preset = "schemify.pack.add{ { builtin = \"gmid\" } }\n";
    defer preset = "";
    var w: World = undefined;
    try w.init(true);
    defer w.deinit();
    const e = &w.sc().ed;
    const stage = struct {
        fn f(x: *World) bool {
            return x.settled("t1");
        }
    }.f;
    const off = "{\"name\":\"gmid\",\"on\":\"no\"}";
    _ = try w.asked("packages.enable", off, true);
    try w.until(stage);
    try t.expect(has(try w.status("t1"), "Disabled gmid"));
    try t.expect(has(try w.storeFile(), "builtin = \"gmid\", enabled = false"));
    // Off already: the second ask has nothing to do.
    _ = try w.asked("packages.enable", off, true);
    try w.until(struct {
        fn f(x: *World) bool {
            return x.settled("t2");
        }
    }.f);
    try t.expect(has(try w.status("t2"), "already off"));
    // On: the store's permission dialog asks first; the person's Cancel changes nothing.
    const on = "{\"name\":\"gmid\",\"on\":\"yes\"}";
    _ = try w.asked("packages.enable", on, true);
    try w.until(struct {
        fn f(x: *World) bool {
            return x.sc().ed.dialogs.open == .grants;
        }
    }.f);
    try t.expectEqualStrings("Enable", e.store.consent.?.verb);
    try t.expectEqualStrings("gmid", e.store.consent.?.name);
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    const cancel = "core.grants.cancel";
    _ = try editor.dispatch.dispatch(e, &reqs, cancel, "", cancel, .user);
    try w.until(struct {
        fn f(x: *World) bool {
            return x.settled("t3");
        }
    }.f);
    try t.expect(has(try w.status("t3"), "\"state\":\"failed\""));
    try t.expect(has(try w.storeFile(), "enabled = false"));
}

test "store.install takes the layout kind, and names a kind that does not fit" {
    var w: World = undefined;
    try w.init(true);
    defer w.deinit();
    const e = &w.sc().ed;
    // A layout tool: the store's permission dialog asks, the person's Cancel changes nothing.
    _ = try w.asked("store.install", "{\"kind\":\"layout\",\"name\":\"lay\"}", true);
    try w.until(struct {
        fn f(x: *World) bool {
            return x.sc().ed.dialogs.open == .grants;
        }
    }.f);
    try t.expectEqualStrings("lay", e.store.consent.?.name);
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    const cancel = "core.grants.cancel";
    _ = try editor.dispatch.dispatch(e, &reqs, cancel, "", cancel, .user);
    try w.until(struct {
        fn f(x: *World) bool {
            return x.settled("t1");
        }
    }.f);
    try t.expect(has(try w.status("t1"), "nothing installed"));
    // The same row is no simulator.
    _ = try w.asked("store.install", "{\"kind\":\"sim\",\"name\":\"lay\"}", true);
    try w.until(struct {
        fn f(x: *World) bool {
            return x.settled("t2");
        }
    }.f);
    try t.expect(has(try w.status("t2"), "is a layout in the store, not a sim"));
}

/// How the store's index fails in `enableGmid`.
const IndexFault = enum { missing, untrusted };

/// The agent lists (the index is refused), then installs the built-in `gmid`: the person's
/// yes and the store's Enable dialog, and it is on with no index; the hot load starts it
/// from the app's Python bundle and its tools join the catalogue.
fn enableGmid(fault: IndexFault) !void {
    var w: World = undefined;
    try w.init(true);
    defer w.deinit();
    const e = &w.sc().ed;
    const session = w.sc().store.?;
    switch (fault) {
        .missing => try w.tmp.dir.deleteFile(t.io, "index"),
        .untrusted => {
            const other = Ed25519.KeyPair.generateDeterministic(@splat(7)) catch unreachable;
            const keys = [_]store.Key{.{ .id = 1, .public = other.public_key.toBytes() }};
            session.setup.keys = try w.arena.allocator().dupe(store.Key, &keys);
        },
    }
    // The hot load watches the store file, as the app's host does (with the Python bundle).
    const py = t.environ.getPosix("SCHEMIFY_SPRACK");
    var b = try plugin_host.Bridge.create(t.allocator);
    defer b.destroy();
    b.io.ctx = &w.ctx;
    const paths = session.setup.paths.?;
    const pydirs: []const []const u8 = if (py) |p| &.{p} else &.{};
    try plugin_host.hot.watch(b, &w.ctx, try w.path("user/lua/store.lua"), &.{}, paths, pydirs);

    _ = try w.call("store.list", "{}");
    try w.until(struct {
        fn f(x: *World) bool {
            return x.settled("t1");
        }
    }.f);
    try t.expect(has(e.store.note, "index was not read: "));
    _ = try w.asked("store.install", "{\"kind\":\"plugin\",\"name\":\"gmid\"}", true);
    try w.until(struct {
        fn f(x: *World) bool {
            return x.sc().ed.dialogs.open == .grants;
        }
    }.f);
    try t.expectEqualStrings("Enable", e.store.consent.?.verb);
    try t.expectEqualStrings("gmid", e.store.consent.?.name);
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    _ = try editor.dispatch.dispatch(e, &reqs, "core.grants.ok", "", "core.grants.ok", .user);
    try w.until(struct {
        fn f(x: *World) bool {
            return x.settled("t2");
        }
    }.f);
    const done = try w.status("t2");
    if (!has(done, "\"state\":\"done\"")) std.debug.print("{s}\n", .{done});
    try t.expect(has(done, "\"state\":\"done\"") and has(done, "Enabled gmid"));
    try t.expect(has(try w.storeFile(), "builtin = \"gmid\""));
    if (py == null) return; // no bundle (outside `nix develop`): the tools part skips
    e.now_ms = 1 << 40;
    _ = try plugin_host.hot.tick(b, e);
    try t.expect(b.runsProcess("gmid"));
    try t.expect(b.dyn().find("gmid.lookup") != null);
}

test "store.install of a built-in enables it from the bundle when the index is missing" {
    try enableGmid(.missing);
}

test "store.install of a built-in enables it from the bundle when the index key is unknown" {
    try enableGmid(.untrusted);
}
