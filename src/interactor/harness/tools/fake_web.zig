//! A scripted web server on 127.0.0.1 for the tests of `web.fetch`: one answer body per request, in
//! order (the last repeats), and every request kept as `<path> <body>\n` in `seen`. Test-only.
// tidy: allow-file(missing-assertion) a test fixture

const std = @import("std");
const t = std.testing;
const Io = std.Io;

/// The scripted gateway: set `io` and `script`, then `start`.
pub const Gateway = struct {
    io: Io,
    server: Io.net.Server,
    url_buf: [32]u8 = undefined,
    url_len: usize = 0,
    task: Io.Future(void) = undefined,
    /// One answer body per request, in order; the last repeats.
    script: []const []const u8,
    /// The answers' statuses (200 when not given). 0: the connection closes with no answer.
    statuses: []const u16 = &.{},
    /// The answer to this request stays open after its body (a client that is stopped).
    hold: usize = std.math.maxInt(usize),
    /// The conversation ships traces here (`Config.sharing`).
    sharing: bool = false,
    /// The project root the harness reads ("" = none: no files).
    root: []const u8 = "",
    /// The door is a subagent's.
    child: bool = false,
    /// The user's config (`Ports.config`).
    config: ?*@import("../../../entity/config/config.zig").Config = null,
    n: usize = 0,
    /// Every request as `<path> <body>\n`.
    seen: std.ArrayList(u8) = .empty,
    mutex: Io.Mutex = .init,

    /// Listens on a free loopback port and serves on a concurrent task.
    pub fn start(g: *Gateway) !void {
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        g.server = try addr.listen(g.io, .{});
        const port = g.server.socket.address.getPort();
        const u = try std.fmt.bufPrint(&g.url_buf, "http://127.0.0.1:{d}", .{port});
        g.url_len = u.len;
        g.task = try g.io.concurrent(serve, .{g});
    }

    /// The base URL to give a conversation.
    pub fn url(g: *const Gateway) []const u8 {
        return g.url_buf[0..g.url_len];
    }

    /// Stops serving and closes the socket.
    pub fn deinit(g: *Gateway) void {
        g.task.cancel(g.io);
        g.server.deinit(g.io);
    }

    fn serve(g: *Gateway) void {
        // Bounded by `deinit`, which cancels the task: each pass answers one connection.
        while (true) {
            const conn = g.server.accept(g.io) catch return;
            defer conn.close(g.io);
            var rbuf: [1 << 16]u8 = undefined;
            var r = conn.reader(g.io, &rbuf);
            var wbuf: [4096]u8 = undefined;
            var w = conn.writer(g.io, &wbuf);
            // A cancel the stream saw comes back as ReadFailed or WriteFailed. It is signalled
            // once only, so going on to `accept` would block `deinit` for good.
            g.answer(&r.interface, &w.interface) catch |e| {
                if ((r.err orelse (w.err orelse e)) == error.Canceled) return;
            };
        }
    }

    fn answer(g: *Gateway, r: *Io.Reader, w: *Io.Writer) !void {
        const first = try r.takeDelimiterInclusive('\n');
        var words = std.mem.tokenizeScalar(u8, first, ' ');
        _ = words.next();
        var path_buf: [64]u8 = undefined;
        const p = words.next() orelse "";
        const path = path_buf[0..@min(p.len, 64)];
        @memcpy(path, p[0..path.len]);
        var len: usize = 0;
        // Bounded by the 64 KiB read buffer: each pass takes one header line.
        while (true) {
            const hl = std.mem.trimEnd(u8, try r.takeDelimiterInclusive('\n'), "\r\n");
            if (hl.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, hl, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(hl[0..colon], "content-length")) {
                len = try std.fmt.parseInt(usize, std.mem.trim(u8, hl[colon + 1 ..], " "), 10);
            }
        }
        const body = try r.readAllocAll(t.allocator, len);
        defer t.allocator.free(body);
        try g.mutex.lock(g.io);
        const i = @min(g.n, g.script.len - 1);
        g.n += 1;
        try g.seen.print(t.allocator, "{s} {s}\n", .{ path, body });
        g.mutex.unlock(g.io);
        const status: u16 = if (i < g.statuses.len) g.statuses[i] else 200;
        if (status == 0) return;
        const more: usize = @intFromBool(i == g.hold);
        try w.print("HTTP/1.1 {d} X\r\nContent-Type: application/x-ndjson\r\n" ++
            "Content-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{
            status,
            g.script[i].len + more,
            g.script[i],
        });
        try w.flush();
        if (more > 0) _ = try r.takeByte(); // until the client goes away
    }
};

test "deinit stops a gateway that is reading a request" {
    var g: Gateway = .{ .io = t.io, .server = undefined, .script = &.{"{}"} };
    defer g.seen.deinit(t.allocator);
    try g.start();
    // A client that connects and stays silent: the server waits in its read. Before the
    // cancel was passed on, it then went back to `accept` and `deinit` never returned.
    const conn = try g.server.socket.address.connect(t.io, .{ .mode = .stream });
    defer conn.close(t.io);
    try t.io.sleep(.fromMilliseconds(50), .awake);
    g.deinit();
}
