//! `rpc [--listen <socket>]`: the JSON-RPC command stream over the headless methods on stdio until
//! it ends, or on a local socket, one client after another. A Unix socket is chmod 0600; a loopback
//! TCP port admits a client only after `rpc.auth` with the token written to
//! `<state>/rpc/<port>.token`.
//!
//! `serveWith` is the one serve loop (strict: a socket client ends at its first bad line);
//! each request gets its own arena. Exit 0 at the end of stdin, 2 for usage or I/O errors.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../entity/json/json.zig");
const platform = @import("../../interactor/platform/platform.zig");
const cli = @import("cli.zig");
const headless = @import("headless.zig");

const wire = json.wire;
const net = std.Io.net;
const Cli = cli.Cli;

/// Bytes of a TCP listener's token.
const TOKEN_BYTES = 32;

/// A TCP client's admission: `rpc.auth` with `params.token` equal to `hex` (constant time).
const Auth = struct {
    hex: [2 * TOKEN_BYTES]u8,

    /// Whether `token` is this secret.
    pub fn admits(au: *const Auth, token: []const u8) bool {
        if (token.len != au.hex.len) return false;
        var diff: u8 = 0;
        for (token, au.hex) |x, y| diff |= x ^ y;
        return diff == 0;
    }
};

/// The verb.
pub fn rpc(c: *const Cli, words: []const []const u8) !u8 {
    assert(c.cwd.len > 0);
    assert(words.len < 1 << 16);
    var buf: [2][]const u8 = undefined;
    const h: headless.Headless = .{
        .ctx = c.context(),
        .exe = c.exe,
        .flags = c.start.flags(&buf),
        .seed = platform.env.seed(c.ctx.io),
        .root = c.cwd,
    };
    if (words.len == 0) {
        var in_buf: [64 << 10]u8 = undefined;
        var in = std.Io.File.stdin().readerStreaming(c.ctx.io, &in_buf);
        serveWith(&h, &in.interface, c.out, false, null) catch |e| return ioFail(c, e);
        return cli.OK;
    }
    if (words.len != 2 or !std.mem.eql(u8, words[0], "--listen")) return c.usageError();
    listen(c, &h, words[1]) catch |e| return ioFail(c, e);
    return cli.OK;
}

/// Serves requests from `r` until it ends: one reply line per request (none for a
/// notification), flushed each. `strict`: return after the first bad line. `auth`: the
/// first request must be `rpc.auth` with the token.
fn serveWith(
    h: *const headless.Headless,
    r: *std.Io.Reader,
    w: *std.Io.Writer,
    strict: bool,
    auth: ?*const Auth,
) !void {
    assert(h.root.len > 0);
    assert(auth == null or strict);
    const gpa = h.ctx.gpa;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    var admitted = auth == null;
    // Bounded by the input: every pass reads one frame or ends.
    while (true) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var t: json.Tree = .empty;
        var reply: std.ArrayList(u8) = .empty;
        var bad = false;
        switch (try wire.readFrame(r, gpa, &line)) {
            .end => return,
            .too_long => {
                try wire.failure(&t, null, wire.PARSE_ERROR, "line over 16 MiB", a, &reply);
                bad = true;
            },
            .line => {
                if (blank(line.items)) continue;
                if (try wire.decode(&t, a, line.items, &reply)) |req| {
                    if (!admitted) {
                        admitted = admits(&t, req, auth.?);
                        bad = !admitted;
                        if (admitted) {
                            try wire.result(&t, req.id, try t.boolean(a, true), a, &reply);
                        } else {
                            const why = "send rpc.auth with the token first";
                            try wire.failure(&t, req.id, wire.UNAUTHORIZED, why, a, &reply);
                        }
                    } else switch (try h.call(a, &t, req.method, req.params)) {
                        .result => |n| if (req.id) |id| {
                            try wire.result(&t, id, n, a, &reply);
                        },
                        .err => |e| if (req.id) |id| {
                            try wire.failure(&t, id, e.code, e.message, a, &reply);
                        },
                    }
                } else bad = true;
            },
        }
        try w.writeAll(reply.items);
        // tidy: allow(flush-in-loop) each reply reaches its client before the next request
        try w.flush();
        if (strict and bad) return;
    }
}

// ---- private ----

/// A line of ASCII whitespace only (space, tab, LF, form feed, CR) gets no reply.
fn blank(line: []const u8) bool {
    for (line) |b| if (std.mem.indexOfScalar(u8, " \t\n\x0c\r", b) == null) return false;
    return true;
}

fn admits(t: *const json.Tree, req: wire.Request, au: *const Auth) bool {
    if (!std.mem.eql(u8, req.method, "rpc.auth")) return false;
    const tok = t.get(req.params, "token") orelse return false;
    return au.admits(t.asStr(tok) orelse return false);
}

fn ioFail(c: *const Cli, e: anyerror) !u8 {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    if (e != error.Reported) try c.err.print("rpc: {s}\n", .{platform.osText(e)});
    return cli.USAGE_ERROR;
}

/// `--listen <addr>`: a numeric `a.b.c.d:port` or `[v6]:port` is TCP and must be loopback;
/// anything else is a Unix socket path. Serves one client after another until the listener
/// fails; a client's error prints `rpc client: <e>` and serving goes on.
fn listen(c: *const Cli, h: *const headless.Headless, addr: []const u8) !void {
    assert(addr.len > 0);
    assert(h.root.len > 0);
    const io = c.ctx.io;
    var auth: ?Auth = null;
    var server = if (tcpAddress(addr)) |ip| blk: {
        const why = "only loopback addresses (127.0.0.1, ::1) are served";
        if (!loopback(ip)) return reported(c, why);
        var s = try ip.listen(io, .{ .reuse_address = true });
        errdefer s.deinit(io);
        var raw: [TOKEN_BYTES]u8 = undefined;
        io.random(&raw);
        auth = .{ .hex = std.fmt.bytesToHex(raw, .lower) };
        const port = s.socket.address.getPort();
        const state = (try platform.env.stateDir(c.context(), c.a)) orelse
            return reported(c, "no state directory for the TCP token file");
        const file = try tokenFile(c, state, port, &auth.?.hex);
        try c.err.print("rpc: listening on 127.0.0.1:{d}; token in {s}\n", .{ port, file });
        try c.err.flush();
        break :blk s;
    } else try unixListen(c, addr);
    defer server.deinit(io);
    // A server: runs until the listener fails.
    while (true) {
        const stream = try server.accept(io);
        defer stream.close(io);
        var rb: [64 << 10]u8 = undefined;
        var wb: [64 << 10]u8 = undefined;
        var r = stream.reader(io, &rb);
        var w = stream.writer(io, &wb);
        serveWith(h, &r.interface, &w.interface, true, if (auth) |*x| x else null) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            try c.err.print("rpc client: {s}\n", .{platform.osText(e)});
            // tidy: allow(flush-in-loop) a long-lived server reports each client as it ends
            try c.err.flush();
        };
    }
}

/// Prints `rpc: <msg>`; the caller's exit 2.
fn reported(c: *const Cli, msg: []const u8) error{ Reported, WriteFailed } {
    c.err.print("rpc: {s}\n", .{msg}) catch return error.WriteFailed;
    return error.Reported;
}

fn tcpAddress(addr: []const u8) ?net.IpAddress {
    const colon = std.mem.lastIndexOfScalar(u8, addr, ':') orelse return null;
    const port = std.fmt.parseInt(u16, addr[colon + 1 ..], 10) catch return null;
    var host = addr[0..colon];
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') {
        host = host[1 .. host.len - 1];
    }
    return net.IpAddress.parse(host, port) catch null;
}

const LOOPBACK6 = [16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };

fn loopback(ip: net.IpAddress) bool {
    return switch (ip) {
        .ip4 => |x| x.bytes[0] == 127,
        .ip6 => |x| std.mem.eql(u8, &x.bytes, &LOOPBACK6),
    };
}

/// A Unix socket at `path`: refused under a world-writable directory; a stale socket file
/// nobody listens on is replaced; the socket is chmod 0600.
fn unixListen(c: *const Cli, path: []const u8) !net.Server {
    assert(path.len > 0);
    assert(c.cwd.len > 0);
    const io = c.ctx.io;
    const dir = std.fs.path.dirname(path) orelse ".";
    const st = try std.Io.Dir.cwd().statFile(io, dir, .{});
    if (st.permissions.toMode() & 0o002 != 0) return reported(c, try std.fmt.allocPrint(
        c.a,
        "{s}: every user can write this directory; put the socket under $XDG_RUNTIME_DIR " ++
            "or a directory of your own",
        .{dir},
    ));
    const ua = try net.UnixAddress.init(path);
    const old = std.Io.Dir.cwd().statFile(io, path, .{}) catch null;
    if (old != null and old.?.kind == .unix_domain_socket) {
        // tidy: allow(swallowed-error) a stale socket that will not go makes `listen` fail
        if (ua.connect(io)) |s| s.close(io) else |_| std.Io.Dir.cwd().deleteFile(io, path) catch {};
    }
    const s = try ua.listen(io, .{});
    const mode: std.Io.File.Permissions = .fromMode(0o600);
    try std.Io.Dir.cwd().setFilePermissions(io, path, mode, .{});
    return s;
}

/// Writes the token to `<state>/rpc/<port>.token` (0600, no newline); returns its path.
fn tokenFile(c: *const Cli, state: []const u8, port: u16, hex: []const u8) ![]const u8 {
    const io = c.ctx.io;
    const dir = try std.fs.path.join(c.a, &.{ state, "rpc" });
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const path = try std.fmt.allocPrint(c.a, "{s}/{d}.token", .{ dir, port });
    // tidy: allow(swallowed-error) none yet is the usual case; `createFile` below is checked
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
    const f = try std.Io.Dir.cwd().createFile(io, path, .{
        .exclusive = true,
        .permissions = .fromMode(0o600),
    });
    defer f.close(io);
    try f.writeStreamingAll(io, hex);
    assert(hex.len == 2 * TOKEN_BYTES);
    return path;
}
