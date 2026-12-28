//! Exports: a plain file write, and a project archive, which holds every listed file under
//! `<name>/` with fixed stamps, so the same project gives the same bytes.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const zip = @import("../../entity/zip/zip.zig");
const platform = @import("platform.zig");
const fs = @import("fs.zig");
const Res = platform.Res;

/// Writes an export. Null, or the error text in `a`.
pub fn exportBytes(
    io: std.Io,
    a: Allocator,
    path: []const u8,
    bytes: []const u8,
) Allocator.Error!?[]const u8 {
    assert(path.len > 0);
    return fs.writeAtomic(io, a, path, bytes);
}

/// Packs the project at `root` into `<root>/.schemify/export/<name>.zip` (`<name>`: the
/// directory's name, else `project`): every file `fs.listFiles` lists, so hidden entries
/// stay out. Returns the archive's path in `a`.
pub fn exportProject(io: std.Io, a: Allocator, root: []const u8) Allocator.Error!Res([]const u8) {
    assert(root.len > 0);
    const base = std.fs.path.basename(root);
    const name = if (base.len == 0) "project" else base;
    assert(std.mem.indexOfAny(u8, name, "/\\") == null);
    var files: std.ArrayList([]const u8) = .empty;
    try fs.listFiles(io, a, root, &.{}, &files);
    const entries = try a.alloc(zip.Entry, files.items.len);
    for (files.items, entries) |f, *e| {
        const rel = try relPath(a, root, f);
        const bytes = switch (try fs.read(io, a, f)) {
            .ok => |b| b,
            .err => |t| return .{ .err = t },
        };
        e.* = .{ .name = try std.fmt.allocPrint(a, "{s}/{s}", .{ name, rel }), .bytes = bytes };
    }
    var archive: std.ArrayList(u8) = .empty;
    if (try zip.write(a, entries, &archive)) |e| return .{
        .err = try std.fmt.allocPrint(a, "{f}", .{e}),
    };
    const zip_name = try std.fmt.allocPrint(a, "{s}.zip", .{name});
    const out = try std.fs.path.join(a, &.{ root, ".schemify", "export", zip_name });
    if (try exportBytes(io, a, out, archive.items)) |e| return .{ .err = e };
    assert(std.mem.startsWith(u8, out, root));
    return .{ .ok = out };
}

/// `f` relative to `root`, `/`-separated on every OS, in `a` (`listFiles` lists under its
/// root).
fn relPath(a: Allocator, root: []const u8, f: []const u8) Allocator.Error![]const u8 {
    assert(std.mem.startsWith(u8, f, root));
    const rest = try a.dupe(u8, std.mem.trimStart(u8, f[root.len..], "/\\"));
    if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, rest, '\\', '/');
    assert(rest.len > 0);
    return rest;
}
