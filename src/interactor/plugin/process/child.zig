//! What a warm package child runs inside: its environment and its sandbox, both from its package's
//! grants. Pure but for the PATH lookups.
//!
//!   - environment: the sandbox's clean one (`platform.sandbox.cleanEnv`, `HOME` and `TMPDIR`
//!     its operation directory), the parent's `PATH`, unbuffered Python, and the parent's
//!     variables its `read:NAME` grants name;
//!   - sandbox (Landlock, the launcher's exec mode): it reads (and executes) the package, its
//!     Python directories, its own program's directory, the directories of its `PATH` and of
//!     its `spawn:<prog>` programs, and the absolute paths of its `read:NAME` variables; it
//!     writes its operation directory; `read_project` reads the project, `write_project` writes
//!     it, `network` keeps TCP open; a shipped built-in also reads /proc, and with `read_project`
//!     what the links in the project's `kits/` point to (`linkedKits`).
//!
//! Failure: allocation only.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");

/// Whether `grants` holds `spawn:<program>`: the person's consent to the child's program.
pub fn granted(grants: []const []const u8, program: []const u8) bool {
    assert(program.len > 0);
    for (grants) |g| {
        if (std.mem.startsWith(u8, g, "spawn:") and std.mem.eql(u8, g["spawn:".len..], program)) {
            return true;
        }
    }
    return false;
}

/// `path` resolved to an absolute one (as given when it does not resolve), `gpa`-owned: the
/// sandbox opens its paths from the child's own directory.
pub fn absolute(io: std.Io, gpa: Allocator, path: []const u8) Allocator.Error![]u8 {
    assert(path.len > 0);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real = buf[0 .. std.Io.Dir.cwd().realPathFile(io, path, &buf) catch 0];
    return gpa.dupe(u8, if (real.len > 0) real else path);
}

/// A child's whole environment (see the file header). Free it with `deinit`.
pub fn env(
    gpa: Allocator,
    parent: *const std.process.Environ.Map,
    home: []const u8,
    pydir: []const u8,
    grants: []const []const u8,
) Allocator.Error!std.process.Environ.Map {
    assert(home.len > 0);
    var m = try platform.sandbox.cleanEnv(gpa, home, pydir);
    errdefer m.deinit();
    if (parent.get("PATH")) |v| try m.put("PATH", v);
    try m.put("TMPDIR", home);
    try m.put("PYTHONUNBUFFERED", "1");
    for (grants) |g| if (std.mem.startsWith(u8, g, "read:")) {
        if (parent.get(g["read:".len..])) |v| try m.put(g["read:".len..], v);
    };
    assert(m.get("HOME") != null);
    return m;
}

/// Where a child lives: its package, Python directories (`:`-separated), grants and
/// operation directory.
pub const Where = struct {
    dir: []const u8,
    pydir: []const u8,
    grants: []const []const u8,
    cwd: []const u8,
    /// More paths it reads, named by the app.
    ro: []const []const u8 = &.{},
    /// A shipped built-in: it also reads /proc (`pmap` in a PDK's KLayout LVS script).
    trusted: bool = false,
};

/// `words` (program resolved) run through the sandbox launcher with the paths `w.grants`
/// allow in the project at `root`; texts in `a`.
pub fn confined(
    io: std.Io,
    a: Allocator,
    parent: *const std.process.Environ.Map,
    root: []const u8,
    words: []const []const u8,
    w: Where,
) Allocator.Error![]const []const u8 {
    assert(words.len > 0);
    assert(root.len > 0);
    const search = parent.get("PATH");
    var ro: std.ArrayList([]const u8) = .empty;
    var rw: std.ArrayList([]const u8) = .empty;
    // The launcher grants no writable path that holds a symlink: the project's own directory is
    // resolved here, what the child can replace (`.schemify/plugins/<name>`) is not.
    const real = std.Io.Dir.cwd().realPathFileAlloc(io, root, a) catch root;
    const own = if (std.mem.startsWith(u8, w.cwd, root))
        try std.mem.concat(a, u8, &.{ real, w.cwd[root.len..] })
    else
        w.cwd;
    try ro.append(a, w.dir);
    // ponytail: all of /proc, so a built-in's child can read this user's other processes'
    // command lines and environments; Landlock is path-based and cannot narrow it to its own
    // pids. Installed packages never get it. Upgrade = a pid namespace (`--sandbox-exec`).
    if (w.trusted) try ro.append(a, "/proc");
    for (w.ro) |p| try ro.append(a, std.Io.Dir.cwd().realPathFileAlloc(io, p, a) catch p);
    var py = std.mem.tokenizeScalar(u8, w.pydir, ':');
    while (py.next()) |d| try ro.append(a, std.Io.Dir.cwd().realPathFileAlloc(io, d, a) catch d);
    if (std.fs.path.dirname(words[0])) |d| try ro.append(a, d);
    try rw.append(a, own);
    // The programs on its PATH run, as they did before the sandbox (a tool the child starts
    // that no `spawn:` grant names, like Interoperate's `ciel`); never the root or the home.
    var dirs = std.mem.tokenizeScalar(u8, search orelse "", ':');
    while (dirs.next()) |d| {
        const home = parent.get("HOME") orelse "";
        const wide = std.mem.eql(u8, d, "/") or std.mem.eql(u8, d, home);
        if (std.fs.path.isAbsolute(d) and !wide) try ro.append(a, d);
    }
    var net = false;
    for (w.grants) |g| {
        if (std.mem.eql(u8, g, "read_project")) {
            try ro.append(a, real);
            if (w.trusted) try linkedKits(io, a, real, parent.get("HOME") orelse "", &ro);
        }
        if (std.mem.eql(u8, g, "write_project")) try rw.append(a, real);
        if (std.mem.eql(u8, g, "network")) net = true;
        if (std.mem.startsWith(u8, g, "spawn:")) {
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const found = platform.process.onPath(io, &buf, g["spawn:".len..], search);
            if (std.fs.path.dirname(found)) |d| try ro.append(a, try a.dupe(u8, d));
        }
        if (!std.mem.startsWith(u8, g, "read:")) continue;
        var paths = std.mem.tokenizeScalar(u8, parent.get(g["read:".len..]) orelse "", ':');
        while (paths.next()) |x| if (std.fs.path.isAbsolute(x)) try ro.append(a, x);
    }
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const python = try a.dupe(u8, platform.process.onPath(io, &buf, "python3", search));
    return platform.sandbox.execArgv(a, python, words, .{
        .ro = ro.items,
        .rw = rw.items,
        .net = net,
    });
}

/// Most links of `kits/` read.
const KITS_MAX = 64;

/// The directories the links in `<root>/kits` point to: a project links its PDK's rule decks there
/// rather than copy them, and a deck behind a link was refused though the person can read it.
fn linkedKits(
    io: std.Io,
    a: Allocator,
    root: []const u8,
    home: []const u8,
    ro: *std.ArrayList([]const u8),
) Allocator.Error!void {
    var dir = std.Io.Dir.cwd().openDir(
        io,
        try std.fs.path.join(a, &.{ root, "kits" }),
        .{ .iterate = true },
    ) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    for (0..KITS_MAX) |_| {
        const x = (it.next(io) catch return) orelse return;
        if (x.kind != .sym_link) continue;
        // tidy: allow(swallowed-error) a link to nothing gives nothing
        const to = dir.realPathFileAlloc(io, x.name, a) catch continue;
        if (isKit(to, root, home)) try ro.append(a, to);
    }
}

/// Whether link target `to` may be a kit: not a directory around the project or the person's home,
/// nor one of the hidden ones there (keys and accounts), but the PDK managers' own.
fn isKit(to: []const u8, root: []const u8, home: []const u8) bool {
    if (!std.fs.path.isAbsolute(to) or holds(to, root)) return false;
    if (home.len == 0) return true;
    if (holds(to, home)) return false;
    if (!holds(home, to)) return true;
    const in = to[home.len + 1 ..];
    const first = in[0 .. std.mem.indexOfScalar(u8, in, '/') orelse in.len];
    for ([_][]const u8{ ".volare", ".ciel" }) |kit| if (std.mem.eql(u8, first, kit)) return true;
    return first[0] != '.';
}

/// Whether directory `dir` is `path` or one it lies in.
fn holds(dir: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, dir, "/")) return true;
    if (!std.mem.startsWith(u8, path, dir)) return false;
    return path.len == dir.len or path[dir.len] == '/';
}

test "a project's kits are read behind their links, never a home or what is hidden there" {
    const t = std.testing;
    const root, const home = .{ "/home/me/work/chip", "/home/me" };
    for ([_][]const u8{ "/opt/pdks/asap7", "/home/me/pdks/asap7", "/home/me/.ciel/sky130A" }) |x| {
        try t.expect(isKit(x, root, home));
    }
    for ([_][]const u8{
        "/", "/home", "/home/me", "/home/me/work", "/home/me/.ssh", "/home/me/.config/x", "kits",
    }) |x| try t.expect(!isKit(x, root, home));
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "p/kits");
    try tmp.dir.createDirPath(t.io, "deck");
    try tmp.dir.symLink(t.io, "../../deck", "p/kits/x", .{});
    try tmp.dir.symLink(t.io, "../..", "p/kits/up", .{});
    const at = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var ro: std.ArrayList([]const u8) = .empty;
    try linkedKits(t.io, a, try std.fs.path.join(a, &.{ at, "p" }), "", &ro);
    try t.expectEqual(@as(usize, 1), ro.items.len);
    try t.expectEqualStrings(try std.fs.path.join(a, &.{ at, "deck" }), ro.items[0]);
}

test "the environment and the sandbox follow the grants" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var parent: std.process.Environ.Map = .init(a);
    try parent.put("PATH", "/nowhere");
    try parent.put("PDK_ROOT", "/pdk");
    try parent.put("SECRET", "x");
    var m = try env(t.allocator, &parent, "/p/.schemify/plugins/x", "/py", &.{"read:PDK_ROOT"});
    defer m.deinit();
    try t.expectEqualStrings("/pdk", m.get("PDK_ROOT").?);
    try t.expectEqualStrings("/nowhere", m.get("PATH").?);
    try t.expect(m.get("SECRET") == null);
    try t.expect(granted(&.{ "read_project", "spawn:python3" }, "python3"));
    try t.expect(!granted(&.{"spawn:python"}, "python3"));
    const argv = try confined(t.io, a, &parent, "/p", &.{ "/bin/python3", "plugin.py" }, .{
        .dir = "/pkg",
        .pydir = "/py",
        .grants = &.{ "read:PDK_ROOT", "write_project" },
        .cwd = "/p/.schemify/plugins/x",
    });
    const req = argv[argv.len - 1];
    try t.expect(std.mem.indexOf(u8, req, "\"/pdk\"") != null);
    const rw = "\"rw\":[\"/dev/null\",\"/p/.schemify/plugins/x\",\"/p\"]";
    try t.expect(std.mem.indexOf(u8, req, rw) != null);
}
