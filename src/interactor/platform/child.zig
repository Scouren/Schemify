//! A pollable, killable child with a deadline. Started with stdin empty (or a file) and
//! stdout/stderr to files the caller opened (no pipes, so nothing has to drain it), polled without
//! blocking, killed past its deadline, killed and reaped on `deinit`. `process.spawn` is the
//! run-to-completion form over pipes.
//!
//! POSIX only: std has no non-blocking wait, so `poll` calls `waitpid(WNOHANG)`.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const linux = std.os.linux;
const process = @import("process.zig");

comptime {
    assert(builtin.os.tag == .linux); // ponytail: waitpid via std.os.linux; macOS/Windows later
}

/// A deadline never exceeds this: a year, which is none.
const TIMEOUT_MAX_MS: u64 = 366 * 24 * 3600 * 1000;

/// How a child ended: `exited` code or `signal` number.
pub const Status = union(enum) {
    exited: u8,
    signal: u8,

    /// True for exit code 0.
    pub fn success(s: Status) bool {
        assert(s != .signal or s.signal > 0);
        assert(s != .exited or s.exited <= 255);
        return s == .exited and s.exited == 0;
    }

    /// Rust's `ExitStatus` Display: `exit status: 3`, `signal: 9 (SIGKILL)`.
    pub fn format(s: Status, w: *Io.Writer) Io.Writer.Error!void {
        assert(s != .signal or s.signal > 0);
        assert(s != .exited or s.exited <= 255);
        switch (s) {
            .exited => |c| try w.print("exit status: {d}", .{c}),
            .signal => |g| try w.print("signal: {d} ({s})", .{ g, sigName(g) }),
        }
    }
};

fn sigName(g: u8) []const u8 {
    assert(g < 128);
    const names = [_][]const u8{
        "",        "SIGHUP",  "SIGINT",  "SIGQUIT", "SIGILL",  "SIGTRAP",
        "SIGABRT", "SIGBUS",  "SIGFPE",  "SIGKILL", "SIGUSR1", "SIGSEGV",
        "SIGUSR2", "SIGPIPE", "SIGALRM", "SIGTERM",
    };
    const out = if (g < names.len) names[g] else "?";
    assert(out.len > 0 or g == 0);
    return out;
}

/// What `poll` reports once the child is gone.
pub const Outcome = union(enum) {
    status: Status,
    /// Killed at its deadline; the timeout it had, in ms.
    timed_out: u64,
    /// `waitpid` failed (the child was killed).
    wait_failed: linux.E,
};

/// A running child. `deinit` kills and reaps it if it still runs.
pub const Child = struct {
    pid: linux.pid_t,
    started: Io.Timestamp,
    timeout_ms: u64,
    done: bool = false,
    /// Runs as its own process group; `kill` takes the whole group, and so does its own end
    /// (what it started and left behind is killed too).
    group: bool = false,

    /// What to start: `argv` in `cwd` (≤ `ARGV_MAX` words; the program looked up on `env`'s
    /// `PATH`, as Rust's `Command` does), `env` null inherits the environment, stdout/stderr
    /// to `out`/`err`, killed by `poll` once it ran longer than `timeout_ms`.
    pub const Spec = struct {
        argv: []const []const u8,
        cwd: []const u8,
        env: ?*const std.process.Environ.Map = null,
        out: Io.File,
        /// stderr's file; null: `out` too (one file offset, as a `dup`).
        err: ?Io.File = null,
        /// stdin from this file (closed here, also on failure); null: empty.
        in: ?Io.File = null,
        timeout_ms: u64,
        /// A process group of its own (`kill` then reaches what the child started).
        group: bool = false,
    };

    /// Starts `s`; `s.out`, `s.err` and `s.in` are closed here, also on failure.
    pub fn start(io: Io, s: Spec) std.process.SpawnError!Child {
        const argv = s.argv;
        const cwd = s.cwd;
        const env = s.env;
        const out = s.out;
        const err = s.err;
        const timeout_ms = s.timeout_ms;
        assert(argv.len > 0);
        assert(argv[0].len > 0);
        assert(cwd.len > 0);
        assert(timeout_ms > 0);
        assert(timeout_ms <= TIMEOUT_MAX_MS);
        defer out.close(io);
        defer if (err) |f| f.close(io);
        defer if (s.in) |f| f.close(io);
        var argv_buf: [process.ARGV_MAX][]const u8 = undefined;
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const search = if (env) |m| m.get("PATH") else null;
        const words = process.withProgram(io, &argv_buf, &path_buf, argv, search);
        const child = try std.process.spawn(io, .{
            .argv = words,
            .cwd = .{ .path = cwd },
            .environ_map = env,
            .stdin = if (s.in) |f| .{ .file = f } else .ignore,
            .stdout = .{ .file = out },
            .stderr = .{ .file = err orelse out },
            .pgid = if (s.group) 0 else null,
        });
        const c: Child = .{
            .pid = child.id.?,
            .started = Io.Timestamp.now(io, .awake),
            .timeout_ms = timeout_ms,
            .group = s.group,
        };
        assert(c.pid > 0);
        return c;
    }

    /// Milliseconds since `start`.
    pub fn elapsedMs(c: *const Child, io: Io) u64 {
        assert(c.pid > 0);
        const ms = c.started.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
        assert(ms > std.math.minInt(i64));
        return @intCast(@max(0, ms));
    }

    /// Polls without blocking: the outcome once the child is gone (past its deadline it is
    /// killed first), null while it runs within its time.
    pub fn poll(c: *Child, io: Io) ?Outcome {
        assert(!c.done);
        assert(c.pid > 0);
        var raw_status: i32 = 0;
        const rc = linux.waitpid(c.pid, &raw_status, linux.W.NOHANG);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => return null,
            else => |e| {
                c.kill();
                return .{ .wait_failed = e };
            },
        }
        if (rc == 0) {
            if (c.elapsedMs(io) <= c.timeout_ms) return null;
            c.kill();
            return .{ .timed_out = c.timeout_ms };
        }
        c.done = true;
        assert(@as(linux.pid_t, @intCast(rc)) == c.pid);
        if (c.group) _ = linux.kill(-c.pid, .KILL);
        const status: u32 = @bitCast(raw_status);
        const code = linux.W.EXITSTATUS(status);
        if (linux.W.IFEXITED(status)) return .{ .status = .{ .exited = code } };
        return .{ .status = .{ .signal = @intCast(status & 0x7f) } };
    }

    /// Kills (SIGKILL) and reaps the child if it still runs; its group too when it has one.
    pub fn kill(c: *Child) void {
        assert(c.pid > 0);
        if (c.done) return;
        _ = linux.kill(if (c.group) -c.pid else c.pid, .KILL);
        var status: i32 = 0;
        // Bounded: SIGKILL cannot be caught; one wait reaps it (EINTR retries).
        for (0..1000) |_| if (linux.errno(linux.waitpid(c.pid, &status, 0)) != .INTR) break;
        c.done = true;
        assert(c.done);
    }

    /// Same as `kill`.
    pub fn deinit(c: *Child) void {
        assert(c.pid > 0);
        c.kill();
        assert(c.done);
    }
};
