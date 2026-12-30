//! Probes for the private store: what a git repository, a package file or a folder would install
//! (name, version, requested grants and their reasons, a pinned spec) without installing it. A git
//! probe clones into a scratch `<pack>/.probe-<pid>-<n>` that is always removed.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const pk = @import("packages.zig");
const platform = pk.platform;
const git = pk.git;
const file = pk.file;
const PackSpec = pk.PackSpec;
const Source = pk.Source;
const Res = pk.Res;

/// What a probe found: the pinned spec (grant = requested), the version shown, and one
/// reason per requested grant.
pub const Probe = struct {
    spec: PackSpec,
    version: []const u8,
    reasons: []const [2][]const u8,

    /// The grants the package requests.
    pub fn requested(p: *const Probe) []const []const u8 {
        assert(p.spec.name.len > 0);
        assert(p.version.len > 0);
        return p.spec.grant;
    }
};

/// The scratch-clone counter; names are unique within the process.
var probes: std.atomic.Value(u32) = .init(0);

fn pid() u32 {
    comptime assert(@sizeOf(u32) == 4);
    if (@import("builtin").os.tag == .linux) return @intCast(std.os.linux.getpid());
    return 0;
}

/// Clones `url` (checked out at `rev`, else its default branch) into a scratch directory,
/// runs `read(dir, commit)` on it, and removes it.
pub fn inClone(
    ctx: *const pk.Context,
    a: Allocator,
    url: []const u8,
    rev: ?[]const u8,
    paths: *const pk.Paths,
    reader: anytype,
) Allocator.Error!Res(@TypeOf(reader).T) {
    assert(paths.pack.len > 0);
    assert(url.len > 0);
    assert(paths.pack.len > 0);
    const n = probes.fetchAdd(1, .monotonic);
    const dir = try std.fmt.allocPrint(a, "{s}/.probe-{d}-{d}", .{ paths.pack, pid(), n });
    const cwd = std.Io.Dir.cwd();
    // tidy: allow(swallowed-error) a stale scratch directory may not exist
    cwd.deleteTree(ctx.io, dir) catch {};
    defer cwd.deleteTree(ctx.io, dir) catch {};
    cwd.createDirPath(ctx.io, paths.pack) catch |e| return .{ .err = platform.osText(e) };
    switch (try git.run(ctx, a, paths.git, paths.pack, &.{ "clone", "--quiet", "--", url, dir })) {
        .ok => {},
        .err => |e| return .{
            .err = try std.fmt.allocPrint(a, "cannot reach {s}: {s}", .{ url, e }),
        },
    }
    if (rev) |r| {
        const commit = switch (try git.newest(ctx, a, paths.git, dir, r)) {
            .ok => |x| x,
            .err => return .{ .err = try std.fmt.allocPrint(
                a,
                "{s}: no tag, branch or commit `{s}`",
                .{ url, r },
            ) },
        };
        switch (try git.run(
            ctx,
            a,
            paths.git,
            dir,
            &.{ "checkout", "--quiet", "--detach", commit },
        )) {
            .ok => {},
            .err => |e| return .{ .err = e },
        }
    }
    const commit = switch (try git.run(ctx, a, paths.git, dir, &.{ "rev-parse", "HEAD" })) {
        .ok => |c| c,
        .err => |e| return .{ .err = e },
    };
    assert(commit.len > 0);
    return reader.read(ctx, a, dir, commit);
}

const GitReader = struct {
    pub const T = Probe;
    url: []const u8,
    git: []const u8,

    pub fn read(
        r: GitReader,
        ctx: *const pk.Context,
        a: Allocator,
        dir: []const u8,
        commit: []const u8,
    ) Allocator.Error!Res(Probe) {
        assert(dir.len > 0);
        assert(commit.len == 40);
        const tag = try git.run(
            ctx,
            a,
            r.git,
            dir,
            &.{ "describe", "--tags", "--exact-match", "HEAD" },
        );
        var p = switch (try probeDir(ctx, a, dir)) {
            .ok => |p| p,
            .err => |e| return .{ .err = e },
        };
        p.spec.source = .{ .git = .{ .url = r.url, .rev = try a.dupe(u8, commit) } };
        p.version = if (tag == .ok) tag.ok else pk.short(commit);
        return .{ .ok = p };
    }
};

/// A git repository at `rev`: the spec is pinned to the full commit; the version is the
/// exact tag, else the commit's first 12 digits.
pub fn probeGit(
    ctx: *const pk.Context,
    a: Allocator,
    url: []const u8,
    rev: ?[]const u8,
    paths: *const pk.Paths,
) Allocator.Error!Res(Probe) {
    assert(url.len > 0);
    return inClone(ctx, a, url, rev, paths, GitReader{ .url = url, .git = paths.git });
}

/// A package file: the spec becomes `file{absolute path, sha256}`.
pub fn probeFile(
    ctx: *const pk.Context,
    a: Allocator,
    path: []const u8,
    cwd_abs: []const u8,
) Allocator.Error!Res(Probe) {
    assert(cwd_abs.len > 0);
    assert(path.len > 0);
    const bytes = switch (try platform.fs.read(ctx.io, a, path)) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    };
    const pkg = switch (try file.open(a, bytes)) {
        .ok => |p| p,
        .err => |e| {
            const name = std.fs.path.basename(path);
            return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ name, e }) };
        },
    };
    const sha = try a.dupe(u8, &pk.sha256Hex(bytes));
    const abs = try platform.paths.absolute(a, cwd_abs, path);
    return .{ .ok = .{
        .reasons = try withReasons(a, pkg.requested, pkg.reasons),
        .spec = .{
            .name = pkg.name,
            .source = .{ .file = .{ .path = abs, .sha256 = sha } },
            .grant = pkg.requested,
        },
        .version = pkg.version,
    } };
}

/// A plugin folder: version from its CHANGELOG (else `-`), reasons from its listing.
pub fn probeDir(ctx: *const pk.Context, a: Allocator, dir: []const u8) Allocator.Error!Res(Probe) {
    assert(dir.len > 0);
    const m = switch (try pk.manifest(ctx, a, dir)) {
        .ok => |m| m,
        .err => |e| return .{ .err = e },
    };
    if (m.theme != null) return .{
        .err = try std.fmt.allocPrint(
            a,
            "{s}: a theme installs from the store's Themes tab",
            .{m.name},
        ),
    };
    const listing = switch (try platform.fs.read(
        ctx.io,
        a,
        try std.fs.path.join(a, &.{ dir, file.LISTING }),
    )) {
        .ok => |b| b,
        .err => "",
    };
    const changelog = try platform.fs.read(
        ctx.io,
        a,
        try std.fs.path.join(a, &.{ dir, file.CHANGELOG }),
    );
    const v = if (changelog == .ok) file.version(changelog.ok) else null;
    const version = if (v) |x| try std.fmt.allocPrint(a, "{f}", .{x}) else "-";
    assert(version.len > 0);
    return .{ .ok = .{
        .reasons = try withReasons(a, m.requested, try file.reasons(a, listing)),
        .spec = .{ .name = m.name, .source = .{ .path = dir }, .grant = m.requested },
        .version = version,
    } };
}

fn withReasons(
    a: Allocator,
    requested: []const []const u8,
    listed: []const [2][]const u8,
) Allocator.Error![]const [2][]const u8 {
    const out = try a.alloc([2][]const u8, requested.len);
    for (requested, out) |g, *o| {
        o.* = .{ g, "Requested by the plugin" };
        for (listed) |l| if (std.mem.eql(u8, l[0], g)) {
            o.*[1] = l[1];
            break;
        };
    }
    assert(out.len == requested.len);
    return out;
}
