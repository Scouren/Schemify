//! The environment and the clock: variables from the lent `Context.environ`, the user state
//! directory through `dirs.stdpath`, wall-clock milliseconds and the id seed.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const dirs = @import("../../entity/config/dirs.zig");
const platform = @import("platform.zig");
const Context = platform.Context;

/// The value of `name`, borrowed from the context; null when unset.
pub fn envVar(ctx: *const Context, name: []const u8) ?[]const u8 {
    assert(std.mem.indexOfScalar(u8, name, '=') == null);
    assert(name.len > 0);
    return ctx.environ.get(name);
}

/// The variables `stdpath` reads, from the context.
pub fn dirEnv(ctx: *const Context) dirs.DirEnv {
    assert(ctx.environ.count() < std.math.maxInt(u32));
    var e: dirs.DirEnv = .{};
    inline for (@typeInfo(dirs.DirEnv).@"struct".field_names) |name| {
        @field(e, name) = ctx.environ.get(name);
    }
    assert(e.SCHEMIFY_APPNAME == null or ctx.environ.get("SCHEMIFY_APPNAME") != null);
    return e;
}

/// This build's directory layout.
pub const os: dirs.Os = switch (builtin.os.tag) {
    .windows => .windows,
    else => .unix,
};

/// `stdpath(dir)` for this process (honours `SCHEMIFY_APPNAME`), in `a`; null when the environment
/// names none.
pub fn stdDir(ctx: *const Context, a: Allocator, dir: dirs.Dir) Allocator.Error!?[]const u8 {
    assert(ctx.environ.count() < std.math.maxInt(u32));
    const r = try dirs.stdpath(a, dir, os, dirEnv(ctx));
    return switch (r) {
        .ok => |p| p,
        .err => null,
    };
}

/// The user state directory (`stdpath("state")`).
pub fn stateDir(ctx: *const Context, a: Allocator) Allocator.Error!?[]const u8 {
    assert(ctx.environ.count() < std.math.maxInt(u32));
    const p = try stdDir(ctx, a, .state);
    if (p) |s| assert(s.len > 0);
    return p;
}

/// Milliseconds since the Unix epoch (0 before it).
pub fn unixMs(io: std.Io) u64 {
    const ms = std.Io.Clock.real.now(io).toMilliseconds();
    return if (ms < 0) 0 else @intCast(ms);
}

/// A seed for id generation: the clock and the process id, so two sessions editing one file
/// do not draw the same ids.
pub fn seed(io: std.Io) u64 {
    const pid: u64 = switch (builtin.os.tag) {
        .linux => @intCast(std.os.linux.getpid()),
        else => if (builtin.link_libc) @intCast(std.c.getpid()) else 0,
    };
    const s = unixMs(io) ^ (pid << 32) ^ 0x9e37_79b9_7f4a_7c15;
    return s;
}
