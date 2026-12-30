//! A real process plugin (tests/fixtures/plugins/py-example, `python3 plugin.py`): the
//! handshake, functions with their cache and errors, a short and a long tool, a restart after
//! the child died, the sandbox, and the refusals (no consent, a prefix taken). Skips without
//! `python3`.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const expr = @import("../../../entity/expr/expr.zig");
const elab = @import("../../../entity/elab/elab.zig");
const host_mod = @import("host.zig");

const t = std.testing;
const gpa = t.allocator;
const Host = host_mod.Host;

const EXAMPLE = "tests/fixtures/plugins/py-example";

const World = struct {
    tmp: t.TmpDir,
    env: std.process.Environ.Map,
    root: [:0]const u8,
    host: *Host,

    fn init(w: *World) !void {
        w.tmp = t.tmpDir(.{});
        w.env = try t.environ.createMap(gpa);
        w.root = try w.tmp.dir.realPathFileAlloc(t.io, ".", gpa);
        w.host = try Host.create(gpa, t.io, w.root, &w.env);
    }

    fn deinit(w: *World) void {
        w.host.destroy();
        gpa.free(w.root);
        w.env.deinit();
        w.tmp.cleanup();
    }

    /// The example plugin added with `consented`; the refusal, or null.
    fn example(w: *World, consented: bool) !?[]const u8 {
        const file = EXAMPLE ++ "/tools.records";
        const tools = try std.Io.Dir.cwd().readFileAlloc(t.io, file, gpa, .limited(1 << 16));
        defer gpa.free(tools);
        return w.host.add(.{
            .name = "mysize",
            .prefix = "mysize",
            .argv = &.{ "python3", "plugin.py" },
            .dir = EXAMPLE,
            .tools = tools,
            .consented = consented,
        });
    }

    /// Skips the test when `python3` cannot start.
    fn start(w: *World) !void {
        if (try w.example(true)) |why| {
            if (std.mem.indexOf(u8, why, "cannot start") != null) return error.SkipZigTest;
            std.debug.print("{s}\n", .{why});
            return error.Refused;
        }
    }

    /// The start of the child's hello line, as the keep-alive `spawn` hands it to the module.
    fn helloHead(w: *World) ![]const u8 {
        const line = (try w.host.helloOf(t.allocator, 0)).?.ok;
        defer t.allocator.free(line);
        const head = "{\"abi\": 1, \"prefix\": \"mysize\"";
        try t.expect(std.mem.startsWith(u8, line, head));
        return head;
    }

    /// The answer of function `name`, asked again once its child is up, as the frames do.
    fn call(w: *World, name: []const u8, args: []const expr.Value) ?elab.values.FuncResult {
        if (w.host.funcs().call(name, args)) |got| return got;
        w.host.want(name);
        w.settle();
        return w.host.funcs().call(name, args);
    }

    /// Frames until no child is starting any more.
    fn settle(w: *World) void {
        while (w.host.starting()) {
            w.host.tick();
            t.io.sleep(.fromMilliseconds(2), .awake) catch {};
        }
    }
};

fn num(x: f64) expr.Value {
    return .{ .num = x };
}

test "functions: answers, the cache, errors" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.start();
    try t.expectEqual(@as(f64, 6), w.call("mysize.scale", &.{ num(2), num(3) }).?.value.num);
    const three = w.call("mysize.scale", &.{ num(2), num(3), .{ .int = 2 } });
    try t.expectEqual(@as(f64, 12), three.?.value.num);
    // The second call of the same arguments is the cache's: the plugin's counter did not move.
    try t.expectEqual(@as(f64, 1), w.call("mysize.tick", &.{num(0)}).?.value.num);
    try t.expectEqual(@as(f64, 1), w.call("mysize.tick", &.{num(0)}).?.value.num);
    try t.expectEqual(@as(f64, 2), w.call("mysize.tick", &.{num(1)}).?.value.num);
    const neg = w.call("mysize.scale", &.{ num(-1), num(3) }).?;
    try t.expectEqual(expr.Code.X010, neg.err.code);
    try t.expectEqualStrings("mysize.scale: a must not be negative", neg.err.msg);
    const few = w.call("mysize.scale", &.{num(1)}).?;
    try t.expectEqual(expr.Code.X008, few.err.code);
    const typed = w.call("mysize.scale", &.{ .{ .str = "x" }, num(1) });
    try t.expectEqual(expr.Code.X003, typed.?.err.code);
    try t.expect(w.call("mysize.nope", &.{num(1)}) == null);
    try t.expect(w.call("other.scale", &.{ num(1), num(1) }) == null);
}

test "tools: a short one answers, a long one reports and drops the cache" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.start();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const echo = (try w.host.callTool(a, 0, "mysize.echo", "{\"text\":\"hi\"}")).ok;
    try t.expectEqualStrings("hi", std.mem.sliceTo(echo[std.mem.indexOf(u8, echo, "hi").?..], '"'));
    const file = try std.fs.path.join(a, &.{ w.root, ".schemify/plugins/mysize/echo.txt" });
    const written = try std.Io.Dir.cwd().readFileAlloc(t.io, file, a, .limited(64));
    try t.expectEqualStrings("hi", written);
    // A long job: a ticket now, the result over later polls.
    try t.expectEqual(@as(f64, 1), w.call("mysize.tick", &.{num(0)}).?.value.num);
    const e0 = w.host.epoch;
    const ticket = (try w.host.startTool(0, "mysize.count", "{\"n\":3}")).ok;
    var done: ?[]const u8 = null;
    for (0..2000) |_| {
        if (try w.host.pollTool(a, 0, ticket)) |r| {
            done = r.ok;
            break;
        }
        t.io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
    try t.expectEqualStrings("{\"counted\":3}", done.?);
    try t.expect(w.host.epoch != e0);
    try t.expectEqual(@as(f64, 2), w.call("mysize.tick", &.{num(0)}).?.value.num); // asked again
}

test "tools: progress lines are kept for the poller, and the host answers from two threads" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.start();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ticket = (try w.host.startTool(0, "mysize.count", "{\"n\":3}")).ok;
    var buf: [64]u8 = undefined;
    var line: []const u8 = "";
    for (0..2000) |_| {
        line = w.host.progressOf(0, ticket, &buf);
        if (line.len > 0) break;
        t.io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
    try t.expect(std.mem.startsWith(u8, line, "step "));
    // The store's worker polls while the frame calls functions: both go through the host's lock.
    const Poller = struct {
        fn run(h: *Host, al: std.mem.Allocator, tk: u32, out: *?[]const u8) void {
            for (0..2000) |_| {
                const r = h.pollTool(al, 0, tk) catch return;
                if (r) |done| {
                    out.* = done.ok;
                    return;
                }
                t.io.sleep(.fromMilliseconds(2), .awake) catch {};
            }
        }
    };
    var done: ?[]const u8 = null;
    var th = try std.Thread.spawn(.{}, Poller.run, .{ w.host, a, ticket, &done });
    for (0..50) |i| _ = w.call("mysize.scale", &.{ num(@floatFromInt(i)), num(2) });
    th.join();
    try t.expectEqualStrings("{\"counted\":3}", done.?);
}

test "a child that died is started again" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.start();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqual(@as(f64, 1), w.call("mysize.tick", &.{num(0)}).?.value.num);
    const gone = try w.host.callTool(a, 0, "mysize.die", "{}");
    try t.expect(gone == .err);
    // The next call finds no child, starts one (its counter begins again) and is answered.
    try t.expectEqual(@as(f64, 1), w.call("mysize.tick", &.{num(5)}).?.value.num);
}

test "a tool past its deadline is killed; the next call starts the child again" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.start();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    w.host.tool_ms = 300;
    const late = try w.host.callTool(a, 0, "mysize.hang", "{}");
    try t.expect(late == .err);
    try t.expect(std.mem.indexOf(u8, late.err, "was stopped") != null);
    try t.expect(!w.host.plugins.items[0].worker.alive());
    // The job is gone, the child starts again (its counter begins at 1), and the restart budget
    // is whole.
    try t.expectEqual(@as(usize, 0), w.host.plugins.items[0].jobs.items.len);
    try t.expectEqual(@as(f64, 1), w.call("mysize.tick", &.{num(7)}).?.value.num);
    try t.expectEqual(@as(u8, 1), w.host.plugins.items[0].restarts);
}

test "a call while the child works on a job is refused at once and the job lives" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.start();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ticket = (try w.host.startTool(0, "mysize.hang", "{}")).ok;
    const t0 = std.Io.Timestamp.now(t.io, .awake);
    const busy = try w.host.callTool(a, 0, "mysize.echo", "{\"text\":\"x\"}");
    try t.expectEqualStrings("busy: wait for the running task (task.list)", busy.err);
    try t.expect(msSince(t0) < 1_000);
    try t.expectEqual(null, try w.host.pollTool(a, 0, ticket));
}

test "a job past its limit stops its child; timeout_s raises the limit" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.start();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    w.host.job_ms = 0;
    const ticket = (try w.host.startTool(0, "mysize.hang", "{}")).ok;
    const done = for (0..500) |_| {
        if (try w.host.pollTool(a, 0, ticket)) |r| break r;
        t.io.sleep(.fromMilliseconds(5), .awake) catch {};
    } else return error.NeverEnded;
    try t.expect(std.mem.indexOf(u8, done.err, "was stopped") != null);
    try t.expect(!w.host.plugins.items[0].worker.alive());
    const proto = @import("protocol.zig");
    try t.expectEqual(@as(u32, 3_660_000), try proto.timeoutMs(a, "{\"timeout_s\":3600}"));
    try t.expectEqual(@as(u32, 0), try proto.timeoutMs(a, "{\"timeout_s\":null}"));
}

test "a cancelled job stops its child; one still queued waits for its turn" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.start();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const first = (try w.host.startTool(0, "mysize.hang", "{}")).ok;
    const queued = (try w.host.startTool(0, "mysize.hang", "{}")).ok;
    w.host.stopTool(0, queued);
    try t.expectEqual(null, try w.host.pollTool(a, 0, first));
    w.host.stopTool(0, first);
    try t.expect((try w.host.pollTool(a, 0, first)).? == .err);
    try t.expect((try w.host.pollTool(a, 0, queued)).? == .err);
    // The child starts again for the next call.
    try t.expect((try w.host.callTool(a, 0, "mysize.echo", "{\"text\":\"x\"}")) == .ok);
}

test "stopping a child kills what it started" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try shell(&w, "sleep 30 &\necho $! > pid\ncat > /dev/null\n");
    const file = try std.fs.path.join(gpa, &.{ w.root, ".schemify/plugins/s/pid" });
    defer gpa.free(file);
    var buf: [32]u8 = undefined;
    const pid = for (0..1000) |_| {
        const text = std.Io.Dir.cwd().readFile(t.io, file, &buf) catch "";
        if (std.mem.endsWith(u8, text, "\n")) {
            break try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, "\n"), 10);
        }
        t.io.sleep(.fromMilliseconds(5), .awake) catch {};
    } else return error.NeverStarted;
    try t.expect(w.host.stop("s"));
    for (0..1000) |_| { // gone once its new parent has reaped it
        std.posix.kill(pid, @fromBackingInt(0)) catch return;
        t.io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    return error.StillRuns;
}

test "reads: the paths an answer reports are kept, checked, deduplicated, and taken once" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.start();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqual(@as(usize, 0), (try w.host.takeReads(a, 0)).len);
    _ = (try w.host.callTool(a, 0, "mysize.peek", "{}")).ok;
    const got = try w.host.takeReads(a, 0);
    try t.expectEqual(@as(usize, 1), got.len); // relative and traversing paths never arrive
    try t.expectEqualStrings("/etc/hostname", got[0]);
    try t.expectEqual(@as(usize, 0), (try w.host.takeReads(a, 0)).len); // cleared
}

test "stop: the slot stays, the plugin answers nothing, add takes the slot again" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.start();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqual(@as(f64, 1), w.call("mysize.tick", &.{num(0)}).?.value.num);
    try t.expect(w.host.isLive(0));
    try t.expect(w.host.stop("mysize"));
    try t.expect(!w.host.stop("mysize")); // already stopped
    try t.expect(!w.host.stop("other"));
    try t.expect(!w.host.isLive(0));
    try t.expectEqualStrings("mysize", w.host.nameOf(0));
    try t.expect(w.call("mysize.tick", &.{num(0)}) == null); // not loaded, no restart
    try t.expect((try w.host.callTool(a, 0, "mysize.echo", "{\"text\":\"x\"}")) == .err);
    try t.expect(!w.host.plugins.items[0].worker.alive());
    // The prefix is free: the same package starts again in slot 0 with a fresh child.
    try t.expectEqual(@as(?[]const u8, null), try w.example(true));
    try t.expectEqual(@as(usize, 1), w.host.count());
    try t.expect(w.host.isLive(0));
    try t.expectEqual(@as(f64, 1), w.call("mysize.tick", &.{num(0)}).?.value.num);
}

test "refusals: no consent, a prefix taken, a program that does not start" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const off = (try w.example(false)).?;
    try t.expect(std.mem.indexOf(u8, off, "grant spawn:python3") != null);
    try t.expectEqual(@as(usize, 0), w.host.count());
    const bad = (try w.host.add(.{
        .name = "x",
        .prefix = "x",
        .argv = &.{"/nonexistent/program"},
        .dir = EXAMPLE,
        .consented = true,
    })).?;
    try t.expect(std.mem.indexOf(u8, bad, "x: cannot start") != null);
    try w.start();
    const dup = (try w.example(true)).?;
    try t.expect(std.mem.indexOf(u8, dup, "prefix `mysize` is already served by `mysize`") != null);
    try t.expectEqual(@as(usize, 1), w.host.count());
}

test "consent is a spawn grant naming the child's program" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const file = EXAMPLE ++ "/tools.records";
    const tools = try std.Io.Dir.cwd().readFileAlloc(t.io, file, gpa, .limited(1 << 16));
    defer gpa.free(tools);
    const got = try w.host.addSlot(.{
        .name = "mysize",
        .prefix = "mysize",
        .argv = &.{ "python3", "plugin.py" },
        .dir = EXAMPLE,
        .tools = tools,
        .grants = &.{"spawn:python3"},
    });
    if (got == .err and std.mem.indexOf(u8, got.err, "cannot start") != null) {
        return error.SkipZigTest;
    }
    try t.expectEqual(@as(u32, 0), got.ok);
    try t.expectEqualStrings("{\"abi\": 1, \"prefix\": \"mysize\"", (try w.helloHead()));
}

test "the sandbox: the child writes its own directory, and reads nothing outside its grants" {
    if (!@import("../../platform/platform.zig").sandbox.available()) return error.SkipZigTest;
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.start();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var away = t.tmpDir(.{});
    defer away.cleanup();
    try away.dir.writeFile(t.io, .{ .sub_path = "secret.txt", .data = "x" });
    const secret = try away.dir.realPathFileAlloc(t.io, "secret.txt", a);
    const args = try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"}}", .{secret});
    const denied = (try w.host.callTool(a, 0, "mysize.open", args)).ok;
    try t.expectEqualStrings("{\"opened\":false}", denied);
    // Its operation directory is its own (the echo tool wrote there), and the project is not
    // readable without `read_project`.
    _ = (try w.host.callTool(a, 0, "mysize.echo", "{\"text\":\"hi\"}")).ok;
    const own = try std.fs.path.join(a, &.{ w.root, ".schemify/plugins/mysize/echo.txt" });
    const mine = try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"}}", .{own});
    const opened = (try w.host.callTool(a, 0, "mysize.open", mine)).ok;
    try t.expectEqualStrings("{\"opened\":true}", opened);
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "a.txt", .data = "x" });
    const proj = try std.fs.path.join(a, &.{ w.root, "a.txt" });
    const p_args = try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"}}", .{proj});
    const closed = (try w.host.callTool(a, 0, "mysize.open", p_args)).ok;
    try t.expectEqualStrings("{\"opened\":false}", closed);
}

test "busy: a child takes 16 jobs at once, the 17th is refused" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.start();
    for (0..16) |_| _ = (try w.host.startTool(0, "mysize.hang", "{}")).ok;
    const busy = try w.host.startTool(0, "mysize.hang", "{}");
    try t.expectEqualStrings("too many jobs of this plugin", busy.err);
}

test "a built-in's child reads /proc (pmap) and writes nothing there" {
    if (!@import("../../platform/platform.zig").sandbox.available()) return error.SkipZigTest;
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const script =
        \\read hello
        \\if pmap $$ >/dev/null 2>&1; then p=1; else p=0; fi
        \\if echo x 2>/dev/null > /proc/self/comm; then wr=1; else wr=0; fi
        \\echo "{\"abi\":1,\"prefix\":\"pm\",\"functions\":[],\"tools\":[\"pm.p$p\",\"pm.w$wr\"]}"
        \\cat > /dev/null
        \\
    ;
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "pm.sh", .data = script });
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const pmap = @import("../../platform/platform.zig").process.onPath(t.io, &buf, "pmap", w.env.get("PATH"));
    if (std.mem.indexOfScalar(u8, pmap, '/') == null) return error.SkipZigTest;
    const refused = try w.host.add(.{
        .name = "pm",
        .prefix = "pm",
        .argv = &.{ "/bin/sh", "pm.sh" },
        .dir = w.root,
        .consented = true,
    });
    try t.expectEqual(@as(?[]const u8, null), refused);
    const hello = (try w.host.helloOf(gpa, 0)).?.ok;
    defer gpa.free(hello);
    try t.expect(std.mem.indexOf(u8, hello, "pm.p1") != null); // pmap read /proc
    try t.expect(std.mem.indexOf(u8, hello, "pm.w0") != null); // /proc stays read-only
}

/// A shell child that says hello, then runs `body`.
fn shell(w: *World, body: []const u8) !void {
    return shellAs(w, "", body, false);
}

/// `shell` that runs `before` ahead of its hello.
fn shellAs(w: *World, before: []const u8, body: []const u8, lazy: bool) !void {
    const hello = "echo '{\"abi\":1,\"prefix\":\"s\",\"functions\":[{\"name\":\"f\"," ++
        "\"arity\":[0,1]}],\"tools\":[\"s.t\"]}'\n";
    const text = try std.mem.concat(gpa, u8, &.{ "read h\n", before, hello, body });
    defer gpa.free(text);
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "p.sh", .data = text });
    try t.expectEqual(null, try w.host.add(.{
        .name = "s",
        .prefix = "s",
        .argv = &.{ "/bin/sh", "p.sh" },
        .dir = w.root,
        .consented = true,
        .lazy = lazy,
    }));
}

fn msSince(t0: std.Io.Timestamp) i64 {
    return t0.durationTo(std.Io.Timestamp.now(t.io, .awake)).toMilliseconds();
}

test "a hostile child: id 0, chatter that would renew a deadline, input it never reads" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    { // a line with id 0 is dropped
        var w: World = undefined;
        try w.init();
        defer w.deinit();
        try shell(&w, "read r\necho '{\"id\":0,\"progress\":\"x\"}'\ncat >/dev/null\n");
        w.host.tool_ms = 300;
        try t.expect((try w.host.callTool(a, 0, "s.t", "{}")) == .err);
    }
    { // another job's progress does not keep this call waiting
        var w: World = undefined;
        try w.init();
        defer w.deinit();
        try shell(&w, "read r\nwhile :; do sleep 0.1; echo '{\"id\":999,\"progress\":\"x\"}'; done\n");
        w.host.tool_ms = 500;
        const t0 = std.Io.Timestamp.now(t.io, .awake);
        try t.expect((try w.host.callTool(a, 0, "s.t", "{}")) == .err);
        try t.expect(msSince(t0) < 3_000);
    }
    { // a full pipe stops the child instead of holding the caller
        var w: World = undefined;
        try w.init();
        defer w.deinit();
        try shell(&w, "sleep 20\n");
        const big = try a.alloc(u8, 60 << 10);
        @memset(big, 'y');
        const args = try std.fmt.allocPrint(a, "{{\"x\":\"{s}\"}}", .{big});
        const t0 = std.Io.Timestamp.now(t.io, .awake);
        for (0..3) |_| _ = try w.host.startTool(0, "s.t", args);
        try t.expect(msSince(t0) < 10_000);
    }
}

test "a refusal too long to prefix with the package's name is still told" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var path: [215]u8 = @splat('x');
    path[0] = '/';
    const why = try w.host.add(.{
        .name = "a_name_of_forty_bytes_or_so_in_this_test",
        .prefix = "q",
        .argv = &.{&path},
        .dir = "/tmp",
        .consented = true,
    });
    try t.expect(why.?.len > 0);
}

test "a function that does not answer is asked once, then left alone until a reload" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try shell(&w, "cat >/dev/null\n");
    w.host.call_ms = 400;
    const t0 = std.Io.Timestamp.now(t.io, .awake);
    try t.expect(w.call("s.f", &.{num(1)}) == null);
    try t.expect(msSince(t0) >= 400);
    const t1 = std.Io.Timestamp.now(t.io, .awake);
    for (0..20) |i| try t.expect(w.call("s.f", &.{num(@floatFromInt(i))}) == null);
    try t.expect(msSince(t1) < 400);
    w.host.reload();
    const t2 = std.Io.Timestamp.now(t.io, .awake);
    try t.expect(w.call("s.f", &.{num(1)}) == null);
    try t.expect(msSince(t2) >= 400); // asked again
}

test "a stopped plugin gives its slot back when every slot is taken" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var names: [host_mod.PLUGINS_MAX + 1][4]u8 = undefined;
    for (&names, 0..) |*n, i| {
        _ = try std.fmt.bufPrint(n, "p{d:0>3}", .{i});
        var file: [8]u8 = undefined;
        const sub = try std.fmt.bufPrint(&file, "{s}.sh", .{n});
        var text: [128]u8 = undefined;
        const body = try std.fmt.bufPrint(&text, "read h\necho '{{\"abi\":1,\"prefix\":\"{s}\"," ++
            "\"functions\":[],\"tools\":[]}}'\ncat >/dev/null\n", .{n});
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = sub, .data = body });
        const why = try w.host.add(.{
            .name = n,
            .prefix = n,
            .argv = &.{ "/bin/sh", sub },
            .dir = w.root,
            .consented = true,
        });
        if (i < host_mod.PLUGINS_MAX) {
            try t.expectEqual(null, why);
        } else try t.expectEqualStrings("too many", why.?);
    }
    try t.expect(w.host.stop("p003"));
    try t.expectEqual(null, try w.host.add(.{
        .name = "p003",
        .prefix = "p003",
        .argv = &.{ "/bin/sh", "p003.sh" },
        .dir = w.root,
        .consented = true,
    }));
}

test "no python3 for the sandbox launcher: the refusal says so" {
    const platform = @import("../../platform/platform.zig");
    if (!platform.sandbox.available()) return error.SkipZigTest;
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.env.put("PATH", "/nonexistent");
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "p.sh", .data = "" });
    const why = try w.host.add(.{
        .name = "s",
        .prefix = "s",
        .argv = &.{ "/bin/sh", "p.sh" },
        .dir = w.root,
        .consented = true,
    });
    try t.expect(std.mem.indexOf(u8, why.?, "python3") != null);
}

test "the sandbox: a symlink where the plugin's directory belongs grants nothing" {
    const platform = @import("../../platform/platform.zig");
    if (!platform.sandbox.available()) return error.SkipZigTest;
    // Outside /tmp (which every child may write by name) and outside the project.
    const cwd = std.Io.Dir.cwd();
    const out = ".zig-cache/sandbox-link-target";
    try cwd.createDirPath(t.io, out);
    defer cwd.deleteTree(t.io, out) catch {};
    const real = try cwd.realPathFileAlloc(t.io, out, gpa);
    defer gpa.free(real);
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.tmp.dir.createDirPath(t.io, ".schemify/plugins");
    try w.tmp.dir.symLink(t.io, real, ".schemify/plugins/s", .{});
    const body = try std.fmt.allocPrint(gpa, "echo x > {s}/escaped\ncat >/dev/null\n", .{real});
    defer gpa.free(body);
    shell(&w, body) catch {}; // refused or started: either way nothing is written there
    t.io.sleep(.fromMilliseconds(300), .awake) catch {};
    const path = try std.fs.path.join(gpa, &.{ real, "escaped" });
    defer gpa.free(path);
    try t.expectError(error.FileNotFound, cwd.access(t.io, path, .{}));
}

test "a lazy child starts at its first call, whose caller does not wait for the hello" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const answers = "read r\necho '{\"id\":1,\"result\":{\"n\":1}}'\n" ++
        "read r\necho '{\"id\":2,\"ok\":7}'\ncat >/dev/null\n";
    try shellAs(&w, "sleep 1\n", answers, true);
    const p = w.host.plugins.items[0];
    try t.expect(!p.worker.alive() and !w.host.starting());
    try t.expectEqualStrings("", w.host.faultOf(0));
    const t0 = std.Io.Timestamp.now(t.io, .awake);
    const ticket = (try w.host.startTool(0, "s.t", "{}")).ok;
    try t.expectEqual(null, try w.host.pollTool(a, 0, ticket));
    try t.expectEqual(null, try w.host.helloOf(a, 0));
    try t.expect(msSince(t0) < 900); // the hello takes a second
    try t.expect(w.host.starting());
    // A function it is asked for meanwhile is not loaded, and the epoch says when it is.
    const e0 = w.host.epoch;
    try t.expect(w.host.funcs().call("s.f", &.{num(1)}) == null);
    w.host.want("s.f");
    try t.expectEqual(e0, w.host.epoch);
    w.settle();
    try t.expect(w.host.epoch != e0);
    const done = for (0..2000) |_| {
        if (try w.host.pollTool(a, 0, ticket)) |r| break r;
        t.io.sleep(.fromMilliseconds(2), .awake) catch {};
    } else return error.NoAnswer;
    try t.expectEqualStrings("{\"n\":1}", done.ok);
    try t.expectEqual(@as(f64, 7), w.host.funcs().call("s.f", &.{num(1)}).?.value.num);
    try t.expectEqual(@as(u8, 0), p.restarts); // a first start is no restart
}

test "a lazy child that cannot start says why to its caller, and leaves the others alone" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try shellAs(&w, "", "read r\necho '{\"id\":1,\"result\":{}}'\ncat >/dev/null\n", true);
    for ([_][2][]const u8{ .{ "gone", "/nonexistent/program" }, .{ "liar", "/bin/sh" } }) |x| {
        try t.expectEqual(null, try w.host.add(.{
            .name = x[0],
            .prefix = x[0],
            .argv = &.{ x[1], "p.sh" }, // the liar says it is `s`
            .dir = w.root,
            .consented = true,
            .lazy = true,
        }));
    }
    const missing = (try w.host.startTool(1, "gone.t", "{}")).err;
    try t.expect(std.mem.indexOf(u8, missing, "cannot start `/nonexistent/program`") != null);
    const ticket = (try w.host.startTool(2, "liar.t", "{}")).ok;
    w.settle();
    const lie = (try w.host.pollTool(a, 2, ticket)).?.err;
    try t.expect(std.mem.indexOf(u8, lie, "it declares prefix `s`") != null);
    try t.expectEqualStrings(lie, w.host.faultOf(2));
    try t.expectEqualStrings(lie, w.host.takeFault(2).?);
    try t.expectEqual(null, w.host.takeFault(2)); // said once
    try t.expect((try w.host.callTool(a, 0, "s.t", "{}")) == .ok);
    // A caller that came too early hears it once, with no second start; the next one tries again.
    try t.expectEqualStrings(lie, w.host.ready(2).err);
    try t.expectEqual(@as(u8, 0), w.host.plugins.items[2].restarts);
    try t.expectEqual(false, w.host.ready(2).ok);
    try t.expectEqual(@as(u8, 1), w.host.plugins.items[2].restarts);
    w.settle();
    try t.expectEqual(true, w.host.ready(0).ok);
    // Asked again it is tried again, a bounded number of times.
    for (0..5) |_| _ = try w.host.startTool(1, "gone.t", "{}");
    try t.expectEqual(@as(u8, 3), w.host.plugins.items[1].restarts);
}
