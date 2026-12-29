//! Files: whole reads, tail reads, atomic replaces, appends, removes and the sorted project
//! listing. Every path is absolute or relative to the working directory; every error is
//! `"{path}: {os text}"`.
//!
//! `writeAtomic` writes `<path>.schemify-tmp` then renames it over `path`, creating parent
//! directories; a failed rename leaves the temp file. No fsync. `listFiles` walks with an explicit
//! stack, at most `LIST_DEPTH_MAX` deep.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("platform.zig");
const Res = platform.Res;
const fail = platform.fail;

const cwd = Io.Dir.cwd();

/// The whole file at `path`, in `a`.
pub fn read(io: Io, a: Allocator, path: []const u8) Allocator.Error!Res([]u8) {
    assert(path.len < std.fs.max_path_bytes);
    assert(path.len > 0);
    const bytes = cwd.readFileAlloc(io, path, a, .unlimited) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .err = try fail(a, path, e) },
    };
    return .{ .ok = bytes };
}

/// The last `max` bytes of a file (all of it when shorter) and whether bytes before them were
/// left out. A seek, so a growing log costs `max`, not its length.
pub fn readTail(io: Io, a: Allocator, path: []const u8, max: u64) Allocator.Error!Res(Tail) {
    assert(path.len > 0);
    const f = cwd.openFile(io, path, .{}) catch |e| return .{ .err = try fail(a, path, e) };
    defer f.close(io);
    return tailOf(io, a, f, path, max);
}

fn tailOf(io: Io, a: Allocator, f: Io.File, path: []const u8, max: u64) Allocator.Error!Res(Tail) {
    const len = f.length(io) catch |e| return .{ .err = try fail(a, path, e) };
    const from = len -| max;
    const buf = try a.alloc(u8, @intCast(len - from));
    const n = f.readPositionalAll(io, buf, from) catch |e| return .{ .err = try fail(a, path, e) };
    assert(n <= max);
    return .{ .ok = .{ .bytes = buf[0..n], .cut = from > 0 } };
}

/// What `readTail` read.
pub const Tail = struct { bytes: []u8, cut: bool };

/// Opens the regular file `rel` under `dir`, a directory other code writes to: no part of
/// `rel` may be a link, and a FIFO or a device is `error.NotFile` and never waited on.
fn openOwn(io: Io, dir: []const u8, rel: []const u8) !Io.File {
    assert(dir.len > 0);
    assert(rel.len > 0);
    const O: std.posix.O = .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true };
    var d = try cwd.openDir(io, dir, .{});
    defer d.close(io);
    var rest = rel;
    // Bounded by `rel`: each pass takes one part.
    while (std.mem.indexOfScalar(u8, rest, '/')) |i| {
        const next = try d.openDir(io, rest[0..i], .{ .follow_symlinks = false });
        d.close(io);
        d = next;
        rest = rest[i + 1 ..];
    }
    const fd = try std.posix.openat(d.handle, rest, O, 0);
    const f: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    errdefer f.close(io);
    if ((try f.stat(io)).kind != .file) return error.NotFile;
    return f;
}

/// The last `max` bytes of the regular file `rel` under `dir`, opened as `openOwn` does.
pub fn tailOwn(
    io: Io,
    a: Allocator,
    dir: []const u8,
    rel: []const u8,
    max: u64,
) Allocator.Error!Res(Tail) {
    const f = openOwn(io, dir, rel) catch |e| return .{ .err = try fail(a, rel, e) };
    defer f.close(io);
    return tailOf(io, a, f, rel, max);
}

/// The whole regular file `rel` under `dir` (an error past `max` bytes), opened as `openOwn`
/// does.
pub fn readOwn(
    io: Io,
    a: Allocator,
    dir: []const u8,
    rel: []const u8,
    max: u64,
) Allocator.Error!Res([]u8) {
    return switch (try tailOwn(io, a, dir, rel, max)) {
        .ok => |t| if (!t.cut) .{ .ok = t.bytes } else .{
            .err = try fail(a, rel, error.FileTooBig),
        },
        .err => |e| .{ .err = e },
    };
}

/// Whether `path` exists (following links); one too long to be there, as a person may type it, does
/// not.
pub fn exists(io: Io, path: []const u8) bool {
    assert(path.len > 0);
    _ = cwd.statFile(io, path, .{}) catch return false;
    return true;
}

/// Whether `path` is a file its permissions keep from being written.
pub fn readOnly(io: Io, path: []const u8) bool {
    assert(path.len > 0);
    cwd.access(io, path, .{ .write = true }) catch |e| return switch (e) {
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => true,
        else => false,
    };
    return false;
}

/// Whether `path` is a directory (following links); one too long to be there is none.
pub fn isDir(io: Io, path: []const u8) bool {
    assert(path.len > 0);
    const st = cwd.statFile(io, path, .{}) catch return false;
    return st.kind == .directory;
}

fn parentDirs(io: Io, a: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
    assert(path.len > 0);
    assert(path.len < std.fs.max_path_bytes);
    const dir = std.fs.path.dirname(path) orelse return null;
    if (dir.len == 0) return null;
    cwd.createDirPath(io, dir) catch |e| return try fail(a, dir, e);
    return null;
}

/// Replaces `path` with `bytes` through a sibling temp file, creating parent directories; a file
/// that was there keeps its permissions. Returns null, or the error text in `a`.
pub fn writeAtomic(
    io: Io,
    a: Allocator,
    path: []const u8,
    bytes: []const u8,
) Allocator.Error!?[]const u8 {
    assert(path.len < std.fs.max_path_bytes);
    assert(path.len > 0);
    if (try parentDirs(io, a, path)) |e| return e;
    var buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    const tmp = std.fmt.bufPrint(&buf, "{s}.schemify-tmp", .{path}) catch
        return try fail(a, path, error.NameTooLong);
    const old: ?Io.File.Stat = cwd.statFile(io, path, .{}) catch null;
    cwd.writeFile(io, .{ .sub_path = tmp, .data = bytes }) catch |e| return try fail(a, path, e);
    if (old) |st| cwd.setFilePermissions(io, tmp, st.permissions, .{}) catch |e|
        return try fail(a, path, e);
    cwd.rename(tmp, cwd, path, io) catch |e| return try fail(a, path, e);
    return null;
}

/// Appends `bytes` to `path`, creating it and its directories. Null, or the error text.
pub fn append(
    io: Io,
    a: Allocator,
    path: []const u8,
    bytes: []const u8,
) Allocator.Error!?[]const u8 {
    assert(path.len < std.fs.max_path_bytes);
    assert(path.len > 0);
    if (try parentDirs(io, a, path)) |e| return e;
    const f = cwd.createFile(
        io,
        path,
        .{ .truncate = false },
    ) catch |e| return try fail(a, path, e);
    defer f.close(io);
    const len = f.length(io) catch |e| return try fail(a, path, e);
    f.writePositionalAll(io, bytes, len) catch |e| return try fail(a, path, e);
    return null;
}

/// Deletes a file (a directory is an error). Null, or the error text.
pub fn remove(io: Io, a: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
    assert(path.len < std.fs.max_path_bytes);
    assert(path.len > 0);
    cwd.deleteFile(io, path) catch |e| return try fail(a, path, e);
    return null;
}

/// Deletes a file, or a directory with everything under it; a link is removed, never
/// followed. A missing `path` is an error. Null, or the error text.
pub fn removeTree(io: Io, a: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
    assert(path.len < std.fs.max_path_bytes);
    assert(path.len > 0);
    const st = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch |e|
        return try fail(a, path, e);
    if (st.kind == .directory) {
        cwd.deleteTree(io, path) catch |e| return try fail(a, path, e);
    } else {
        cwd.deleteFile(io, path) catch |e| return try fail(a, path, e);
    }
    return null;
}

/// Modification time in whole seconds since the Unix epoch; null when unknown or before it.
pub fn mtimeUnixS(io: Io, path: []const u8) ?u64 {
    assert(path.len < std.fs.max_path_bytes);
    assert(path.len > 0);
    const st = cwd.statFile(io, path, .{}) catch return null;
    const s = st.mtime.toSeconds();
    return if (s < 0) null else @intCast(s);
}

const Frame = struct { dir: []const u8, names: [][]const u8, next: u32, depth: u32 };

/// Appends the regular files under `dir` (paths in `a`), depth first over children sorted by name,
/// so the result is in component order. Skipped: names that are not UTF-8, start with `.` or equal
/// `target`, and the exact paths in `skip`. A directory link is followed, and any link that leads
/// out of `dir` is skipped; a broken link or a special file is listed. At most `LIST_FILES_MAX`
/// files, `LIST_DEPTH_MAX` levels; an unreadable directory lists nothing.
pub fn listFiles(
    io: Io,
    a: Allocator,
    dir: []const u8,
    skip: []const []const u8,
    out: *std.ArrayList([]const u8),
) Allocator.Error!void {
    return list(io, a, dir, skip, out, .{ .follow = true });
}

/// The folders `listFiles` looks in, `dir` first.
pub fn listFolders(
    io: Io,
    a: Allocator,
    dir: []const u8,
    skip: []const []const u8,
    out: *std.ArrayList([]const u8),
) Allocator.Error!void {
    var files: std.ArrayList([]const u8) = .empty;
    try list(io, a, dir, skip, &files, .{ .follow = true, .folders = out });
}

/// `listFiles` of a directory other code writes to: links and special files are left out.
pub fn listOwn(
    io: Io,
    a: Allocator,
    dir: []const u8,
    out: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const k = kindOf(io, dir) orelse return;
    if (k == .directory) try list(io, a, dir, &.{}, out, .{});
}

/// Whether link `p` leads out of the real directory `root`; a broken one leads nowhere.
fn leaves(io: Io, root: []const u8, p: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = cwd.realPathFile(io, p, &buf) catch |e| return e != error.FileNotFound;
    const rest = std.mem.cutPrefix(u8, buf[0..n], root) orelse return true;
    return rest.len > 0 and rest[0] != '/' and root.len > 1;
}

/// What `path` itself is (a link is a link); null when it cannot be read.
fn kindOf(io: Io, path: []const u8) ?Io.File.Kind {
    const st = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch return null;
    return st.kind;
}

fn list(
    io: Io,
    a: Allocator,
    dir: []const u8,
    skip: []const []const u8,
    out: *std.ArrayList([]const u8),
    /// Whether links are followed, and where the folders gone through are listed too.
    how: struct { follow: bool = false, folders: ?*std.ArrayList([]const u8) = null },
) Allocator.Error!void {
    assert(dir.len > 0);
    const first = out.items.len;
    if (how.folders) |f| try f.append(a, dir);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0 .. cwd.realPathFile(io, dir, &buf) catch 0];
    var stack: [platform.LIST_DEPTH_MAX + 1]Frame = undefined;
    var depth: u32 = 0;
    stack[0] = .{ .dir = dir, .names = try children(io, a, dir), .next = 0, .depth = 0 };
    depth = 1;
    // Bounded by LIST_FILES_MAX files and the finite directory entries at each level.
    while (depth > 0) {
        const top = &stack[depth - 1];
        if (top.next == top.names.len) {
            depth -= 1;
            continue;
        }
        if (out.items.len - first >= platform.LIST_FILES_MAX) break;
        const name = top.names[top.next];
        top.next += 1;
        if (hidden(name)) continue;
        const p = try std.fs.path.join(a, &.{ top.dir, name });
        if (contains(skip, p)) continue;
        // Only a link needs a second `stat` to learn what it points at.
        const is_dir = switch (kindOf(io, p) orelse continue) {
            .file => false,
            .directory => true,
            .sym_link => if (!how.follow or leaves(io, root, p)) continue else isDir(io, p),
            else => if (!how.follow) continue else false,
        };
        if (!is_dir) {
            try out.append(a, p);
        } else if (top.depth < platform.LIST_DEPTH_MAX) {
            assert(depth <= platform.LIST_DEPTH_MAX);
            if (how.folders) |f| try f.append(a, p);
            stack[depth] = .{
                .dir = p,
                .names = try children(io, a, p),
                .next = 0,
                .depth = top.depth + 1,
            };
            depth += 1;
        }
    }
    assert(out.items.len - first <= platform.LIST_FILES_MAX);
}

fn hidden(name: []const u8) bool {
    assert(name.len < std.fs.max_path_bytes);
    assert(name.len > 0);
    if (!std.unicode.utf8ValidateSlice(name)) return true;
    return name[0] == '.' or std.mem.eql(u8, name, "target");
}

fn contains(skip: []const []const u8, p: []const u8) bool {
    assert(p.len > 0);
    assert(skip.len < std.math.maxInt(u32));
    for (skip) |s| if (std.mem.eql(u8, s, p)) return true;
    return false;
}

/// The names in `dir`, sorted bytewise; empty when it cannot be read.
pub fn children(io: Io, a: Allocator, dir: []const u8) Allocator.Error![][]const u8 {
    assert(dir.len > 0);
    var d = cwd.openDir(io, dir, .{ .iterate = true }) catch return &.{};
    defer d.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    // Bounded by the directory's entries.
    while (true) {
        const e = (it.next(io) catch break) orelse break;
        try names.append(a, try a.dupe(u8, e.name));
    }
    std.mem.sortUnstable([]const u8, names.items, {}, lessBytes);
    assert(names.items.len < std.math.maxInt(u32));
    return names.items;
}

fn lessBytes(_: void, x: []const u8, y: []const u8) bool {
    assert(x.len > 0);
    assert(y.len > 0);
    return std.mem.order(u8, x, y) == .lt;
}
