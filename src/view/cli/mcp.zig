//! `mcp [--setup|--pane] [<dir>]`: the open window's tools for the person's own agent, which
//! starts this verb and speaks the Model Context Protocol on its stdin and stdout. It only copies
//! bytes between them and the window's socket (`interactor/agent/server.zig`): the window holds the
//! design, the staged changes and the permissions.
//!
//! The project is the nearest one above `<dir>` (the working directory by default). With no window
//! on it, every request is answered with what to do. Exit 0 when either side ends.
//!
//! `--setup` writes the project's configuration of each agent (`agents.SETUP`): the server, its
//! tools allowed (the window asks for what needs the person), and no edits of design files behind
//! the window's back. A file that is there stays as it is, and what to add to it is printed.
//!
//! `--pane` is how the window's own pane starts it: what a call must ask, the pane asks.
// tidy: allow-file(unbuffered-writer) `pump` writes what one read gave, whole

const std = @import("std");
const assert = std.debug.assert;
const json = @import("../../entity/json/json.zig");
const protocol = @import("../../entity/agent/mcp.zig");
const agents = @import("../../entity/agent/agents.zig");
const agent = @import("../../interactor/agent/server.zig");
const platform = @import("../../interactor/platform/platform.zig");
const spines = @import("../../interactor/spines/spines.zig");
const cli = @import("cli.zig");
const Cli = cli.Cli;
const Io = std.Io;

/// JSON-RPC's first code for a server's own errors.
const NO_WINDOW: i32 = -32000;

/// The verb.
pub fn mcp(c: *const Cli, all: []const []const u8) !u8 {
    const writes = all.len > 0 and std.mem.eql(u8, all[0], "--setup");
    const pane = all.len > 0 and std.mem.eql(u8, all[0], "--pane");
    const words = all[@intFromBool(writes or pane)..];
    if (words.len > 1 or (words.len == 1 and std.mem.startsWith(u8, words[0], "-"))) {
        return c.usageError();
    }
    const io = c.ctx.io;
    const dir = if (words.len == 1) words[0] else ".";
    // A name in the directory: the lookup starts at a file's folder.
    const file = try std.fs.path.join(c.a, &.{ dir, spines.project_file.FILE });
    const root = try spines.load.projectRoot(c.context(), c.a, c.cwd, file);
    if (writes) return setup(c, root);
    const path = try agent.socketPath(c.context(), c.a, root);
    assert(path.len > 0);
    const address = Io.net.UnixAddress.init(path) catch return noWindow(c, root);
    const stream = address.connect(io) catch return noWindow(c, root);
    defer stream.close(io);
    if (pane) {
        var first = stream.writer(io, &.{});
        first.interface.writeAll(protocol.PANE) catch return noWindow(c, root);
    }
    var up = try io.concurrent(toWindow, .{ io, stream });
    defer up.cancel(io);
    var buf: [64 << 10]u8 = undefined;
    var from = stream.reader(io, &buf);
    var out = Io.File.stdout().writerStreaming(io, &.{});
    pump(&from.interface, &out.interface);
    return cli.OK;
}

fn setup(c: *const Cli, root: []const u8) !u8 {
    for (agents.SETUP) |f| {
        const path = try std.fs.path.join(c.a, &.{ root, f[0] });
        if (platform.fs.exists(c.ctx.io, path)) {
            const has = switch (try platform.fs.read(c.ctx.io, c.a, path)) {
                .ok => |text| std.mem.eql(u8, text, f[1]),
                .err => false,
            };
            if (has) try c.out.print("{s}: as it should be\n", .{f[0]}) else {
                try c.out.print("{s}: is yours; add this to it:\n\n{s}\n", .{ f[0], f[1] });
            }
        } else if (try platform.fs.writeAtomic(c.ctx.io, c.a, path, f[1])) |why| {
            try c.err.print("schemify mcp: {s}\n", .{why});
            return cli.USAGE_ERROR;
        } else try c.out.print("{s}: written\n", .{f[0]});
    }
    return cli.OK;
}

/// The agent's messages to the window; its end is the connection's.
fn toWindow(io: Io, stream: Io.net.Stream) void {
    var buf: [64 << 10]u8 = undefined;
    var in = Io.File.stdin().readerStreaming(io, &buf);
    var to = stream.writer(io, &.{});
    pump(&in.interface, &to.interface);
    stream.shutdown(io, .send) catch {}; // tidy: allow(swallowed-error) the window went first
}

/// Copies what has come as it comes, until either side ends.
fn pump(r: *Io.Reader, w: *Io.Writer) void {
    while (true) { // bounded by the input
        const got = r.peekGreedy(1) catch return;
        w.writeAll(got) catch return;
        r.toss(got.len);
    }
}

fn noWindow(c: *const Cli, root: []const u8) !u8 {
    const why = try std.fmt.allocPrint(c.a, "no Schemify window has {s} open: open it " ++
        "(schemify edit {s}), then connect again", .{ root, root });
    try c.err.print("schemify mcp: {s}\n", .{why});
    try c.err.flush();
    var buf: [64 << 10]u8 = undefined;
    var in = Io.File.stdin().readerStreaming(c.ctx.io, &buf);
    var line: std.ArrayList(u8) = .empty;
    // Bounded by the input.
    while (try json.wire.readFrame(&in.interface, c.a, &line) != .end) {
        var t: json.Tree = .empty;
        const message = switch (try json.parse(&t, c.a, line.items)) {
            .ok => |n| n,
            .err => continue,
        };
        if (t.tagOf(message) != .obj) continue;
        const id = try protocol.idOf(c.a, &t, message) orelse continue;
        var out: std.ArrayList(u8) = .empty;
        try protocol.refuse(c.a, &out, id, NO_WINDOW, why);
        try c.out.writeAll(out.items);
        // tidy: allow(flush-in-loop) each reply reaches the agent before its next request
        try c.out.flush();
    }
    return cli.USAGE_ERROR;
}
