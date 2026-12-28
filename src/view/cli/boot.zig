//! The user config and the organisation's policy as the headless verbs see them: the init file and
//! every file under `<root>/lua/` read from disk, run, its notifications printed as
//! `error:`/`warning:`/`note:` lines, then the policy file laid over the table.
//!
//! Reads files through `std.Io`; the config lives in the caller's `gpa`, texts in its arena.
//! Failure: a policy file that does not parse or read is the caller's exit 2; a broken init
//! file is only printed (it never stops a verb).

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../entity/config/config.zig");
const platform = @import("../../interactor/platform/platform.zig");
const cli = @import("cli.zig");

/// Loads the config `start` names, printing its notifications on `c.err`. Queued commands are the
/// editor's and are dropped.
pub fn load(c: *const cli.Cli) !config.Config {
    const a = c.a;
    var src: config.Sources = .{};
    var reqs: std.ArrayList(config.Request) = .empty;
    switch (c.start) {
        .clean => {},
        .user => {
            const env = platform.env.dirEnv(c.context());
            switch (try config.dirs.stdpath(a, .config, platform.env.os, env)) {
                .ok => |dir| {
                    const init = try join(a, dir, "init.lua");
                    src = try platform.config_files.sources(c.ctx.io, a, dir, init, null);
                },
                .err => |e| try reqs.append(a, .{ .notify = .{
                    .level = .err,
                    .text = try std.fmt.allocPrint(a, "user config: {s}", .{e}),
                } }),
            }
        },
        .file => |f| {
            const dir = std.fs.path.dirname(f) orelse "";
            src = try platform.config_files.sources(c.ctx.io, a, dir, f, f);
        },
    }
    const env: config.Env = .{
        .home = c.ctx.environ.get("HOME"),
        .userprofile = c.ctx.environ.get("USERPROFILE"),
        .build = if (c.dev) .dev else .release,
    };
    var cfg = try config.Config.load(c.ctx.gpa, c.start, &src, env, a, &reqs);
    errdefer cfg.deinit();
    try report(c.err, reqs.items);
    assert(c.start != .clean or cfg.vm == null);
    return cfg;
}

/// `Policy::system` over `cfg`: each change it makes prints `warning: <note>`. Returns the
/// refusal text (`<PATH>: <why>`) for an unreadable or bad policy file.
pub fn impose(c: *const cli.Cli, cfg: *config.Config) !?[]const u8 {
    const path = switch (builtin.os.tag) {
        .macos => config.policy.PATH_MACOS,
        .windows => config.policy.PATH_WINDOWS,
        else => config.policy.PATH_UNIX,
    };
    const a = c.a;
    const text = std.Io.Dir.cwd().readFileAlloc(c.ctx.io, path, a, .limited(1 << 20)) catch |e|
        switch (e) {
            error.FileNotFound => return null,
            error.OutOfMemory => return error.OutOfMemory,
            else => return try std.fmt.allocPrint(a, "{s}: {s}", .{ path, platform.osText(e) }),
        };
    const build: config.options.Build = if (c.dev) .dev else .release;
    const policy = switch (try config.policy.Policy.parse(a, text, build)) {
        .ok => |p| p,
        .err => |e| return try std.fmt.allocPrint(a, "{s}: {s}", .{ path, e }),
    };
    var notes: std.ArrayList([]const u8) = .empty;
    try policy.impose(a, &cfg.table, &notes);
    for (notes.items) |n| try c.err.print("warning: {s}\n", .{n});
    assert(notes.items.len <= 1 << 16);
    return null;
}

/// Prints each notification as `error: …`, `warning: …` or `note: …`.
pub fn report(err: *std.Io.Writer, reqs: []const config.Request) !void {
    assert(reqs.len <= 1 << 16);
    for (reqs) |r| switch (r) {
        .command => {},
        .notify => |n| {
            const tag = switch (n.level) {
                .err => "error",
                .warn => "warning",
                .info => "note",
            };
            try err.print("{s}: {s}\n", .{ tag, n.text });
        },
    };
}

// ---- private ----

fn join(a: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    assert(name.len > 0);
    if (dir.len == 0) return a.dupe(u8, name);
    return std.fs.path.join(a, &.{ dir, name });
}
