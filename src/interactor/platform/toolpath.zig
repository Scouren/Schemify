//! Programs the store installed (an index entry's, or one a package's `programs.records` offers):
//! `<data>/tools/<name>-<version>/` holds the unpacked archive and a `STATE` file written last,
//! which names the folder its programs are in. `apply` puts each such folder first on `PATH` of
//! the lent `Context.environ`, the one place every program lookup reads: the simulator runner (its
//! spawn env is cloned from it), the plugin host's child env, the "found" probes. Called at
//! start and after each install or removal.
//!
//! Memory: texts in the caller's arena. Failure: a directory that cannot be read lists
//! nothing; only `error.OutOfMemory` is a Zig error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("platform.zig");
const Context = platform.Context;
const fs = platform.fs;

/// The directory of the installs inside the data directory.
pub const DIR = "tools";
/// The file an install writes last: `ok <sha256>\n`, then `bin <folder>\n` (none: `bin`). A
/// directory without it is partial.
pub const STATE = "STATE";

/// One finished install.
pub const Installed = struct {
    name: []const u8,
    version: []const u8,
    /// `<data>/tools/<name>-<version>`.
    dir: []const u8,
    /// The folder its programs are in, absolute.
    bin: []const u8,

    /// Whether it is an installed package's own (`<package>.<program>`): what such an archive
    /// holds must not take the place of `git` or `python3`, so it never joins `PATH`.
    pub fn private(t: *const Installed) bool {
        return std.mem.indexOfScalar(u8, t.name, '.') != null;
    }
};

/// `<data>/tools`; null when the environment names no data directory.
pub fn root(ctx: *const Context, a: Allocator) Allocator.Error!?[]const u8 {
    const data = (try platform.env.stdDir(ctx, a, .data)) orelse return null;
    assert(data.len > 0);
    return try std.fs.path.join(a, &.{ data, DIR });
}

/// The directory name of `name` at `version`.
pub fn dirName(a: Allocator, name: []const u8, version: []const u8) Allocator.Error![]u8 {
    assert(name.len > 0);
    assert(version.len > 0);
    return std.fmt.allocPrint(a, "{s}-{s}", .{ name, version });
}

/// The finished installs under `tools_root`, by directory name. A directory whose name has
/// no `-<version>`, or that lacks `STATE` or its folder, is not listed.
pub fn installed(
    ctx: *const Context,
    a: Allocator,
    tools_root: []const u8,
) Allocator.Error![]const Installed {
    assert(tools_root.len > 0);
    var out: std.ArrayList(Installed) = .empty;
    for (try fs.children(ctx.io, a, tools_root)) |child| {
        const dash = std.mem.lastIndexOfScalar(u8, child, '-') orelse continue;
        if (dash == 0 or dash + 1 == child.len) continue;
        const dir = try std.fs.path.join(a, &.{ tools_root, child });
        const state = switch (try fs.read(ctx.io, a, try std.fs.path.join(a, &.{ dir, STATE }))) {
            .ok => |b| b,
            .err => continue,
        };
        var lines = std.mem.splitScalar(u8, state, '\n');
        const folder = while (lines.next()) |l| {
            if (std.mem.cutPrefix(u8, l, "bin ")) |f| break f;
        } else "bin";
        const bin = if (std.mem.eql(u8, folder, "."))
            dir
        else
            try std.fs.path.join(a, &.{ dir, folder });
        if (!fs.isDir(ctx.io, bin)) continue;
        try out.append(a, .{
            .name = child[0..dash],
            .version = child[dash + 1 ..],
            .dir = dir,
            .bin = bin,
        });
    }
    assert(out.items.len <= std.math.maxInt(u32));
    return out.items;
}

/// Puts the installed programs' folders (a package's own aside) first on `ctx.environ`'s `PATH`
/// (replacing the ones an earlier call put there). Nothing installed and none put before: nothing
/// changes.
// ponytail: the old PATH text is leaked (a KB per install), never freed, so a worker that
// read it a moment ago keeps valid bytes; the slice swap itself is not atomic. Installs
// finish a few times per session; give the map a lock if that ever shows.
pub fn apply(ctx: *const Context, a: Allocator) Allocator.Error!void {
    const tools_root = (try root(ctx, a)) orelse return;
    const old = ctx.environ.get("PATH") orelse "";
    var path: std.ArrayList(u8) = .empty;
    for (try installed(ctx, a, tools_root)) |t| {
        if (!t.private()) try path.print(a, "{s}:", .{t.bin});
    }
    const fresh = path.items.len;
    var rest = std.mem.splitScalar(u8, old, ':');
    // Bounded by the PATH value: one entry per pass.
    while (rest.next()) |d| {
        const ours = std.mem.startsWith(u8, d, tools_root) and
            d.len > tools_root.len and d[tools_root.len] == '/';
        if (ours or d.len == 0) continue;
        try path.print(a, "{s}:", .{d});
    }
    if (path.items.len > 0) path.items.len -= 1; // the last ':'
    if (fresh == 0 and std.mem.eql(u8, path.items, old)) return;
    const map: *std.process.Environ.Map = @constCast(ctx.environ);
    if (map.getPtr("PATH")) |v| v.* = try map.allocator.dupe(u8, path.items) else {
        try map.put("PATH", path.items);
    }
    assert(std.mem.eql(u8, ctx.environ.get("PATH").?, path.items));
}

// tidy: allow-fn(allocation-in-loop) two candidate directories, tried in turn
/// The deck step's `PYTHONPATH`: `SCHEMIFY_SPRACK`, else the first of `<exe dir>/python` and
/// `<exe dir>/../share/schemify/python` holding `sprack/__init__.py`; none without `exe`.
pub fn pythonDir(
    ctx: *const Context,
    a: Allocator,
    exe: ?[]const u8,
) Allocator.Error![]const []const u8 {
    if (ctx.environ.get("SCHEMIFY_SPRACK")) |p| return a.dupe([]const u8, &.{p});
    const dir = std.fs.path.dirname(exe orelse return &.{}) orelse return &.{};
    for ([_][]const u8{ "python", "../share/schemify/python" }) |sub| {
        const p = try std.fs.path.join(a, &.{ dir, sub });
        const init = try std.fs.path.join(a, &.{ p, "sprack", "__init__.py" });
        if (fs.exists(ctx.io, init)) return a.dupe([]const u8, &.{p});
    }
    return &.{};
}
