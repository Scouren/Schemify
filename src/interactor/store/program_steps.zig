//! The steps of a program's install (`program.zig`) that run something: unpacking an archive with
//! the program that reads its kind, building a source with a script in the sandbox, placing a
//! single file (an AppImage), and making a Python environment from a lock file. Each writes only
//! the temp directories it is given. Every answer is null, or why it failed (in the caller's
//! arena); only `error.OutOfMemory` is a Zig error.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../platform/platform.zig");
const store = @import("../../entity/store/store.zig");
const packages = @import("../packages/packages.zig");
const shell = @import("shell.zig");
const Source = @import("program.zig").Source;
const Live = shell.Live;

const fs = platform.fs;
const Why = Allocator.Error!?[]const u8;

/// An archive to unpack into the new directory `to`; `strip`: without its one top folder.
pub const Unpack = struct {
    archive: []const u8,
    to: []const u8,
    /// Where it came from: its ending says its kind.
    url: []const u8,
    strip: bool = true,
};

/// Unpacks `u`.
// ponytail: a path-traversing archive is refused by the unpackers themselves (tar, 7-Zip and
// unzip all drop `..` and absolute names); its sha256 is the publisher's pin, checked before.
pub fn unpack(ctx: *const platform.Context, a: Allocator, l: Live, u: Unpack) Why {
    assert(u.archive.len > 0);
    std.Io.Dir.cwd().createDirPath(ctx.io, u.to) catch |e| return platform.osText(e);
    const seven = std.ascii.endsWithIgnoreCase(u.url, ".7z");
    const zip = std.ascii.endsWithIgnoreCase(u.url, ".zip");
    // GNU tar reads neither; the tar of macOS and Windows (bsdtar) reads both.
    const gnu = builtin.os.tag != .windows and builtin.os.tag != .macos;
    const readers: []const []const u8 = if (!gnu or !(seven or zip))
        &.{"tar"}
    else if (seven) &.{ "7zz", "7z", "7za", "bsdtar" } else &.{ "bsdtar", "unzip" };
    for (readers) |name| {
        const exe = try onPath(ctx, a, name) orelse if (readers.len == 1) name else continue;
        const argv: []const []const u8 = if (name[0] == '7')
            &.{ exe, "x", "-y", try std.mem.concat(a, u8, &.{ "-o", u.to }), u.archive }
        else if (std.mem.eql(u8, name, "unzip"))
            &.{ exe, "-q", u.archive, "-d", u.to }
        else if (u.strip)
            &.{ exe, "-xf", u.archive, "-C", u.to, "--strip-components=1" }
        else
            &.{ exe, "-xf", u.archive, "-C", u.to };
        return shell.run(ctx, a, l, u.to, argv, name);
    }
    return if (seven)
        "nothing here unpacks a .7z archive: install 7-Zip (7z)"
    else
        "nothing here unpacks a .zip archive: install unzip";
}

/// Puts the one file `archive` at `<to>/bin/<name>`, runnable.
pub fn place(
    ctx: *const platform.Context,
    a: Allocator,
    l: Live,
    archive: []const u8,
    to: []const u8,
    name: []const u8,
) Why {
    assert(std.mem.indexOfAny(u8, name, "/\\") == null);
    const cwd = std.Io.Dir.cwd();
    const bin = try std.fs.path.join(a, &.{ to, "bin" });
    cwd.createDirPath(ctx.io, bin) catch |e| return platform.osText(e);
    const at = try std.fs.path.join(a, &.{ bin, name });
    cwd.rename(archive, cwd, at, ctx.io) catch |e| return platform.osText(e);
    if (builtin.os.tag == .windows) return null;
    return shell.run(ctx, a, l, to, &.{ "chmod", "755", at }, "chmod");
}

/// A build's folders, absolute: the unpacked source, where the program goes, and where that is
/// moved when the build worked.
pub const Places = struct { src: []const u8, prefix: []const u8, final: []const u8 };

/// Runs the source's build script in `at.src` with a clean environment (nothing of the person's but
/// PATH): `PREFIX`, `FINAL` (for a program that keeps its own paths) and `JOBS` say what to do. The
/// failure's last line, or null.
///
/// A script of a package runs in the sandbox: it reads the system, its PATH and itself, writes
/// the source and `PREFIX`, and has no network (the whole source is in the archive). Where there is
/// no sandbox only one the app ships runs.
// ponytail: an index source's own `schemify-build` runs with the person's rights and the network
// (its bytes are the signed index's, and it may download); confine it when one is listed.
pub fn build(
    ctx: *const platform.Context,
    a: Allocator,
    l: Live,
    s: Source,
    at: Places,
) Why {
    const src = at.src;
    assert(std.fs.path.isAbsolute(src));
    assert(std.fs.path.isAbsolute(at.final));
    const cwd = std.Io.Dir.cwd();
    const tmp = try std.fs.path.join(a, &.{ src, ".tmp" });
    cwd.createDirPath(ctx.io, tmp) catch |e| return platform.osText(e);
    cwd.createDirPath(ctx.io, at.prefix) catch |e| return platform.osText(e);
    const jobs = @max(1, (std.Thread.getCpuCount() catch 2) -| 1);
    const path = ctx.environ.get("PATH") orelse DEFAULT_PATH;
    var argv = try cleanly(ctx, a, tmp);
    try argv.append(a, try std.fmt.allocPrint(a, "PREFIX={s}", .{at.prefix}));
    try argv.append(a, try std.fmt.allocPrint(a, "FINAL={s}", .{at.final}));
    try argv.append(a, try std.fmt.allocPrint(a, "JOBS={d}", .{jobs}));
    if (s.script.len == 0) {
        try network(ctx, a, &argv);
        try argv.append(a, "./schemify-build");
        return shell.run(ctx, a, l, src, argv.items, "");
    }
    if (!fs.exists(ctx.io, s.script)) {
        return try std.fmt.allocPrint(a, "its build script is missing: {s}", .{s.script});
    }
    try argv.appendSlice(a, &.{ "sh", s.script });
    const python = try onPath(ctx, a, "python3");
    if (!platform.sandbox.available() or python == null) {
        if (!s.trusted) return "its build needs a sandbox, which this system does not have";
        return shell.run(ctx, a, l, src, argv.items, "");
    }
    argv.items[0] = try onPath(ctx, a, "env") orelse return "`env` is not installed";
    var ro: std.ArrayList([]const u8) = .empty;
    try ro.appendSlice(a, &.{ "/etc", "/proc", "/opt", std.fs.path.dirname(s.script).? });
    var dirs = std.mem.tokenizeScalar(u8, path, ':');
    const home = ctx.environ.get("HOME") orelse "";
    while (dirs.next()) |d| {
        const wide = std.mem.eql(u8, d, "/") or std.mem.eql(u8, d, home);
        if (std.fs.path.isAbsolute(d) and !wide) try ro.append(a, d);
    }
    // The launcher grants no writable path that holds a symlink.
    const rw = [_][]const u8{ try real(ctx, a, src), try real(ctx, a, at.prefix) };
    const confined = try platform.sandbox.execArgv(a, python.?, argv.items, .{
        .ro = ro.items,
        .rw = &rw,
    });
    return shell.run(ctx, a, l, src, confined, "");
}

/// A package's lock file as it is on disk now: its packages and its sha256.
pub const Lock = struct { rows: []const store.pylock.Row, sha256: []const u8 };

/// Reads the lock file `path` (`store.pylock`): the rows pip is told of, or why it is none.
pub fn readLock(
    ctx: *const platform.Context,
    a: Allocator,
    path: []const u8,
) Allocator.Error!platform.Res(Lock) {
    assert(std.fs.path.isAbsolute(path));
    const name = std.fs.path.basename(path);
    const cwd = std.Io.Dir.cwd();
    const st = cwd.statFile(ctx.io, path, .{}) catch |e|
        return .{ .err = try platform.fail(a, name, e) };
    if (st.kind != .file) return .{ .err = try std.fmt.allocPrint(a, "{s}: not a file", .{name}) };
    const max: std.Io.Limit = .limited(store.pylock.TEXT_MAX + 1);
    const text = cwd.readFileAlloc(ctx.io, path, a, max) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .err = try platform.fail(a, name, e) },
    };
    return switch (try store.pylock.read(a, text)) {
        .ok => |rows| .{ .ok = .{
            .rows = rows,
            .sha256 = try a.dupe(u8, &packages.sha256Hex(text)),
        } },
        .err => |why| .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ name, why }) },
    };
}

/// The packages of a Python environment, the index they come from and the program they bring.
pub const Packages = struct {
    rows: []const store.pylock.Row,
    index: []const u8,
    name: []const u8,
};

/// Makes a Python environment in `dir` (new) of `of.rows` and puts `of.name` of it in `<dir>/bin`.
/// pip reads a file written here, never the package's: each row's hash must match, only finished
/// wheels install and nothing unlisted is asked for, so no package's own code runs. Nothing of the
/// person's or the system's pip settings is read.
pub fn pip(
    ctx: *const platform.Context,
    a: Allocator,
    l: Live,
    of: Packages,
    dir: []const u8,
) Why {
    assert(std.fs.path.isAbsolute(dir));
    assert(of.rows.len > 0);
    // ponytail: POSIX only (`env/bin`, a link); Windows needs `env\Scripts` and a `.cmd`.
    if (builtin.os.tag == .windows) return "a Python environment is not made on Windows yet";
    if (try lacks(ctx, a, &.{"python3"})) |why| return why;
    const cwd = std.Io.Dir.cwd();
    const bin = try std.fs.path.join(a, &.{ dir, "bin" });
    cwd.createDirPath(ctx.io, bin) catch |e| return platform.osText(e);
    const tmp = try std.fs.path.join(a, &.{ dir, ".tmp" });
    cwd.createDirPath(ctx.io, tmp) catch |e| return platform.osText(e);
    defer cwd.deleteTree(ctx.io, tmp) catch {}; // tidy: allow(swallowed-error) inside the install
    const lock = try std.fs.path.join(a, &.{ tmp, "lock.txt" });
    const text = try store.pylock.write(a, of.rows);
    if (try fs.writeAtomic(ctx.io, a, lock, text)) |why| return why;
    var clean = try cleanly(ctx, a, tmp);
    // The null device as its settings file: pip then reads none, the system's neither.
    try clean.append(a, "PIP_CONFIG_FILE=/dev/null");
    try network(ctx, a, &clean);
    const env = try std.fs.path.join(a, &.{ dir, "env" });
    const make = [_][]const u8{ "python3", "-I", "-m", "venv", env };
    const env_words = clean.items;
    const first = try std.mem.concat(a, []const u8, &.{ env_words, &make });
    if (try shell.run(ctx, a, l, dir, first, "python3 -m venv")) |why| return why;
    const python = try std.fs.path.join(a, &.{ env, "bin", "python" });
    const plain = [_][]const u8{
        "--isolated",
        "--no-input",
        "--disable-pip-version-check",
        "--progress-bar=off",
    };
    const strict = [_][]const u8{
        "--no-cache-dir", "--no-deps", "--only-binary", ":all:", "--require-hashes",
        "--index-url",    of.index,    "-r",            lock,
    };
    const argv = [_][]const u8{ python, "-I", "-m", "pip", "install" } ++ plain ++ strict;
    const second = try std.mem.concat(a, []const u8, &.{ env_words, &argv });
    if (try shell.run(ctx, a, l, dir, second, "pip")) |why| return why;
    const there = try std.fs.path.join(a, &.{ env, "bin", of.name });
    if (!fs.exists(ctx.io, there)) {
        return try std.fmt.allocPrint(a, "the environment has no `{s}`", .{of.name});
    }
    // Only the program itself reaches PATH, not the environment's `python` and `pip`.
    const link = try std.fs.path.join(a, &.{ bin, of.name });
    const to = try std.fs.path.join(a, &.{ "..", "env", "bin", of.name });
    cwd.symLink(ctx.io, to, link, .{}) catch |e| return platform.osText(e);
    return null;
}

/// Why `dir` is no install: `bin` is not a folder really inside it, or holds none of `names`
/// (empty: any).
pub fn holds(
    ctx: *const platform.Context,
    a: Allocator,
    dir: []const u8,
    bin: []const u8,
    names: []const []const u8,
) Why {
    assert(dir.len > 0);
    const at = try std.fs.path.join(a, &.{ dir, bin });
    if (!fs.isDir(ctx.io, at)) {
        return try std.fmt.allocPrint(a, "the archive has no {s}/ directory", .{bin});
    }
    const top = try real(ctx, a, dir);
    const got = try real(ctx, a, at);
    const within = std.mem.startsWith(u8, got, top) and
        (got.len == top.len or got[top.len] == '/');
    if (!within) return "the archive's folder leads outside it";
    if (names.len == 0) return null;
    for (names) |n| for ([_][]const u8{ "", ".exe" }) |ext| {
        const file = try std.fmt.allocPrint(a, "{s}/{s}{s}", .{ at, n, ext });
        if (fs.exists(ctx.io, file)) return null;
    };
    return try std.fmt.allocPrint(a, "the archive has no `{s}` in {s}", .{ names[0], bin });
}

/// Why a build cannot start here, or null.
pub fn lacks(ctx: *const platform.Context, a: Allocator, needs: []const []const u8) Why {
    if (builtin.os.tag == .windows) return "a build from source needs a POSIX system";
    if (builtin.os.tag == .macos) if (try appleTools(ctx, a)) |why| return why;
    for (needs) |n| if (try onPath(ctx, a, n) == null) {
        return try std.fmt.allocPrint(a, "`{s}` is not installed", .{n});
    };
    return null;
}

/// Why macOS's compiler cannot run: there `cc` and `make` are always on PATH, and without Apple's
/// command line tools they only open a window that offers them.
pub fn appleTools(ctx: *const platform.Context, a: Allocator) Why {
    const missing = "Apple's command line tools are missing: run `xcode-select --install` in a " ++
        "terminal, then try again";
    const exe = try onPath(ctx, a, "xcode-select") orelse return missing;
    var out = try platform.process.spawn(ctx, "/", &.{ exe, "-p" }, "", &.{});
    defer out.deinit(ctx.gpa);
    return if (out.status == 0) null else missing;
}

// ---- private ----

const DEFAULT_PATH = "/usr/bin:/bin";

/// The start of a command with nothing of the person's environment but PATH: no PIP_*, PYTHON* or
/// compiler settings, and `tmp` for a home.
fn cleanly(ctx: *const platform.Context, a: Allocator, tmp: []const u8) !std.ArrayList([]const u8) {
    assert(std.fs.path.isAbsolute(tmp));
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ "env", "-i", "LANG=C" });
    const path = ctx.environ.get("PATH") orelse DEFAULT_PATH;
    for ([_][2][]const u8{ .{ "PATH", path }, .{ "HOME", tmp }, .{ "TMPDIR", tmp } }) |kv| {
        try argv.append(a, try std.fmt.allocPrint(a, "{s}={s}", .{ kv[0], kv[1] }));
    }
    return argv;
}

/// The machine's certificates and proxy, where its environment names them: a download needs them.
fn network(ctx: *const platform.Context, a: Allocator, argv: *std.ArrayList([]const u8)) !void {
    assert(argv.items.len > 0);
    for ([_][]const u8{ "SSL_CERT_FILE", "SSL_CERT_DIR", "HTTPS_PROXY", "https_proxy" }) |k| {
        const v = ctx.environ.get(k) orelse continue;
        try argv.append(a, try std.fmt.allocPrint(a, "{s}={s}", .{ k, v }));
    }
}

/// The absolute path of program `name` on PATH.
fn onPath(ctx: *const platform.Context, a: Allocator, name: []const u8) !?[]const u8 {
    assert(name.len > 0);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const hit = platform.process.onPath(ctx.io, &buf, name, ctx.environ.get("PATH"));
    return if (hit.ptr == name.ptr) null else try a.dupe(u8, hit);
}

fn real(ctx: *const platform.Context, a: Allocator, path: []const u8) Allocator.Error![]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(ctx.io, path, a) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => path,
    };
}
