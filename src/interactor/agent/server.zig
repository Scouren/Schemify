//! The local socket the person's agent reaches this window's tools through: `schemify mcp`, which
//! the agent starts, copies its stdin and stdout to it. One task accepts, and each connection has
//! one that reads and one that writes, so a client that stalls never holds a frame. What needs no
//! app state (the handshake, the tool list) is answered on the reader; the rest waits in `inbox`
//! for the window's frame, which is the only thread that touches the editor.
//!
//! The socket is named by the project's root, mode 0600, under the person's runtime directory: a
//! process of the same person may connect, as it may already edit their files. What a call may do
//! is the tool door's to decide (`harness/tools/consent.zig`).
//!
//! Bounds: `PEERS_MAX` connections; a message of at most `json.wire.LINE_MAX` bytes; `INBOX_MAX`
//! messages waiting, then the reader waits; `OUT_MAX` bytes unsent, then the connection is
//! dropped. Pinned (`start`/`stop`): the tasks point into it.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../../entity/json/json.zig");
const mcp = @import("../../entity/agent/mcp.zig");
const platform = @import("../platform/platform.zig");

const PEERS_MAX = 8;
const INBOX_MAX = 256;
const OUT_MAX = 64 << 20;

/// A message for the app from connection `peer`, owned by the taker; "" when the connection ended.
pub const Message = struct { peer: u32, text: []u8 };

const Conn = struct {
    server: *Server,
    /// Never reused; 0 is no connection.
    id: u32,
    stream: Io.net.Stream,
    peer: mcp.Peer = .{},
    /// Unsent bytes, under `Server.mutex`.
    out: std.ArrayList(u8) = .empty,
    more: Io.Condition = .init,
    /// The reader ended: the writer ends once `out` is empty.
    ended: bool = false,
    reader: Io.Future(void),
    writer: Io.Future(void),
};

pub const Server = struct {
    gpa: Allocator,
    io: Io,
    path: []const u8,
    version: []const u8,
    listener: Io.net.Server,
    accepting: Io.Future(void) = undefined,
    /// Guards every field below, and each connection's `out` and `ended`.
    mutex: Io.Mutex = .init,
    room: Io.Condition = .init,
    conns: std.ArrayList(*Conn) = .empty,
    inbox: std.ArrayList(Message) = .empty,
    next: u32 = 1,
    /// The `tools/list` result, as `setTools` last wrote it.
    tools: []u8,

    /// Listens for the project at `root`; null when another window already serves it. `tools` is
    /// owned from here on; `version` is lent.
    pub fn start(
        ctx: *const platform.Context,
        root: []const u8,
        version: []const u8,
        tools: []u8,
    ) !?*Server {
        assert(tools.len > 0);
        const gpa = ctx.gpa;
        const io = ctx.io;
        const at = blk: {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            break :blk try gpa.dupe(u8, try socketPath(ctx, arena.allocator(), root));
        };
        errdefer gpa.free(at);
        const dir = std.fs.path.dirname(at).?;
        try Io.Dir.cwd().createDirPath(io, dir);
        try Io.Dir.cwd().setFilePermissions(io, dir, .fromMode(0o700), .{});
        const address: Io.net.UnixAddress = try .init(at);
        if (address.connect(io)) |s| { // a window that is alive answers
            s.close(io);
            gpa.free(at);
            return null;
        } else |_| Io.Dir.cwd().deleteFile(io, at) catch |e| if (e != error.FileNotFound) return e;
        var listener = try address.listen(io, .{});
        errdefer listener.deinit(io);
        try Io.Dir.cwd().setFilePermissions(io, at, .fromMode(0o600), .{});
        const s = try gpa.create(Server);
        errdefer gpa.destroy(s);
        s.* = .{
            .gpa = gpa,
            .io = io,
            .path = at,
            .version = version,
            .listener = listener,
            .tools = tools,
        };
        s.accepting = try io.concurrent(accept, .{s});
        return s;
    }

    /// Ends every connection and removes the socket.
    pub fn stop(s: *Server) void {
        const io = s.io;
        s.accepting.cancel(io);
        for (s.conns.items) |c| s.end(c);
        s.conns.deinit(s.gpa);
        for (s.inbox.items) |m| s.gpa.free(m.text);
        s.inbox.deinit(s.gpa);
        s.listener.deinit(io);
        // tidy: allow(swallowed-error) a socket file left behind is replaced by the next window
        Io.Dir.cwd().deleteFile(io, s.path) catch {};
        s.gpa.free(s.path);
        s.gpa.free(s.tools);
        s.gpa.destroy(s);
    }

    /// The messages that came since, oldest first, moved to `into`. Frees the connections that
    /// ended. Returns whether any is open.
    pub fn take(s: *Server, into: *std.ArrayList(Message)) Allocator.Error!bool {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        try into.appendSlice(s.gpa, s.inbox.items);
        s.inbox.clearRetainingCapacity();
        s.room.broadcast(s.io);
        var i: usize = 0;
        while (i < s.conns.items.len) {
            const c = s.conns.items[i];
            if (!c.ended or c.out.items.len > 0) {
                i += 1;
                continue;
            }
            _ = s.conns.swapRemove(i);
            s.mutex.unlock(s.io); // its tasks take the lock to end
            s.end(c);
            s.mutex.lockUncancelable(s.io);
        }
        return s.conns.items.len > 0;
    }

    /// Sends `text`, whole messages, to connection `peer`; nothing when it is gone.
    pub fn send(s: *Server, peer: u32, text: []const u8) Allocator.Error!void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        for (s.conns.items) |c| if (c.id == peer) return s.queue(c, text);
    }

    /// Where the person of connection `peer` is asked.
    pub fn asks(s: *Server, peer: u32) @FieldType(mcp.Peer, "asks") {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        for (s.conns.items) |c| if (c.id == peer) return c.peer.asks;
        return .no;
    }

    /// Replaces the tool list (owned from here on) and tells every client.
    pub fn setTools(s: *Server, tools: []u8) Allocator.Error!void {
        assert(tools.len > 0);
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.gpa.free(s.tools);
        s.tools = tools;
        for (s.conns.items) |c| try s.queue(c, mcp.TOOLS_CHANGED);
    }

    // ---- private ----

    /// Under the lock.
    fn queue(s: *Server, c: *Conn, text: []const u8) Allocator.Error!void {
        if (c.ended) return;
        if (c.out.items.len + text.len > OUT_MAX) {
            c.out.clearRetainingCapacity();
            c.ended = true;
        } else try c.out.appendSlice(s.gpa, text);
        c.more.signal(s.io);
    }

    fn end(s: *Server, c: *Conn) void {
        c.reader.cancel(s.io);
        c.writer.cancel(s.io);
        c.stream.close(s.io);
        c.out.deinit(s.gpa);
        s.gpa.destroy(c);
    }

    fn accept(s: *Server) void {
        while (true) { // bounded: `stop` cancels it, or the listener fails
            const stream = s.listener.accept(s.io) catch return;
            s.open(stream) catch stream.close(s.io);
        }
    }

    fn open(s: *Server, stream: Io.net.Stream) !void {
        try s.mutex.lock(s.io);
        defer s.mutex.unlock(s.io);
        if (s.conns.items.len == PEERS_MAX) return error.TooMany;
        try s.conns.ensureUnusedCapacity(s.gpa, 1);
        const c = try s.gpa.create(Conn);
        errdefer s.gpa.destroy(c);
        c.* = .{
            .server = s,
            .id = s.next,
            .stream = stream,
            .reader = undefined,
            .writer = undefined,
        };
        c.writer = try s.io.concurrent(write, .{c});
        errdefer c.writer.cancel(s.io);
        c.reader = try s.io.concurrent(read, .{c});
        s.next += 1;
        s.conns.appendAssumeCapacity(c);
    }

    /// Hands `text` to the app, waiting while the inbox is full.
    fn deliver(s: *Server, peer: u32, text: []u8) !void {
        errdefer s.gpa.free(text);
        try s.mutex.lock(s.io);
        defer s.mutex.unlock(s.io);
        while (s.inbox.items.len >= INBOX_MAX) try s.room.wait(s.io, &s.mutex);
        try s.inbox.append(s.gpa, .{ .peer = peer, .text = text });
    }
};

fn read(c: *Conn) void {
    const s = c.server;
    messages(c) catch {}; // tidy: allow(swallowed-error) any end is the connection's end
    s.deliver(c.id, &.{}) catch {}; // tidy: allow(swallowed-error) only a stop cancels it
    s.mutex.lockUncancelable(s.io);
    defer s.mutex.unlock(s.io);
    c.ended = true;
    c.more.signal(s.io);
}

fn messages(c: *Conn) !void {
    const s = c.server;
    var buf: [64 << 10]u8 = undefined;
    var r = c.stream.reader(s.io, &buf);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(s.gpa);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(s.gpa);
    // Bounded by the input.
    while (true) {
        switch (try json.wire.readFrame(&r.interface, s.gpa, &line)) {
            .end => return,
            .too_long => return error.TooLong,
            .line => if (line.items.len == 0) continue,
        }
        out.clearRetainingCapacity();
        const got = blk: {
            try s.mutex.lock(s.io);
            defer s.mutex.unlock(s.io);
            const got = try mcp.answer(s.gpa, &out, &c.peer, s.version, s.tools, line.items);
            if (out.items.len > 0) try s.queue(c, out.items);
            break :blk got;
        };
        if (got == .app) try s.deliver(c.id, try s.gpa.dupe(u8, line.items));
    }
}

fn write(c: *Conn) void {
    const s = c.server;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(s.gpa);
    // Bounded: ends when the reader did and nothing is unsent, or the client is gone.
    while (true) {
        {
            s.mutex.lock(s.io) catch return;
            defer s.mutex.unlock(s.io);
            while (c.out.items.len == 0) {
                if (c.ended) return;
                c.more.wait(s.io, &s.mutex) catch return;
            }
            std.mem.swap(std.ArrayList(u8), &out, &c.out);
        }
        defer out.clearRetainingCapacity();
        var w = c.stream.writer(s.io, &.{});
        w.interface.writeAll(out.items) catch return;
    }
}

/// The socket of the window that has the project at `root` open, in `a`.
pub fn socketPath(ctx: *const platform.Context, a: Allocator, root: []const u8) ![]const u8 {
    assert(std.fs.path.isAbsolute(root));
    const run = ctx.environ.get("XDG_RUNTIME_DIR") orelse "";
    const own = if (run.len > 0) null else (try platform.env.stateDir(ctx, a)) orelse
        return error.NoStateDirectory;
    defer if (own) |d| a.free(d);
    const hash = std.hash.Fnv1a_64.hash(std.mem.trimEnd(u8, root, "/"));
    return std.fmt.allocPrint(a, "{s}/schemify/{x:0>16}.sock", .{ own orelse run, hash });
}
