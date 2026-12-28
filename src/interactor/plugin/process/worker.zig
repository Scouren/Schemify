//! One warm child process spoken to over stdio, one JSON object per line (docs/plugins/
//! process-plugins.md). The pattern of the draw worker (`harness/tools/draw_worker.zig`): spawn
//! once, keep it, write a line, read lines with a deadline, kill it when it misbehaves, start it
//! again when it died.
//!
//! Bounds: a line is at most `LINE_MAX` bytes (a longer one kills the child), a read waits at
//! most the caller's deadline. The child's environment is exactly the map it is given
//! (`child.env`); its stderr is dropped. Nothing here knows what the lines mean.
//!
//! Failure: `start` returns the OS error text; `next` answers `.gone` when the child closed its
//! output or died and `.timeout` when the deadline passed with no whole line.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// The longest line either side may write.
pub const LINE_MAX = 64 << 10;

/// The longest a write waits for a child that does not read its input.
const SEND_MS = 2_000;

/// What `next` found.
pub const Line = union(enum) {
    /// One whole line without its newline; valid until the next call of `next` or `send`.
    line: []const u8,
    timeout,
    gone,
    too_long,
};

pub const Worker = struct {
    child: ?std.process.Child = null,
    /// Bytes read and not yet consumed: `buf[start..len]`.
    buf: []u8 = &.{},
    start: usize = 0,
    len: usize = 0,

    /// Starts `argv` in `cwd` with exactly `env`. The error is the OS's text.
    pub fn open(
        w: *Worker,
        gpa: Allocator,
        io: Io,
        argv: []const []const u8,
        cwd: []const u8,
        env: *const std.process.Environ.Map,
    ) Allocator.Error!?[]const u8 {
        assert(w.child == null);
        assert(argv.len > 0);
        if (w.buf.len == 0) w.buf = try gpa.alloc(u8, LINE_MAX + 4096);
        w.start = 0;
        w.len = 0;
        w.child = std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = cwd },
            .environ_map = env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
            .pgid = 0, // `stop` reaches what it started (a simulator, a checker)
        }) catch |e| return @errorName(e);
        return null;
    }

    /// Whether a child runs.
    pub fn alive(w: *const Worker) bool {
        return w.child != null;
    }

    /// Writes `text` and a newline; false when the child is gone or takes none of it for
    /// `SEND_MS` (it is then stopped): a full pipe must never hold the caller.
    pub fn send(w: *Worker, io: Io, text: []const u8) bool {
        const c = w.child orelse return false;
        assert(text.len <= LINE_MAX);
        assert(std.mem.indexOfScalar(u8, text, '\n') == null);
        const in = c.stdin orelse return false;
        const t0 = Io.Timestamp.now(io, .awake);
        if (!writeBy(io, in, text, t0)) return w.fail(io);
        return writeBy(io, in, "\n", t0) or w.fail(io);
    }

    /// Writes `text` in pieces a pipe with room takes at once (`PIPE_BUF`, 4 KiB at least
    /// everywhere), waiting for room until `SEND_MS` after `t0`.
    fn writeBy(io: Io, f: Io.File, text: []const u8, t0: Io.Timestamp) bool {
        var at: usize = 0;
        while (at < text.len) {
            const ms = t0.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
            const left: i32 = @intCast(std.math.clamp(SEND_MS - ms, 0, SEND_MS));
            var fds = [_]std.posix.pollfd{.{ .fd = f.handle, .events = std.posix.POLL.OUT, .revents = 0 }};
            const ready = std.posix.poll(&fds, left) catch return false;
            if (ready == 0) return false;
            const n = @min(text.len - at, 512);
            f.writeStreamingAll(io, text[at..][0..n]) catch return false;
            at += n;
        }
        return true;
    }

    /// The next whole line, waiting at most `timeout_ms`.
    pub fn next(w: *Worker, io: Io, timeout_ms: u32) Line {
        assert(w.buf.len > LINE_MAX);
        const c = w.child orelse return .gone;
        const fd = (c.stdout orelse return .gone).handle;
        const t0 = Io.Timestamp.now(io, .awake);
        // Bounded: each pass reads bytes or returns; ends on a line, an over-long line, the
        // deadline or the stream's end.
        while (true) {
            if (w.take()) |line| return .{ .line = line };
            if (w.len - w.start > LINE_MAX) {
                w.stop(io);
                return .too_long;
            }
            const ms = t0.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
            const left: u64 = timeout_ms -| @as(u64, @intCast(@max(0, ms)));
            switch (w.fill(fd, left)) {
                .more => {},
                .timeout => return .timeout,
                .gone => {
                    w.stop(io);
                    return .gone;
                },
            }
        }
    }

    /// The first whole line of the unread bytes, consumed; null when there is none yet.
    fn take(w: *Worker) ?[]const u8 {
        const have = w.buf[w.start..w.len];
        const i = std.mem.indexOfScalar(u8, have, '\n') orelse return null;
        w.start = w.start + i + 1;
        return have[0..i];
    }

    /// Waits up to `left_ms` for bytes and reads them behind the unread ones.
    fn fill(w: *Worker, fd: std.posix.fd_t, left_ms: u64) enum { more, timeout, gone } {
        if (w.start > 0) { // compact: the unread tail moves to the front
            const unread = w.len - w.start;
            std.mem.copyForwards(u8, w.buf, w.buf[w.start..w.len]);
            w.start = 0;
            w.len = unread;
        }
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, @intCast(@min(left_ms, std.math.maxInt(i32)))) catch
            return .gone;
        if (ready == 0) return .timeout;
        const n = std.posix.read(fd, w.buf[w.len..]) catch return .gone;
        if (n == 0) return .gone;
        w.len = w.len + n;
        return .more;
    }

    /// Kills the child and its process group (idempotent); unread bytes are dropped.
    pub fn stop(w: *Worker, io: Io) void {
        var c = w.child orelse return;
        // SIGKILL first: a child that ignores `kill`'s SIGTERM would hold its wait forever.
        // tidy: allow(swallowed-error) a group that is gone has nothing left to kill
        std.posix.kill(-c.id.?, .KILL) catch {};
        c.kill(io);
        w.child = null;
        w.start = 0;
        w.len = 0;
    }

    /// Stops the child and frees the buffer.
    pub fn deinit(w: *Worker, gpa: Allocator, io: Io) void {
        w.stop(io);
        gpa.free(w.buf);
        w.* = .{};
    }

    fn fail(w: *Worker, io: Io) bool {
        w.stop(io);
        return false;
    }
};
