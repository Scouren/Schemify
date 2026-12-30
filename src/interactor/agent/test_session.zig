//! An agent at a window's tools over a real socket: the handshake with no frame, a call, an ask it
//! puts to its person, a wait on a job, a cancel, and a client that leaves.
// tidy: allow-file(allocation-in-loop, missing-reserve) tests: small inputs

const std = @import("std");
const t = std.testing;
const platform = @import("../platform/platform.zig");
const harness = @import("../harness/harness.zig");
const server = @import("server.zig");
const Session = @import("session.zig").Session;
const toolcenter = @import("../../entity/toolcenter/toolcenter.zig");
const away = harness.away;

const World = struct {
    arena: std.heap.ArenaAllocator,
    /// Short: a socket's path holds 108 bytes, and the test directories are deeper.
    dir: []const u8,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    h: harness.Harness,
    s: *Session,
    client: std.Io.net.Stream,
    buf: [64 << 10]u8 = undefined,
    r: std.Io.net.Stream.Reader = undefined,

    fn init(w: *World, rules: []const u8) !void {
        w.arena = .init(t.allocator);
        const a = w.arena.allocator();
        w.dir = try std.fmt.allocPrint(a, "/tmp/sfy-{x}", .{platform.env.seed(t.io)});
        try std.Io.Dir.cwd().createDirPath(t.io, w.dir);
        w.env = .init(a);
        try w.env.put("XDG_RUNTIME_DIR", w.dir);
        w.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &w.env };
        w.h = .init(t.allocator, .{ .root = w.dir, .ctx = &w.ctx }, .{ .user = rules });
        w.s = (try Session.create(&w.ctx, &w.h, w.dir, "1.2.3")).?;
        w.client = try w.connect();
        w.r = w.client.reader(t.io, &w.buf);
    }

    fn deinit(w: *World) void {
        w.client.close(t.io);
        w.s.destroy();
        w.h.deinit();
        std.Io.Dir.cwd().deleteTree(t.io, w.dir) catch {};
        w.arena.deinit();
    }

    fn connect(w: *World) !std.Io.net.Stream {
        const path = try server.socketPath(&w.ctx, w.arena.allocator(), w.dir);
        const at: std.Io.net.UnixAddress = try .init(path);
        return at.connect(t.io);
    }

    fn send(w: *World, text: []const u8) !void {
        var out = w.client.writer(t.io, &.{});
        try out.interface.writeAll(text);
        try out.interface.writeAll("\n");
    }

    /// Frames until the server sent a line: that line.
    fn line(w: *World) ![]const u8 {
        for (0..5000) |_| {
            try w.s.frame(&w.h);
            if (w.r.interface.bufferedLen() > 0 or try w.readable()) {
                return (try w.r.interface.takeDelimiter('\n')).?;
            }
            try t.io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.NoReply;
    }

    fn readable(w: *World) !bool {
        var fds = [_]std.posix.pollfd{.{
            .fd = w.client.socket.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        return try std.posix.poll(&fds, 0) > 0;
    }

    fn expect(w: *World, part: []const u8) !void {
        const got = try w.line();
        if (std.mem.indexOf(u8, got, part) != null) return;
        std.debug.print("got: {s}\n", .{got});
        return error.TestUnexpectedResult;
    }

    fn open(w: *World, comptime caps: []const u8) !void {
        try w.send("{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":" ++
            "{\"protocolVersion\":\"2025-06-18\",\"capabilities\":" ++ caps ++ "}}");
        // No frame: a window that sleeps still answers the handshake.
        const got = (try w.r.interface.takeDelimiter('\n')).?;
        try t.expect(std.mem.indexOf(u8, got, "\"version\":\"1.2.3\"") != null);
    }
};

test "a call is answered under its id, an unknown tool is refused" {
    var w: World = undefined;
    try w.init("");
    defer w.deinit();
    try w.open("{}");
    try w.send("{\"id\":\"a\",\"method\":\"tools/call\",\"params\":" ++
        "{\"name\":\"job\",\"arguments\":{\"what\":\"list\"}}}");
    try w.expect("\"id\":\"a\",\"result\":{\"content\":[{\"type\":\"text\"," ++
        "\"text\":\"{\\\"tasks\\\":[]}\"");
    try w.send("{\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"nope\"}}");
    try w.expect("\"id\":7,\"error\":{\"code\":-32602");
}

test "an ask goes to the person at the client; no way to ask them refuses the call" {
    var w: World = undefined;
    try w.init("ask task.list\n");
    defer w.deinit();
    const call = "{\"id\":1,\"method\":\"tools/call\",\"params\":" ++
        "{\"name\":\"job\",\"arguments\":{\"what\":\"list\"}}}";
    try w.open("{}");
    try w.send(call);
    try w.expect("\"isError\":true");
    try t.expectEqual(0, w.h.asks.items.len);
    try w.open("{\"elicitation\":{}}");
    for ([_][2][]const u8{
        .{ "true", "\"isError\":false" },
        .{ "false", "\"isError\":true" },
    }) |x| {
        try w.send(call);
        const ask = try w.arena.allocator().dupe(u8, try w.line());
        const at = std.mem.indexOf(u8, ask, "\"ask-").? + 1;
        const id = ask[at .. at + std.mem.indexOfScalar(u8, ask[at..], '"').?];
        try t.expect(std.mem.indexOf(u8, ask, "elicitation/create") != null);
        try w.send(try std.fmt.allocPrint(w.arena.allocator(), "{{\"id\":\"{s}\",\"result\":" ++
            "{{\"action\":\"accept\",\"content\":{{\"allow\":{s}}}}}}}", .{ id, x[0] }));
        try w.expect(x[1]);
    }
}

test "a wait on a running job is one answer; a cancel stops the job and gets none" {
    var w: World = undefined;
    try w.init("");
    defer w.deinit();
    try w.open("{}");
    const status = "{\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"job\"," ++
        "\"arguments\":{\"task\":\"t1\"}}}";
    const id = (try w.h.tasks.start(t.allocator, "sim.run")).?;
    try w.send(status);
    while (w.s.held.items.len == 0) try w.s.frame(&w.h);
    try t.expect(!try w.readable());
    try w.h.tasks.finish(t.allocator, id, .done, "{\"run\":\"r1\"}");
    try w.expect("\\\"state\\\":\\\"done\\\"");
    const two = (try w.h.tasks.start(t.allocator, "sim.run")).?;
    try w.send("{\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"job\"," ++
        "\"arguments\":{\"task\":\"t2\"}}}");
    while (w.s.held.items.len == 0) try w.s.frame(&w.h);
    try w.send("{\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":3}}");
    while (w.s.held.items.len > 0) try w.s.frame(&w.h);
    try t.expect(w.h.tasks.cancelRequested(two));
    try t.expect(!try w.readable());
}

test "a client that leaves takes its asks along, and a second window does not serve the project" {
    var w: World = undefined;
    try w.init("ask task.list\n");
    defer w.deinit();
    try t.expectEqual(null, try Session.create(&w.ctx, &w.h, w.dir, "1.2.3"));
    try w.open("{\"elicitation\":{}}");
    try w.send("{\"id\":1,\"method\":\"tools/call\",\"params\":" ++
        "{\"name\":\"job\",\"arguments\":{\"what\":\"list\"}}}");
    try w.expect("elicitation/create");
    try t.expectEqual(1, w.h.asks.items.len);
    try w.client.shutdown(t.io, .both);
    while (w.s.held.items.len > 0 or w.s.open) try w.s.frame(&w.h);
    try t.expectEqual(0, w.h.asks.items.len);
}

/// A plugin host whose package takes a while to start.
const Late = struct {
    up: bool = false,
    early: u32 = 0,
    calls: u32 = 0,

    fn call(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        _: u32,
        _: u32,
        _: []const u8,
        _: []const u8,
    ) std.mem.Allocator.Error!platform.Res([]const u8) {
        const l: *Late = @ptrCast(@alignCast(ctx));
        std.debug.assert(l.up); // the window would have waited for it
        l.calls += 1;
        return .{ .ok = "{\"n\":7}" };
    }

    fn ready(ctx: *anyopaque, _: u32) platform.Res(bool) {
        const l: *Late = @ptrCast(@alignCast(ctx));
        if (!l.up) l.early += 1;
        return .{ .ok = l.up };
    }

    fn asked(ctx: *anyopaque) harness.ports.Early {
        const l: *Late = @ptrCast(@alignCast(ctx));
        return .{ .calls = l.early, .starting = !l.up };
    }
};

test "a call whose plugin is starting is answered once it is up, and one asked about too" {
    var dyn: toolcenter.Dynamic = .empty;
    defer dyn.deinit(t.allocator);
    const rows = "schemify 1 tools\ntool late.look\n  effect read\n  runs plugin\n" ++
        "  doc\n    | Look.\n  example\n    | {}\n";
    try t.expect(try dyn.addOf(t.allocator, 3, .{ .name = "late" }, rows, .read) == .ok);
    const call = "{\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"late_look\"," ++
        "\"arguments\":{}}}";
    for ([_][]const u8{ "", "ask late.look\n" }) |rules| {
        var late: Late = .{};
        var w: World = undefined;
        try w.init(rules);
        defer w.deinit();
        w.h.ports.dyn = &dyn;
        w.s.listed = dyn.epoch; // no word to the client that its tools changed
        w.h.ports.plugin = .{
            .ctx = &late,
            .call = Late.call,
            .ready = Late.ready,
            .early = Late.asked,
        };
        try w.open("{\"elicitation\":{}}");
        try w.send(call);
        if (rules.len > 0) {
            const ask = try w.line();
            try t.expect(late.early > 0); // it starts while the person reads
            const at = std.mem.indexOf(u8, ask, "\"ask-").? + 1;
            const id = ask[at .. at + std.mem.indexOfScalar(u8, ask[at..], '"').?];
            try w.send(try std.fmt.allocPrint(w.arena.allocator(), "{{\"id\":\"{s}\",\"result\":" ++
                "{{\"action\":\"accept\",\"content\":{{\"allow\":true}}}}}}", .{id}));
        } else while (w.s.again.items.len == 0) try w.s.frame(&w.h);
        try t.expect(!try w.readable());
        try t.expectEqual(0, late.calls);
        late.up = true;
        try w.expect("\\\"n\\\":7");
        try t.expectEqual(1, late.calls);
        // A client that goes takes such a call along.
        late.up = false;
        if (rules.len > 0) continue;
        try w.send(call);
        while (w.s.again.items.len == 0) try w.s.frame(&w.h);
        try w.send("{\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":5}}");
        while (w.s.again.items.len > 0) try w.s.frame(&w.h);
        try t.expectEqual(1, late.calls);
    }
}

/// A plugin host whose short tool answers when the test says so: `{"n":<calls>}`.
const Slow = struct {
    done: bool = false,
    calls: u32 = 0,
    /// Calls the window waited for.
    waited: u32 = 0,

    fn call(
        ctx: *anyopaque,
        a: std.mem.Allocator,
        _: u32,
        _: u32,
        _: []const u8,
        _: []const u8,
    ) std.mem.Allocator.Error!platform.Res([]const u8) {
        const l: *Slow = @ptrCast(@alignCast(ctx));
        l.calls += 1;
        l.waited += 1;
        return .{ .ok = try std.fmt.allocPrint(a, "{{\"n\":{d}}}", .{l.calls}) };
    }

    fn short(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        _: u32,
        _: []const u8,
        _: []const u8,
    ) std.mem.Allocator.Error!platform.Res(u32) {
        const l: *Slow = @ptrCast(@alignCast(ctx));
        l.calls += 1;
        l.done = false;
        return .{ .ok = l.calls };
    }

    fn poll(
        ctx: *anyopaque,
        a: std.mem.Allocator,
        _: u32,
        ticket: u32,
    ) std.mem.Allocator.Error!?platform.Res([]const u8) {
        const l: *Slow = @ptrCast(@alignCast(ctx));
        std.debug.assert(ticket == l.calls); // one at a time
        if (!l.done) return null;
        return .{ .ok = try std.fmt.allocPrint(a, "{{\"n\":{d}}}", .{ticket}) };
    }

    fn door(l: *Slow) harness.ports.Plugin {
        return .{ .ctx = l, .call = call, .short = short, .poll = poll };
    }
};

test "a plugin's short tool holds no frame; each call gets its own answer" {
    var dyn: toolcenter.Dynamic = .empty;
    defer dyn.deinit(t.allocator);
    const rows = "schemify 1 tools\ntool slow.look\n  effect read\n  runs plugin\n" ++
        "  doc\n    | Look.\n  example\n    | {}\n";
    try t.expect(try dyn.addOf(t.allocator, 3, .{ .name = "slow" }, rows, .read) == .ok);
    const look = "{{\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":\"slow_look\"," ++
        "\"arguments\":{{}}}}}}";
    for ([_][]const u8{ "", "ask slow.look\n" }) |rules| {
        var slow: Slow = .{};
        var w: World = undefined;
        try w.init(rules);
        defer w.deinit();
        w.h.ports.dyn = &dyn;
        w.s.listed = dyn.epoch;
        w.h.ports.plugin = slow.door();
        try w.open("{\"elicitation\":{}}");
        // The same call twice is two calls, and the second waits for its turn.
        for ([_]u32{ 5, 6 }) |id| {
            try w.send(try std.fmt.allocPrint(w.arena.allocator(), look, .{id}));
            if (rules.len == 0) continue;
            const ask = try w.line();
            const at = std.mem.indexOf(u8, ask, "\"ask-").? + 1;
            const name = ask[at .. at + std.mem.indexOfScalar(u8, ask[at..], '"').?];
            try w.send(try std.fmt.allocPrint(w.arena.allocator(), "{{\"id\":\"{s}\",\"result\":" ++
                "{{\"action\":\"accept\",\"content\":{{\"allow\":true}}}}}}", .{name}));
        }
        while (w.s.again.items.len + w.s.held.items.len < 2) try w.s.frame(&w.h);
        while (w.h.away.run == null) try w.s.frame(&w.h);
        for (0..5) |_| try w.s.frame(&w.h);
        try t.expect(!try w.readable());
        try t.expectEqual(1, slow.calls);
        slow.done = true;
        const first = try w.line();
        try t.expect(std.mem.indexOf(u8, first, "\"id\":5") != null);
        try t.expect(std.mem.indexOf(u8, first, "\\\"n\\\":1") != null);
        while (slow.calls < 2) try w.s.frame(&w.h);
        slow.done = true;
        const second = try w.line();
        try t.expect(std.mem.indexOf(u8, second, "\"id\":6") != null);
        try t.expect(std.mem.indexOf(u8, second, "\\\"n\\\":2") != null);
        try t.expectEqual(0, slow.waited);
        try t.expectEqual(0, w.h.asks.items.len);
        try t.expectEqual(0, w.h.away.kept.items.len);
        // The answer of a call that was taken back is nobody's: the next one asks anew.
        if (rules.len > 0) continue;
        try w.send(try std.fmt.allocPrint(w.arena.allocator(), look, .{7}));
        while (w.h.away.run == null) try w.s.frame(&w.h);
        try w.send("{\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":7}}");
        while (w.s.again.items.len > 0) try w.s.frame(&w.h);
        slow.done = true;
        while (w.h.away.run != null) try w.s.frame(&w.h);
        try w.send(try std.fmt.allocPrint(w.arena.allocator(), look, .{7}));
        while (w.h.away.run == null) try w.s.frame(&w.h);
        // Nor does a call that was sent after it, and needs no plugin, overtake it.
        try w.send("{\"id\":8,\"method\":\"tools/call\",\"params\":" ++
            "{\"name\":\"job\",\"arguments\":{\"what\":\"list\"}}}");
        while (w.s.again.items.len < 2) try w.s.frame(&w.h);
        slow.done = true;
        try w.expect("\\\"n\\\":4");
        try w.expect("\"id\":8");
    }
}

test "an answer that came is given though the next call starts in the same frame" {
    var dyn: toolcenter.Dynamic = .empty;
    defer dyn.deinit(t.allocator);
    const rows = "schemify 1 tools\ntool slow.look\n  effect read\n  runs plugin\n" ++
        "  doc\n    | Look.\n  example\n    | {}\n";
    try t.expect(try dyn.addOf(t.allocator, 3, .{ .name = "slow" }, rows, .read) == .ok);
    var slow: Slow = .{};
    var w: World = undefined;
    try w.init("ask slow.look\n");
    defer w.deinit();
    const a = w.arena.allocator();
    w.h.ports.dyn = &dyn;
    w.s.listed = dyn.epoch;
    w.h.ports.plugin = slow.door();
    try w.open("{\"elicitation\":{}}");
    var yes: [2][]const u8 = undefined;
    const call = "{{\"id\":{d},\"method\":\"tools/call\",\"params\":" ++
        "{{\"name\":\"slow_look\",\"arguments\":{{}}}}}}";
    const allow = "{{\"id\":\"{s}\",\"result\":{{\"action\":\"accept\"," ++
        "\"content\":{{\"allow\":true}}}}}}";
    for (&yes, 5..) |*y, id| {
        try w.send(try std.fmt.allocPrint(a, call, .{id}));
        const ask = try w.line();
        const name = ask[std.mem.indexOf(u8, ask, "\"ask-").? + 1 ..];
        y.* = try std.fmt.allocPrint(a, allow, .{std.mem.sliceTo(name, '"')});
    }
    try w.send(yes[0]);
    while (w.h.away.run == null) try w.s.frame(&w.h);
    // The second yes and the first answer are there when the next frame comes.
    try w.send(yes[1]);
    try t.io.sleep(.fromMilliseconds(100), .awake);
    slow.done = true;
    try w.expect("\"id\":5");
    try t.expectEqual(2, slow.calls);
    slow.done = true;
    try w.expect("\"id\":6");
    try t.expectEqual(0, slow.waited);
}

test "an answer is for what was asked: a call whose files changed meanwhile asks anew, then waits" {
    var slow: Slow = .{};
    var w: World = undefined;
    try w.init("");
    defer w.deinit();
    const a = w.arena.allocator();
    w.h.ports.plugin = slow.door();
    const door = w.h.ports.plugin.?;
    const dir = w.dir;
    var in = [1][2][]const u8{.{ "deck", "v1" }};
    const c: away.Call = .{ .package = 0, .name = "draw", .body = "{}", .files = .{
        .dir = dir,
        .in = &in,
        .out = &.{"placed"},
    } };
    const put = struct {
        fn put(at: []const u8, text: []const u8) !void {
            var d = try std.Io.Dir.cwd().openDir(t.io, at, .{});
            defer d.close(t.io);
            try d.writeFile(t.io, .{ .sub_path = "placed", .data = text });
        }
    }.put;
    w.h.away.caller = 9;
    try t.expect(try away.call(&w.h, a, door, c) == .err);
    try put(dir, "of v1");
    slow.done = true;
    try away.step(&w.h);
    // The design changed: what was drawn of the old one is not taken for it.
    in[0][1] = "v2";
    try t.expect(try away.call(&w.h, a, door, c) == .err);
    try t.expectEqual(2, slow.calls);
    try put(dir, "of v2");
    slow.done = true;
    try away.step(&w.h);
    const got = try away.call(&w.h, a, door, c);
    try t.expectEqualStrings("of v2", got.ok.files[0]);
    // Another caller has none of it.
    w.h.away.caller = 11;
    try t.expect(try away.call(&w.h, a, door, c) == .err);
    slow.done = true;
    try away.step(&w.h);
    w.h.away.clear();
    // One whose design never stands still is waited for in the end.
    w.h.away.caller = 13;
    for ([_][]const u8{ "a", "b", "c" }) |text| {
        in[0][1] = text;
        try t.expect(try away.call(&w.h, a, door, c) == .err);
        slow.done = true;
        try away.step(&w.h);
    }
    try t.expectEqual(0, slow.waited);
    in[0][1] = "d";
    try t.expect(try away.call(&w.h, a, door, c) == .ok);
    try t.expectEqual(1, slow.waited);
}
