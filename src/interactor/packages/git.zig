//! The one git runner: `<git> -C <dir> args…` with `GIT_TERMINAL_PROMPT=0`, so a private remote
//! fails instead of asking; trimmed stdout or the error text. Every call has a deadline.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const pk = @import("packages.zig");
const platform = pk.platform;
const Res = pk.Res;

/// The longest one git call may take, seconds (a clone of a large plugin repository).
const GIT_SECS = 600;

/// What a git child produced.
const Ran = struct { ok: bool, stdout: []const u8, stderr: []const u8 };

/// Runs `<prog> [-C dir] args…`; null `dir` runs in the working directory.
fn spawn(
    ctx: *const pk.Context,
    a: Allocator,
    prog: []const u8,
    dir: ?[]const u8,
    args: []const []const u8,
) Allocator.Error!Res(Ran) {
    assert(args.len > 0);
    assert(args.len <= 12);
    assert(prog.len > 0);
    var argv: [16][]const u8 = undefined;
    var n: usize = 0;
    argv[n] = prog;
    n += 1;
    if (dir) |d| {
        argv[n] = "-C";
        argv[n + 1] = d;
        n += 2;
    }
    for (args) |x| {
        argv[n] = x;
        n += 1;
    }
    const r = exec(ctx, a, argv[0..n]) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Timeout => return .{ .err = try std.fmt.allocPrint(
            a,
            "git {s}: no answer in {d} s",
            .{ args[0], GIT_SECS },
        ) },
        else => return .{ .err = try std.fmt.allocPrint(
            a,
            "cannot run git: {s}",
            .{platform.osText(e)},
        ) },
    };
    const ok = r.term == .exited and r.term.exited == 0;
    assert(n <= argv.len);
    return .{ .ok = .{ .ok = ok, .stdout = r.stdout, .stderr = r.stderr } };
}

/// `<prog> -C <dir> args…`: the trimmed stdout, or `git <sub>: <stderr>`.
pub fn run(
    ctx: *const pk.Context,
    a: Allocator,
    prog: []const u8,
    dir: []const u8,
    args: []const []const u8,
) Allocator.Error!Res([]const u8) {
    assert(dir.len > 0);
    assert(args.len > 0);
    const r = switch (try spawn(ctx, a, prog, dir, args)) {
        .ok => |r| r,
        .err => |e| return .{ .err = e },
    };
    if (!r.ok) {
        const why = std.mem.trim(u8, r.stderr, &std.ascii.whitespace);
        return .{ .err = try std.fmt.allocPrint(a, "git {s}: {s}", .{ args[0], why }) };
    }
    return .{ .ok = std.mem.trim(u8, r.stdout, &std.ascii.whitespace) };
}

/// `<prog> ls-remote -- <url>`: its raw stdout, or the first stderr line.
pub fn lsRemote(
    ctx: *const pk.Context,
    a: Allocator,
    prog: []const u8,
    url: []const u8,
) Allocator.Error!Res([]const u8) {
    assert(url.len > 0);
    assert(prog.len > 0);
    const r = switch (try spawn(ctx, a, prog, null, &.{ "ls-remote", "--", url })) {
        .ok => |r| r,
        .err => |e| return .{ .err = e },
    };
    if (!r.ok) {
        var it = std.mem.splitScalar(u8, r.stderr, '\n');
        const first = std.mem.trimEnd(u8, it.first(), "\r");
        return .{ .err = if (r.stderr.len == 0) "git ls-remote failed" else first };
    }
    return .{ .ok = r.stdout };
}

/// The commit `rev` names in `dir` after a fetch (`origin/<rev>`, then `<rev>`), or the
/// remote's default branch (`origin/HEAD`) when null.
pub fn newest(
    ctx: *const pk.Context,
    a: Allocator,
    prog: []const u8,
    dir: []const u8,
    rev: ?[]const u8,
) Allocator.Error!Res([]const u8) {
    assert(dir.len > 0);
    var c: [2][]const u8 = undefined;
    var n: usize = 1;
    if (rev) |r| {
        c[0] = try std.fmt.allocPrint(a, "origin/{s}^{{commit}}", .{r});
        c[1] = try std.fmt.allocPrint(a, "{s}^{{commit}}", .{r});
        n = 2;
    } else c[0] = "origin/HEAD^{commit}";
    for (c[0..n]) |spec| switch (try run(ctx, a, prog, dir, &.{
        "rev-parse", "--verify", "--quiet", spec,
    })) {
        .ok => |commit| return .{ .ok = commit },
        .err => {},
    };
    assert(n >= 1);
    return .{ .err = try std.fmt.allocPrint(a, "no revision `{s}`", .{rev orelse "HEAD"}) };
}

/// Runs git (`argv[0]`, then its arguments) as is: the trimmed stdout, or the trimmed stderr
/// (`cannot run git: …` when it cannot start or times out).
pub fn output(
    ctx: *const pk.Context,
    a: Allocator,
    argv: []const []const u8,
) Allocator.Error!Res([]const u8) {
    assert(argv.len > 1);
    const r = exec(ctx, a, argv) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{
            .err = try std.fmt.allocPrint(a, "cannot run git: {s}", .{platform.osText(e)}),
        },
    };
    const ws = &std.ascii.whitespace;
    if (r.term == .exited and r.term.exited == 0) return .{ .ok = std.mem.trim(u8, r.stdout, ws) };
    return .{ .err = std.mem.trim(u8, r.stderr, ws) };
}

// ---- private ----

/// Runs `argv` with `GIT_TERMINAL_PROMPT=0` and the `GIT_SECS` deadline; the error passes through.
fn exec(
    ctx: *const pk.Context,
    a: Allocator,
    argv: []const []const u8,
) std.process.RunError!std.process.RunResult {
    var env = try ctx.environ.clone(a);
    try env.put("GIT_TERMINAL_PROMPT", "0");
    const deadline = Io.Clock.Timestamp.fromNow(ctx.io, .{
        .raw = .fromSeconds(GIT_SECS),
        .clock = .awake,
    });
    const r = try std.process.run(a, ctx.io, .{
        .argv = argv,
        .environ_map = &env,
        .timeout = .{ .deadline = deadline },
    });
    assert(std.mem.eql(u8, env.get("GIT_TERMINAL_PROMPT").?, "0"));
    return r;
}
