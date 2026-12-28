//! Child processes: one program with three pipes, stdin fed by a lent task while stdout and stderr
//! drain together (no deadlock on a child that writes before it has read everything), output =
//! stdout then stderr. Status: the exit code, −1 for a signal or a wait failure, −`E_GONE` when the
//! program cannot start (output `"{argv0}: {os text}"`).
//!
//! `Spawned` runs `spawn` on a lent `Io.concurrent` task; `tryFinish` polls it without blocking.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("platform.zig");
const Context = platform.Context;

/// What a child produced: its status and stdout followed by stderr (owned by `ctx.gpa`).
pub const Output = struct {
    status: i32,
    bytes: []u8,

    pub fn deinit(o: *Output, gpa: Allocator) void {
        assert(o.status >= -platform.E_GONE);
        assert(o.bytes.len < std.math.maxInt(usize));
        gpa.free(o.bytes);
        o.* = undefined;
    }
};

/// Arguments `spawn`, `spawnStart` and `child.Child` take at most.
pub const ARGV_MAX = 64;

/// `name` found on `search` (a `PATH` value) as an executable file, written into `buf`;
/// `name` itself when it has a `/`, `search` is null, or no directory holds it. Rust's
/// `Command` looks the program up on the child's `PATH`; Zig's spawn uses the parent's.
pub fn onPath(
    io: Io,
    buf: *[std.Io.Dir.max_path_bytes]u8,
    name: []const u8,
    search: ?[]const u8,
) []const u8 {
    assert(name.len > 0);
    if (std.mem.indexOfScalar(u8, name, '/') != null) return name;
    var dirs = std.mem.splitScalar(u8, search orelse return name, ':');
    // Bounded by the PATH value: one directory per pass.
    while (dirs.next()) |d| {
        if (d.len == 0) continue;
        const p = std.fmt.bufPrint(buf, "{s}/{s}", .{ d, name }) catch continue;
        std.Io.Dir.cwd().access(io, p, .{ .execute = true }) catch continue;
        assert(p.len > name.len);
        return p;
    }
    return name;
}

/// `argv` with its program looked up on `search` (`onPath`), in `out`.
pub fn withProgram(
    io: Io,
    out: *[ARGV_MAX][]const u8,
    buf: *[std.Io.Dir.max_path_bytes]u8,
    argv: []const []const u8,
    search: ?[]const u8,
) []const []const u8 {
    assert(argv.len > 0);
    assert(argv.len <= ARGV_MAX);
    @memcpy(out[0..argv.len], argv);
    out[0] = onPath(io, buf, argv[0], search);
    return out[0..argv.len];
}

/// Runs `argv` (at most `ARGV_MAX` words; its program looked up on the `PATH` of `env` when
/// `env` sets one) in `cwd` with `stdin`, and `env` pairs set over the inherited environment,
/// waiting for it to exit.
pub fn spawn(
    ctx: *const Context,
    cwd: []const u8,
    argv: []const []const u8,
    stdin: []const u8,
    env: []const [2][]const u8,
) Allocator.Error!Output {
    return spawnIn(ctx, cwd, argv, stdin, env, null);
}

/// `spawn` with `whole` as the child's whole environment (nothing inherited), when given.
fn spawnIn(
    ctx: *const Context,
    cwd: []const u8,
    argv: []const []const u8,
    stdin: []const u8,
    env: []const [2][]const u8,
    whole: ?*const std.process.Environ.Map,
) Allocator.Error!Output {
    assert(argv.len > 0);
    assert(argv[0].len > 0);
    assert(whole == null or env.len == 0);
    const io = ctx.io;
    var map: ?std.process.Environ.Map = null;
    defer if (map) |*m| m.deinit();
    if (env.len > 0) {
        map = try ctx.environ.clone(ctx.gpa);
        for (env) |kv| try map.?.put(kv[0], kv[1]);
    }
    var search: ?[]const u8 = null;
    for (env) |kv| if (std.mem.eql(u8, kv[0], "PATH")) {
        search = kv[1];
    };
    var argv_buf: [ARGV_MAX][]const u8 = undefined;
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const words = withProgram(io, &argv_buf, &path_buf, argv, search);
    var child = std.process.spawn(io, .{
        .argv = words,
        .cwd = .{ .path = cwd },
        .environ_map = if (map) |*m| m else whole,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |e| return gone(ctx.gpa, argv[0], e);
    const pipe = child.stdin.?;
    child.stdin = null;
    var feeder = io.concurrent(
        feed,
        .{ io, pipe, stdin },
    ) catch io.async(feed, .{ io, pipe, stdin });
    const drained = drain(ctx.gpa, io, &child);
    feeder.await(io);
    const bytes = drained catch |e| switch (e) {
        error.OutOfMemory => {
            child.kill(io);
            return error.OutOfMemory;
        },
        else => {
            child.kill(io);
            return .{ .status = -1, .bytes = try ctx.gpa.dupe(u8, @errorName(e)) };
        },
    };
    const term = child.wait(io) catch return .{ .status = -1, .bytes = bytes };
    const status: i32 = switch (term) {
        .exited => |c| c,
        else => -1,
    };
    assert(status >= -1);
    return .{ .status = status, .bytes = bytes };
}

fn gone(gpa: Allocator, argv0: []const u8, e: anyerror) Allocator.Error!Output {
    assert(argv0.len > 0);
    const text = try std.fmt.allocPrint(gpa, "{s}: {s}", .{ argv0, platform.osText(e) });
    assert(text.len > argv0.len);
    return .{ .status = -platform.E_GONE, .bytes = text };
}

/// Writes all of `bytes` to the child's stdin and closes it; a child that exits without
/// reading is not an error.
fn feed(io: Io, pipe: Io.File, bytes: []const u8) void {
    assert(bytes.len < std.math.maxInt(usize));
    defer pipe.close(io);
    // tidy: allow(swallowed-error) a child that exits without reading its input is no error
    pipe.writeStreamingAll(io, bytes) catch {};
}

/// Reads stdout and stderr to their ends together: stdout ++ stderr in `gpa`.
fn drain(gpa: Allocator, io: Io, child: *std.process.Child) ![]u8 {
    assert(child.stdout != null);
    assert(child.stderr != null);
    var buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(gpa, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();
    // Bounded by the child's output: each pass reads more or ends.
    while (mr.fill(64, .none)) |_| {} else |e| switch (e) {
        error.EndOfStream => {},
        else => |x| return x,
    }
    try mr.checkAnyError();
    const out = try mr.toOwnedSlice(0);
    defer gpa.free(out);
    const err = try mr.toOwnedSlice(1);
    defer gpa.free(err);
    const both = try std.mem.concat(gpa, u8, &.{ out, err });
    assert(both.len == out.len + err.len);
    return both;
}

/// A child started by `spawnStart`; poll it with `tryFinish`, then `deinit`.
pub const Spawned = struct {
    task: Io.Future(Allocator.Error!Output),
    state: *State,

    const State = struct {
        ctx: Context,
        cwd: []u8,
        argv: [][]u8,
        stdin: []u8,
        /// The child's whole environment; null: the app's.
        env: ?std.process.Environ.Map = null,
        done: std.atomic.Value(bool) = .init(false),
    };

    /// The child's output once it exited (owned by the caller, `ctx.gpa`); null while it runs
    /// and after the result was taken.
    pub fn tryFinish(s: *Spawned) Allocator.Error!?Output {
        assert(s.state.argv.len > 0);
        if (s.task.any_future == null) return null;
        if (!s.state.done.load(.acquire)) return null;
        const out = try s.task.await(s.state.ctx.io);
        assert(out.status >= -platform.E_GONE);
        return out;
    }

    /// Waits for a child still running, drops a result not taken, frees the request.
    pub fn deinit(s: *Spawned) void {
        assert(s.state.argv.len > 0);
        assert(s.state.argv.len <= ARGV_MAX);
        const st = s.state;
        const gpa = st.ctx.gpa;
        if (s.task.any_future != null) {
            var out = s.task.await(st.ctx.io) catch null;
            if (out) |*o| o.deinit(gpa);
        }
        for (st.argv) |a| gpa.free(a);
        gpa.free(st.argv);
        gpa.free(st.cwd);
        gpa.free(st.stdin);
        if (st.env) |*m| m.deinit();
        gpa.destroy(st);
        s.* = undefined;
    }
};

fn runState(st: *Spawned.State) Allocator.Error!Output {
    assert(st.argv[0].len > 0);
    defer st.done.store(true, .release);
    var argv_buf: [ARGV_MAX][]const u8 = undefined;
    assert(st.argv.len <= argv_buf.len);
    for (st.argv, 0..) |a, i| argv_buf[i] = a;
    const whole = if (st.env) |*m| m else null;
    return spawnIn(&st.ctx, st.cwd, argv_buf[0..st.argv.len], st.stdin, &.{}, whole);
}

/// Starts `spawn` without waiting, on a lent concurrent task (at most `ARGV_MAX` arguments).
/// `env`, when given, is the child's whole environment; it is taken once this succeeds.
pub fn spawnStart(
    ctx: *const Context,
    cwd: []const u8,
    argv: []const []const u8,
    stdin: []const u8,
    env: ?std.process.Environ.Map,
) (Allocator.Error || Io.ConcurrentError)!Spawned {
    assert(argv.len > 0);
    assert(argv.len <= ARGV_MAX);
    assert(argv[0].len > 0);
    const gpa = ctx.gpa;
    const st = try gpa.create(Spawned.State);
    errdefer gpa.destroy(st);
    const copy = try gpa.alloc([]u8, argv.len);
    for (argv, 0..) |a, i| copy[i] = try gpa.dupe(u8, a);
    st.* = .{
        .ctx = ctx.*,
        .cwd = try gpa.dupe(u8, cwd),
        .argv = copy,
        .stdin = try gpa.dupe(u8, stdin),
        .env = env,
    };
    const task = try ctx.io.concurrent(runState, .{st});
    return .{ .task = task, .state = st };
}
