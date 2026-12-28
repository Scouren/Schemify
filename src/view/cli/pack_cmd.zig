//! `pack sync|update|restore|clean|status|list` and `pack mirror <index-url> <out-dir> <base-url>`:
//! the user packages of init.lua through `packages`, and an air-gapped copy of the store index
//! through `store_ops.mirror`. Texts in the command's arena.

const std = @import("std");
const assert = std.debug.assert;
const config = @import("../../entity/config/config.zig");
const packages = @import("../../interactor/packages/packages.zig");
const platform = @import("../../interactor/platform/platform.zig");
const signed = @import("../../entity/signed/signed.zig");
const store = @import("../../entity/store/store.zig");
const store_ops = @import("../../interactor/store/store_ops.zig");
const cli = @import("cli.zig");
const usage = @import("usage.zig");

const Cli = cli.Cli;

/// `pack <word>`: the report lines on stdout; exit 1 when a package failed.
pub fn pack(c: *const Cli, cfg: *const config.Config, words: []const []const u8) !u8 {
    const t = &cfg.table;
    const paths = try userPaths(c, cfg);
    const ctx = c.context();
    const code = try packages.commands.main(ctx, c.a, t.packs.items, paths, words, c.out, c.err);
    assert(code <= cli.USAGE_ERROR);
    return code;
}

/// `pack mirror`: the policy lines on stdout, the summary on stderr; exit 1 when the index
/// does not verify or an asset fails its check.
pub fn mirror(c: *const Cli, cfg: *const config.Config, words: []const []const u8) !u8 {
    if (words.len != 3) {
        try c.err.writeAll(usage.MIRROR);
        return cli.USAGE_ERROR;
    }
    const base = words[2];
    if (!std.mem.startsWith(u8, base, "https://") and !std.mem.startsWith(u8, base, "file://")) {
        try c.err.writeAll("pack mirror: <base-url> is the https:// or file:// URL that " ++
            "reaches <out-dir>\n");
        return cli.USAGE_ERROR;
    }
    var keys: std.ArrayList(store.Key) = .empty;
    try keys.appendSlice(c.a, store.KEYS);
    if (c.dev) if (c.ctx.environ.get("SCHEMIFY_STORE_TEST_KEY")) |hex| {
        if (signed.unhex(32, hex)) |public| try keys.append(c.a, .{ .id = 1, .public = public });
    };
    const now: i64 = @intCast(platform.env.unixMs(c.ctx.io) / 1000);
    const m = switch (try store_ops.mirror(c.context(), c.a, .{
        .git = git(c, cfg),
        .index_url = words[0],
        .keys = keys.items,
        .out = words[1],
        .base = base,
        .now = now,
    })) {
        .ok => |m| m,
        .err => |e| {
            try c.err.print("pack mirror: {s}\n", .{e});
            return cli.DESIGN_ERROR;
        },
    };
    try c.err.print("pack mirror: {d} files into {s}; the index is good through {s}: mirror " ++
        "again before then\n", .{ m.files, words[1], &m.expires });
    for (m.policy) |line| try c.out.print("{s}\n", .{line});
    assert(m.policy.len > 0); // the store_index line at least
    return cli.OK;
}

/// The program that fetches `git` packages: the config's row, else `git` on `PATH`.
pub fn git(c: *const Cli, cfg: *const config.Config) []const u8 {
    const probe: PathProbe = .{ .c = c };
    const g = config.programs.here(&cfg.table, .git, probe);
    assert(g.len > 0);
    return g;
}

/// `Paths::of`: the user config root, the data directory and git.
pub fn userPaths(c: *const Cli, cfg: *const config.Config) !packages.Res(packages.Paths) {
    const env = platform.env.dirEnv(c.context());
    const data = switch (try config.dirs.stdpath(c.a, .data, platform.env.os, env)) {
        .ok => |d| d,
        .err => |e| return .{ .err = e },
    };
    return packages.Paths.user(c.a, cfg.root, data, git(c, cfg));
}

/// `config.programs.onPath`'s probe over this process's `PATH`.
const PathProbe = struct {
    c: *const Cli,

    pub fn found(p: PathProbe, name: []const u8) bool {
        assert(name.len > 0);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const hit = platform.process.onPath(p.c.ctx.io, &buf, name, p.c.ctx.environ.get("PATH"));
        return hit.ptr != name.ptr;
    }
};
