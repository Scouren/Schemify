//! The person's agent program as a child of the window: lines written to it and read from it.
//! One task reads, one writes and one keeps the end of what it says on stderr, so neither a slow
//! program nor a long answer holds a frame. It is its own process group, and what it started ends
//! with it.
//!
//! Bounds: a line of at most `json.wire.LINE_MAX` bytes; `INBOX_MAX` lines waiting, then its pipe
//! fills and it waits; the last `ERR_MAX` bytes of stderr. Pinned (`start`/`stop`).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const json = @import("../../entity/json/json.zig");
const platform = @import("../platform/platform.zig");

const INBOX_MAX = 4096;
const ERR_MAX = 2048;

pub const Cli = struct {
    gpa: Allocator,
    io: Io,
    child: std.process.Child,
    pid: linux.pid_t,
    in: Io.File,
    out: Io.File,
    err: Io.File,
    /// Guards the fields below.
    mutex: Io.Mutex = .init,
    room: Io.Condition = .init,
    more: Io.Condition = .init,
    inbox: std.ArrayList([]u8) = .empty,
    unsent: std.ArrayList(u8) = .empty,
    errors: std.ArrayList(u8) = .empty,
    ended: bool = false,
    reader: Io.Future(void) = undefined,
    writer: Io.Future(void) = undefined,
    listener: Io.Future(void) = undefined,

    /// Starts `argv` in `cwd` with the environment of `ctx`, on whose `PATH` alone the program is
    /// looked for: a test's has none, so no test starts the person's. `more` is set beside it, when
    /// it has a name.
    pub fn start(
        ctx: *const platform.Context,
        argv: []const []const u8,
        cwd: []const u8,
        more: [2][]const u8,
    ) !*Cli {
        assert(argv.len > 0);
        assert(std.fs.path.isAbsolute(cwd));
        const io = ctx.io;
        var words: [platform.process.ARGV_MAX][]const u8 = undefined;
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        assert(argv.len <= words.len);
        @memcpy(words[0..argv.len], argv);
        words[0] = found(ctx, &buf, argv[0]) orelse return error.FileNotFound;
        const c = try ctx.gpa.create(Cli);
        errdefer ctx.gpa.destroy(c);
        var env = try ctx.environ.clone(ctx.gpa);
        defer env.deinit();
        if (more[0].len > 0) try env.put(more[0], more[1]);
        var child = try std.process.spawn(io, .{
            .argv = words[0..argv.len],
            .environ_map = &env,
            .cwd = .{ .path = cwd },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = 0,
        });
        errdefer child.kill(io);
        c.* = .{
            .gpa = ctx.gpa,
            .io = io,
            .child = child,
            .pid = child.id.?,
            .in = child.stdin.?,
            .out = child.stdout.?,
            .err = child.stderr.?,
        };
        c.reader = try io.concurrent(read, .{c});
        errdefer c.reader.cancel(io);
        c.writer = try io.concurrent(write, .{c});
        errdefer c.writer.cancel(io);
        c.listener = try io.concurrent(listen, .{c});
        return c;
    }

    /// Ends the program, and what it started, at once.
    pub fn stop(c: *Cli) void {
        const io = c.io;
        _ = linux.kill(-c.pid, .KILL); // it may be gone: then its group is what it left behind
        c.reader.cancel(io);
        c.writer.cancel(io);
        c.listener.cancel(io);
        c.child.kill(io);
        for (c.inbox.items) |l| c.gpa.free(l);
        c.inbox.deinit(c.gpa);
        c.unsent.deinit(c.gpa);
        c.errors.deinit(c.gpa);
        c.gpa.destroy(c);
    }

    /// Writes `text`, whole lines.
    pub fn send(c: *Cli, text: []const u8) Allocator.Error!void {
        assert(std.mem.endsWith(u8, text, "\n"));
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        if (c.ended) return;
        try c.unsent.appendSlice(c.gpa, text);
        c.more.signal(c.io);
    }

    /// Moves the lines that came since to `into` (owned by the caller), oldest first. False once
    /// it ended and nothing is left to read.
    pub fn take(c: *Cli, into: *std.ArrayList([]u8)) Allocator.Error!bool {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        try into.appendSlice(c.gpa, c.inbox.items);
        c.inbox.clearRetainingCapacity();
        c.room.signal(c.io);
        return !c.ended or into.items.len > 0;
    }

    /// The end of what it said on stderr, in `a`.
    pub fn said(c: *Cli, a: Allocator) Allocator.Error![]const u8 {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        return a.dupe(u8, std.mem.trim(u8, c.errors.items, " \t\r\n"));
    }
};

/// Where `program` is on the `PATH` of `ctx`; null: nowhere.
pub fn found(
    ctx: *const platform.Context,
    buf: *[Io.Dir.max_path_bytes]u8,
    program: []const u8,
) ?[]const u8 {
    const search = ctx.environ.get("PATH") orelse return null;
    const path = platform.process.onPath(ctx.io, buf, program, search);
    return if (std.mem.indexOfScalar(u8, path, '/') == null) null else path;
}

fn read(c: *Cli) void {
    lines(c) catch {}; // tidy: allow(swallowed-error) any end is the program's end
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    c.ended = true;
    c.more.signal(c.io);
}

fn lines(c: *Cli) !void {
    var buf: [64 << 10]u8 = undefined;
    var r = c.out.readerStreaming(c.io, &buf);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(c.gpa);
    // Bounded by the input.
    while (true) {
        switch (try json.wire.readFrame(&r.interface, c.gpa, &line)) {
            .end => return,
            .too_long => continue,
            .line => if (line.items.len == 0) continue,
        }
        const own = try c.gpa.dupe(u8, line.items);
        errdefer c.gpa.free(own);
        try c.mutex.lock(c.io);
        defer c.mutex.unlock(c.io);
        while (c.inbox.items.len >= INBOX_MAX) try c.room.wait(c.io, &c.mutex);
        try c.inbox.append(c.gpa, own);
    }
}

fn write(c: *Cli) void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(c.gpa);
    // Bounded: ends when the program did, or is stopped.
    while (true) {
        {
            c.mutex.lock(c.io) catch return;
            defer c.mutex.unlock(c.io);
            while (c.unsent.items.len == 0) {
                if (c.ended) return;
                c.more.wait(c.io, &c.mutex) catch return;
            }
            std.mem.swap(std.ArrayList(u8), &out, &c.unsent);
        }
        defer out.clearRetainingCapacity();
        var w = c.in.writerStreaming(c.io, &.{});
        w.interface.writeAll(out.items) catch return;
    }
}

fn listen(c: *Cli) void {
    var buf: [ERR_MAX]u8 = undefined;
    var r = c.err.readerStreaming(c.io, &buf);
    while (true) { // bounded by the program's output
        const got = r.interface.peekGreedy(1) catch return;
        c.mutex.lock(c.io) catch return;
        defer c.mutex.unlock(c.io);
        c.errors.appendSlice(c.gpa, got) catch return;
        const over = c.errors.items.len -| ERR_MAX;
        c.errors.replaceRangeAssumeCapacity(0, over, &.{});
        r.interface.toss(got.len);
    }
}

test "lines go both ways, stderr is kept, and what it started ends with it" {
    const t = std.testing;
    var env = try t.environ.createMap(t.allocator);
    defer env.deinit();
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &env };
    var c = try Cli.start(&ctx, &.{
        "sh", "-c", "echo oops >&2; sleep 600 & while read x; do echo \"got $x $MORE\"; done",
    }, "/tmp", .{ "MORE", "too" });
    defer c.stop();
    try c.send("one\ntwo\n");
    var got: std.ArrayList([]u8) = .empty;
    defer {
        for (got.items) |l| t.allocator.free(l);
        got.deinit(t.allocator);
    }
    for (0..1000) |_| {
        try t.expect(try c.take(&got));
        const words = try c.said(t.allocator);
        defer t.allocator.free(words);
        if (got.items.len == 2 and words.len > 0) break;
        try t.io.sleep(.fromMilliseconds(5), .awake);
    }
    try t.expectEqualStrings("got two too", got.items[1]);
}
