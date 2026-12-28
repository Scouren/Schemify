//! The settings, init-file and store executors through the tool door: every write asks first, every
//! time, and a no writes nothing; a `user_only` option is denied; `config.stage` shows its diff in
//! the ask and names the program lines it adds; a store call reaches the app's store only after the
//! person's yes.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const config = @import("../../../entity/config/config.zig");
const call = @import("call.zig");
const ports = @import("ports.zig");

/// The app's store, recorded.
const Store = struct {
    said: std.ArrayList(u8) = .empty,
    a: Allocator,

    fn port(s: *Store) ports.Store {
        return .{ .ctx = s, .run = run };
    }

    fn run(
        ctx: *anyopaque,
        a: Allocator,
        verb: ports.Store.Verb,
        kind: []const u8,
        name: []const u8,
        arg: []const u8,
    ) Allocator.Error!platform.Res([]const u8) {
        const s: *Store = @ptrCast(@alignCast(ctx));
        try s.said.print(s.a, "{s} {s} {s} {s};", .{ @tagName(verb), kind, name, arg });
        const no = "no plugin `nope` in the store (store.list)";
        if (std.mem.eql(u8, name, "nope")) return .{ .err = no };
        return .{ .ok = try std.fmt.allocPrint(a, "the store shows {s}'s permissions: " ++
            "it installs " ++
            "once the person allows them there", .{name}) };
    }
};

const Fx = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    cfg: config.Config,
    store: Store,
    h: call.Harness,

    fn init(fx: *Fx) !void {
        fx.arena = .init(t.allocator);
        const a = fx.arena.allocator();
        fx.tmp = t.tmpDir(.{});
        try fx.tmp.dir.createDirPath(t.io, "user");
        try fx.tmp.dir.createDirPath(t.io, "proj");
        const lua = "schemify.opt.grid = 5\n";
        try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "proj/init.lua", .data = lua });
        const root = try fx.tmp.dir.realPathFileAlloc(t.io, ".", a);
        fx.env = try t.environ.createMap(a);
        fx.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &fx.env };
        var reqs: std.ArrayList(config.Request) = .empty;
        fx.cfg = try config.Config.load(t.allocator, .clean, &.{}, .{}, a, &reqs);
        fx.store = .{ .a = a };
        fx.h = call.Harness.init(t.allocator, .{
            .root = try std.fs.path.join(a, &.{ root, "proj" }),
            .ctx = &fx.ctx,
            .config = &fx.cfg,
            .config_dirs = .{
                try std.fs.path.join(a, &.{ root, "user" }),
                try std.fs.path.join(a, &.{ root, "proj" }),
            },
            .store = fx.store.port(),
        }, .{});
    }

    fn deinit(fx: *Fx) void {
        fx.h.deinit();
        fx.cfg.deinit();
        fx.tmp.cleanup();
        fx.arena.deinit();
    }

    fn go(fx: *Fx, tool: []const u8, args: []const u8) !call.Reply {
        return fx.h.call(fx.arena.allocator(), tool, args);
    }

    fn answer(fx: *Fx, r: call.Reply, yes: bool) !call.Reply {
        return fx.h.answer(fx.arena.allocator(), r.ask.id, yes);
    }

    fn read(fx: *Fx, rel: []const u8) ![]const u8 {
        const a = fx.arena.allocator();
        return fx.tmp.dir.readFileAlloc(t.io, rel, a, .limited(1 << 20)) catch "";
    }
};

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "settings.set asks every time, shows old and new, and writes the scope's file on yes" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const args = "{\"key\":\"snap\",\"value\":\"5\",\"scope\":\"project\"}";
    const q = try fx.go("settings.set", args);
    try t.expect(has(q.ask.why, "set snap in your project settings: (unset) → 5?"));
    try t.expect(has((try fx.answer(q, false)).err, "denied by you"));
    try t.expectEqualStrings("", try fx.read("proj/lua/settings.lua"));
    const done = (try fx.answer(try fx.go("settings.set", args), true)).done;
    try t.expectEqualStrings("{\"key\":\"snap\",\"scope\":\"project\",\"value\":\"5\"}", done);
    try t.expect(has(try fx.read("proj/lua/settings.lua"), "schemify.opt.snap = 5\n"));
    // Asked again: a yes once is never a rule.
    const reset = "{\"key\":\"snap\",\"value\":null,\"scope\":\"project\"}";
    const again = try fx.go("settings.set", reset);
    try t.expect(has(again.ask.why, "5 → (reset)"));
    // An unattended run with no script answers no.
    fx.h.ports.unattended = .no;
    try t.expect(has((try fx.go("settings.set", args)).err, "denied by you"));
}

test "a user_only option is denied before any ask" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const gw = "{\"key\":\"store_index\",\"value\":\"\\\"https://x\\\"\",\"scope\":\"user\"}";
    const r = try fx.go("settings.set", gw);
    try t.expect(has(r.err, "denied: store_index is the person's own option"));
    try t.expectEqual(@as(usize, 0), fx.h.waiting());
}

test "config.stage asks with the diff and its program lines; yes writes init.lua" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const args = "{\"scope\":\"project\",\"text\":\"schemify.opt.grid = 10\\n" ++
        "schemify.sim(\\\"xyce\\\", " ++
        "{ path = \\\"/opt/xyce\\\" })\\n\",\"label\":\"finer grid\"}";
    const q = try fx.go("config.stage", args);
    try t.expect(has(q.ask.why, "change your project init file (finer grid)?"));
    try t.expect(has(q.ask.why, "\n- schemify.opt.grid = 5"));
    try t.expect(has(q.ask.why, "\n+ schemify.opt.grid = 10"));
    try t.expect(has(q.ask.why, "It names programs or grants:\n  schemify.sim(\"xyce\""));
    _ = try fx.answer(q, false);
    try t.expectEqualStrings("schemify.opt.grid = 5\n", try fx.read("proj/init.lua"));
    const yes = (try fx.answer(try fx.go("config.stage", args), true)).done;
    try t.expect(has(yes, "\"written\":true"));
    try t.expect(has(try fx.read("proj/init.lua"), "grid = 10"));
    try t.expectEqual(@as(u32, 1), fx.h.config_writes);
    // Reading the project's file is a read; the user's asks.
    try t.expect(has((try fx.go("config.read", "{\"scope\":\"project\"}")).done, "grid = 10"));
    try t.expect(has((try fx.go("config.read", "{\"scope\":\"user\"}")).ask.why, "user init.lua"));
}

test "store.install asks, then the app's store asks for the grants" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const gmid = "{\"kind\":\"plugin\",\"name\":\"gmid\",\"version\":null}";
    const q = try fx.go("store.install", gmid);
    try t.expect(has(q.ask.why, "store.install `gmid`? The store then asks for its permissions"));
    _ = try fx.answer(q, false);
    try t.expectEqualStrings("", fx.store.said.items);
    const r = (try fx.answer(try fx.go("store.install", "{\"kind\":\"plugin\",\"name\":\"gmid\"," ++
        "\"version\":null}"), true)).done;
    try t.expect(has(r, "installs once the person allows them there"));
    try t.expectEqualStrings("install plugin gmid ;", fx.store.said.items);
    const nope = "{\"name\":\"nope\",\"on\":\"no\"}";
    const e = try fx.answer(try fx.go("packages.enable", nope), true);
    try t.expect(has(e.err, "packages.enable: no plugin `nope`"));
    fx.h.ports.store = null;
    const theme = "{\"kind\":\"theme\",\"name\":\"x\"}";
    const off = try fx.answer(try fx.go("store.remove", theme), true);
    try t.expect(has(off.err, "the store is not reachable"));
}

/// An app store that answers over frames: `start` takes the request, `poll` has the answer
/// on its second ask.
const Long = struct {
    a: Allocator,
    polls: u32 = 0,
    warm: bool = false,

    fn port(s: *Long) ports.Store {
        return .{
            .ctx = s,
            .run = run,
            .start = start,
            .poll = poll,
            .loaded = loaded,
            .list = list,
        };
    }

    fn run(
        _: *anyopaque,
        _: Allocator,
        _: ports.Store.Verb,
        _: []const u8,
        _: []const u8,
        _: []const u8,
    ) Allocator.Error!platform.Res([]const u8) {
        return .{ .err = "unused" };
    }

    fn start(
        _: *anyopaque,
        _: Allocator,
        _: ports.Store.Verb,
        _: []const u8,
        name: []const u8,
        _: []const u8,
    ) Allocator.Error!platform.Res(u32) {
        if (std.mem.eql(u8, name, "nope")) return .{ .err = "no plugin `nope` in the store" };
        return .{ .ok = 7 };
    }

    fn poll(ctx: *anyopaque, _: Allocator, ticket: u32) Allocator.Error!?platform.Res([]const u8) {
        const s: *Long = @ptrCast(@alignCast(ctx));
        t.expectEqual(@as(u32, 7), ticket) catch unreachable;
        s.polls += 1;
        if (s.polls < 2) return null;
        return .{ .ok = "{\"name\":\"gmid\",\"status\":\"Installed gmid 1.0.0\"}" };
    }

    fn loaded(ctx: *anyopaque) bool {
        const s: *Long = @ptrCast(@alignCast(ctx));
        return s.warm;
    }

    fn list(_: *anyopaque, _: Allocator) Allocator.Error!platform.Res([]const u8) {
        return .{ .ok = "{\"rows\":[]}" };
    }
};

test "a store request with a start door answers as a task, a cold list waits for the index" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var long: Long = .{ .a = fx.arena.allocator() };
    fx.h.ports.store = long.port();
    const gmid = "{\"kind\":\"plugin\",\"name\":\"gmid\"}";
    const q = try fx.go("store.install", gmid);
    try t.expect(has(q.ask.why, "store.install `gmid`?"));
    try t.expectEqual(@as(u32, 0), long.polls); // nothing started before the person's yes
    const r = try fx.answer(q, true);
    try t.expectEqualStrings("{\"task\":\"t1\",\"state\":\"running\"}", r.done);
    try fx.h.tick(); // its first poll: not yet
    try t.expect(has((try fx.go("task.status", "{\"task\":\"t1\"}")).done, "\"running\""));
    try fx.h.tick();
    const done = (try fx.go("task.status", "{\"task\":\"t1\"}")).done;
    try t.expect(has(done, "\"state\":\"done\""));
    try t.expect(has(done, "Installed gmid 1.0.0"));
    // A refusal at start is the call's error, and no task is left behind.
    const nope = "{\"kind\":\"plugin\",\"name\":\"nope\"}";
    const refused = try fx.answer(try fx.go("store.install", nope), true);
    try t.expect(has(refused.err, "no plugin `nope`"));
    // Cold, `store.list` is a task; warm, it answers at once.
    long.polls = 0;
    try t.expect(has((try fx.go("store.list", "{}")).done, "\"task\":\"t2\""));
    long.warm = true;
    try t.expectEqualStrings("{\"rows\":[]}", (try fx.go("store.list", "{}")).done);
}

/// The plugin host, recorded: answers `tool_result ok` with the arguments it got.
const Host = struct {
    fn call(
        _: *anyopaque,
        a: Allocator,
        package: u32,
        id: u32,
        name: []const u8,
        args: []const u8,
    ) Allocator.Error!platform.Res([]const u8) {
        const f = "{{\"package\":{d},\"id\":{d},\"name\":\"{s}\",\"args\":{s}}}";
        return .{ .ok = try std.fmt.allocPrint(a, f, .{ package, id, name, args }) };
    }
};

test "a package tool runs in its plugin through the host's door; above read it asks first" {
    const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
    const src = "schemify 1 tools\ntool pkg.count\n  effect read\n  runs plugin\n" ++
        "  field path str required \"A file.\"\n  doc\n    | Count.\n  example\n" ++
        "    | {\"path\":\"a\"}\ntool pkg.write\n  effect writes\n  runs plugin\n  doc\n" ++
        "    | Write.\n  example\n    | {}\n";
    var d: toolcenter.Dynamic = .empty;
    defer d.deinit(t.allocator);
    _ = (try d.add(t.allocator, 7, src, .read)).ok;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host: u8 = 0;
    const door: ports.Plugin = .{ .ctx = &host, .call = Host.call };
    var h = call.Harness.init(t.allocator, .{ .root = "/p", .dyn = &d, .plugin = door }, .{});
    defer h.deinit();
    const r = (try h.call(a, "pkg.count", "{\"path\":\"a.sp\"}")).done;
    const want = "{\"package\":7,\"id\":1,\"name\":\"pkg.count\",\"args\":{\"path\":\"a.sp\"}}";
    try t.expectEqualStrings(want, r);
    try t.expect((try h.call(a, "pkg.write", "{}")) == .ask);
    h.ports.plugin = null;
    try t.expect(has((try h.call(a, "pkg.count", "{\"path\":\"a\"}")).err, "not available"));
}

/// A door whose long tool answers on the third poll (the first once stopped), and records what it
/// was started with.
const Slow = struct {
    polls: u32 = 0,
    started: []const u8 = "",

    const Res = Allocator.Error!platform.Res([]const u8);

    fn call(_: *anyopaque, _: Allocator, _: u32, _: u32, _: []const u8, _: []const u8) Res {
        return .{ .err = "a long tool is not called" };
    }

    fn start(
        ctx: *anyopaque,
        _: Allocator,
        package: u32,
        name: []const u8,
        args: []const u8,
    ) Allocator.Error!platform.Res(u32) {
        const s: *Slow = @ptrCast(@alignCast(ctx));
        s.started = args;
        if (package == 7 and std.mem.eql(u8, name, "pkg.long")) return .{ .ok = 41 };
        return .{ .err = "no such tool" };
    }

    fn stop(ctx: *anyopaque, package: u32, ticket: u32) void {
        const s: *Slow = @ptrCast(@alignCast(ctx));
        if (package == 7 and ticket == 41) s.polls = 2;
    }

    fn poll(
        ctx: *anyopaque,
        a: Allocator,
        _: u32,
        ticket: u32,
    ) Allocator.Error!?platform.Res([]const u8) {
        const s: *Slow = @ptrCast(@alignCast(ctx));
        s.polls += 1;
        if (s.polls < 3) return null;
        return .{ .ok = try std.fmt.allocPrint(a, "{{\"ticket\":{d}}}", .{ticket}) };
    }
};

test "a long package tool is a task: started at the door, polled, settled with its answer" {
    const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
    const src = "schemify 1 tools\ntool pkg.long\n  effect read\n  runs plugin\n  long\n" ++
        "  doc\n    | Long.\n  example\n    | {}\n";
    var d: toolcenter.Dynamic = .empty;
    defer d.deinit(t.allocator);
    _ = (try d.add(t.allocator, 7, src, .read)).ok;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var slow: Slow = .{};
    const door: ports.Plugin = .{
        .ctx = &slow,
        .call = Slow.call,
        .start = Slow.start,
        .poll = Slow.poll,
    };
    var h = call.Harness.init(t.allocator, .{ .root = "/p", .dyn = &d, .plugin = door }, .{});
    defer h.deinit();
    const r = (try h.call(a, "pkg.long", "{}")).done;
    try t.expect(has(r, "\"state\":\"running\""));
    try t.expectEqualStrings("{}", slow.started);
    for (0..3) |_| try h.tick();
    const s = (try h.call(a, "task.status", "{\"task\":\"t1\"}")).done;
    try t.expect(has(s, "\"state\":\"done\""));
    try t.expect(has(s, "ticket"));
}

test "a cancelled package task settles at once; its job stays until the plugin answers" {
    const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
    const src = "schemify 1 tools\ntool pkg.long\n  effect read\n  runs plugin\n  long\n" ++
        "  doc\n    | Long.\n  example\n    | {}\n";
    var d: toolcenter.Dynamic = .empty;
    defer d.deinit(t.allocator);
    _ = (try d.add(t.allocator, 7, src, .read)).ok;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var slow: Slow = .{};
    const door: ports.Plugin = .{
        .ctx = &slow,
        .call = Slow.call,
        .start = Slow.start,
        .poll = Slow.poll,
    };
    var h = call.Harness.init(t.allocator, .{ .root = "/p", .dyn = &d, .plugin = door }, .{});
    defer h.deinit();
    _ = (try h.call(a, "pkg.long", "{}")).done;
    _ = try h.call(a, "task.cancel", "{\"task\":\"t1\"}");
    for ([_]usize{ 1, 1, 0 }) |jobs_left| { // the door answers on the third poll
        try h.tick();
        try t.expectEqual(.cancelled, h.tasks.named("t1").?.state);
        try t.expectEqual(jobs_left, h.jobs.items.len);
    }
    // A door that can stop it is told, and the job ends with that.
    slow.polls = 0;
    h.ports.plugin.?.stop = Slow.stop;
    _ = (try h.call(a, "pkg.long", "{}")).done;
    _ = try h.call(a, "task.cancel", "{\"task\":\"t2\"}");
    try h.tick();
    try t.expectEqual(.cancelled, h.tasks.named("t2").?.state);
    try t.expectEqual(@as(usize, 0), h.jobs.items.len);
}
