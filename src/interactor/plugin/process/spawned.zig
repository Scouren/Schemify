//! What a program a wasm module starts (`spawn`) runs inside: the sandbox and the environment of
//! a warm child (`child.zig`), from the module's own grants. It runs in the project; it writes
//! the project only with `write_project`, and otherwise only a directory of the plugin's own
//! under the app's state, which nothing in the project can replace.
//!
//! Two things a version-control program needs and no grant names:
//!   - its own settings: `OWN` lists that program's files under HOME. `read:HOME` would hand the
//!     plugin everything there, keys included.
//!   - its repository's metadata, when it is above the project or elsewhere (a git worktree or
//!     submodule): read only, and only with `read_project`. A `.git` file is project content, so
//!     where it points is believed only when that place points back (`gitdir`).
//!
//! ponytail: no OS sandbox on macOS, Windows and old kernels: there the program runs unconfined,
//! with the same environment, as warm children do. Inside the project a program with
//! `write_project` may write `.git/hooks` or `.git/config`, which the person's own git obeys
//! later; Landlock cannot leave a directory out of one it allows.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const child = @import("child.zig");

/// A program, its own files under HOME, and whether it reads a repository's metadata.
const Own = struct { program: []const u8, files: []const []const u8, repo: bool = true };

/// ponytail: a file these name in turn (`[include] path`) is not readable, and git then refuses
/// to start; list the includes when someone has one.
const GIT: []const []const u8 = &.{
    ".gitconfig", ".config/git/config", ".config/git/ignore", ".config/git/attributes",
};

const OWN = [_]Own{
    .{ .program = "git", .files = GIT },
    .{ .program = "jj", .files = [_][]const u8{ ".jjconfig.toml", ".config/jj" } ++ GIT },
    .{ .program = "hg", .files = &.{ ".hgrc", ".config/hg" } },
    .{ .program = "svn", .files = &.{".subversion"} },
    .{
        .program = "p4",
        .files = &.{ ".p4tickets", ".p4trust", ".p4enviro", ".p4config" },
        .repo = false,
    },
};

/// What every such program reads: the machine's users, names, certificates and the version-control
/// programs' system settings. No secret is readable there by an ordinary user.
const SYSTEM: []const []const u8 = &.{
    "/etc/passwd",          "/etc/group",  "/etc/nsswitch.conf", "/etc/hosts",
    "/etc/resolv.conf",     "/etc/ssl",    "/etc/pki",           "/etc/gitconfig",
    "/etc/ca-certificates", "/etc/static", "/etc/mercurial",     "/etc/subversion",
};

/// Directories above the project looked at for a repository.
const UP_MAX = 64;

/// The command to start and its whole environment (`deinit` it).
pub const Started = struct { argv: []const []const u8, env: std.process.Environ.Map };

/// Who spawns, and what.
pub const Ask = struct {
    /// The plugin's name and grants.
    name: []const u8,
    grants: []const []const u8,
    root: []const u8,
    /// The program as the grant names it, and the command (its first word resolved by the
    /// person's program rows).
    program: []const u8,
    argv: []const []const u8,
};

/// `q` as a confined command; texts in `a`, the environment in `gpa`.
pub fn start(
    ctx: *const platform.Context,
    gpa: Allocator,
    a: Allocator,
    q: Ask,
) Allocator.Error!platform.Res(Started) {
    assert(q.argv.len > 0);
    assert(q.root.len > 0);
    const io = ctx.io;
    // It names a directory: one component, never a way out of the state directory.
    const plain = q.name.len > 0 and q.name[0] != '.' and
        std.mem.indexOfAny(u8, q.name, "/\\\x00") == null;
    if (!plain) return .{ .err = "the plugin's name is no directory name" };
    const state = (try platform.env.stateDir(ctx, a)) orelse
        return .{ .err = "no state directory to run it in" };
    const home = try std.fs.path.join(a, &.{ state, "plugins", q.name });
    std.Io.Dir.cwd().createDirPath(io, home) catch |e|
        return .{ .err = try std.fmt.allocPrint(a, "{s}: {t}", .{ q.name, e }) };
    const op = std.Io.Dir.cwd().realPathFileAlloc(io, home, a) catch home;
    var env = try child.env(gpa, ctx.environ, op, "", q.grants);
    errdefer env.deinit();
    const words = try a.dupe([]const u8, q.argv);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const search = ctx.environ.get("PATH");
    words[0] = try a.dupe(u8, platform.process.onPath(io, &buf, q.argv[0], search));
    std.Io.Dir.cwd().access(io, words[0], .{}) catch |e| {
        env.deinit();
        return .{ .err = try std.fmt.allocPrint(a, "{s}: {t}", .{ q.program, e }) };
    };
    var ro: std.ArrayList([]const u8) = .empty;
    try ro.appendSlice(a, SYSTEM);
    for (OWN) |o| if (std.mem.eql(u8, o.program, q.program)) {
        const person = ctx.environ.get("HOME") orelse "";
        if (std.fs.path.isAbsolute(person)) {
            // Its settings are looked up by HOME: the name is real, the rest stays unreadable.
            try env.put("HOME", person);
            for (o.files) |f| try ro.append(a, try std.fs.path.join(a, &.{ person, f }));
        }
        if (o.repo and has(q.grants, "read_project")) try repository(io, a, q.root, &ro);
    };
    if (!platform.sandbox.available()) return .{ .ok = .{ .argv = words, .env = env } };
    const argv = try child.confined(io, a, ctx.environ, q.root, words, .{
        .dir = op,
        .pydir = "",
        .grants = q.grants,
        .cwd = op,
        .ro = ro.items,
    });
    std.Io.Dir.cwd().access(io, argv[0], .{}) catch |e| {
        env.deinit();
        const f = "{s}: the sandbox launcher `{s}`: {t}";
        return .{ .err = try std.fmt.allocPrint(a, f, .{ q.program, argv[0], e }) };
    };
    return .{ .ok = .{ .argv = argv, .env = env } };
}

fn has(grants: []const []const u8, word: []const u8) bool {
    for (grants) |g| if (std.mem.eql(u8, g, word)) return true;
    return false;
}

/// Adds the metadata of the repository that holds `root` to `ro`, unless it is inside `root`
/// (which `read_project` reads already).
fn repository(
    io: std.Io,
    a: Allocator,
    root: []const u8,
    ro: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const cwd = std.Io.Dir.cwd();
    const real = cwd.realPathFileAlloc(io, root, a) catch return;
    var dir: []const u8 = real;
    for (0..UP_MAX) |_| {
        var any = false;
        for ([_][]const u8{ ".git", ".jj", ".hg", ".svn" }) |n| {
            const path = try std.fs.path.join(a, &.{ dir, n });
            // Itself, not where a link leads: a link in the project is the project's say.
            const st = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch continue;
            any = true;
            if (st.kind == .directory and dir.len < real.len) try ro.append(a, path);
            if (st.kind != .file or !std.mem.eql(u8, n, ".git")) continue;
            if (dir.len < real.len) try ro.append(a, path);
            if (try gitDir(io, a, real, dir, path)) |d| try ro.append(a, d);
        }
        if (any) return;
        dir = std.fs.path.dirname(dir) orelse return;
    }
}

/// The directory the `.git` file `path` of `dir` names, when that place agrees: a worktree's
/// `gitdir` file names `path` back (the whole repository directory then), or it is a module of a
/// superproject `dir` is inside. Null for anything else, and for a place inside the project.
fn gitDir(
    io: std.Io,
    a: Allocator,
    root: []const u8,
    dir: []const u8,
    path: []const u8,
) Allocator.Error!?[]const u8 {
    const cwd = std.Io.Dir.cwd();
    const text = cwd.readFileAlloc(io, path, a, .limited(4096)) catch return null;
    const key = "gitdir: ";
    if (!std.mem.startsWith(u8, text, key)) return null;
    const said = std.mem.trim(u8, text[key.len..], " \t\r\n");
    if (said.len == 0) return null;
    const there = if (std.fs.path.isAbsolute(said)) said else try std.fs.path.join(a, &.{ dir, said });
    const at = cwd.realPathFileAlloc(io, there, a) catch return null;
    if (inside(at, root)) return null;
    if (std.mem.indexOf(u8, at, "/.git/modules/")) |i| {
        return if (inside(dir, at[0..i])) at else null;
    }
    const up = std.fs.path.dirname(at) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(up), "worktrees")) return null;
    const link = try std.fs.path.join(a, &.{ at, "gitdir" });
    const back = cwd.readFileAlloc(io, link, a, .limited(4096)) catch return null;
    const named = std.mem.trim(u8, back, " \t\r\n");
    const full = cwd.realPathFileAlloc(io, named, a) catch return null;
    return if (std.mem.eql(u8, full, path)) std.fs.path.dirname(up) else null;
}

fn inside(path: []const u8, dir: []const u8) bool {
    return std.mem.startsWith(u8, path, dir) and
        (path.len == dir.len or path[dir.len] == '/');
}
