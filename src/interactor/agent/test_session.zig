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
