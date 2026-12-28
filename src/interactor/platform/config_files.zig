//! The user config on disk: its init file and every file under its `lua/` folder, which
//! `require`, the settings, the tools, the store's packages and the saved layouts are read from.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../entity/config/config.zig");
const fs = @import("fs.zig");

/// Files of one `lua/` folder read at most.
const FILES_MAX: usize = 1024;
/// Bytes of an init file read at most.
const INIT_MAX: usize = 64 << 20;

/// The sources at config directory `root` with the init file at `init` (null bytes: it cannot be
/// read, or is not UTF-8); `named` is the path text a `-u` gave. Texts in `a`.
pub fn sources(
    io: std.Io,
    a: Allocator,
    root: []const u8,
    init: []const u8,
    named: ?[]const u8,
) Allocator.Error!config.Sources {
    const text = std.Io.Dir.cwd().readFileAlloc(io, init, a, .limited(INIT_MAX)) catch |e|
        switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
    const dir = try std.fs.path.join(a, &.{ if (root.len == 0) "." else root, "lua" });
    var listed: std.ArrayList([]const u8) = .empty;
    if (fs.isDir(io, dir)) try fs.listFiles(io, a, dir, &.{}, &listed);
    var files: std.ArrayList(config.File) = .empty;
    const n = @min(listed.items.len, FILES_MAX);
    try files.ensureTotalCapacity(a, n);
    for (listed.items[0..n]) |p| switch (try fs.read(io, a, p)) {
        .ok => |bytes| files.appendAssumeCapacity(.{
            .path = try std.fmt.allocPrint(a, "lua/{s}", .{p[dir.len + 1 ..]}),
            .bytes = bytes,
        }),
        .err => {},
    };
    return .{
        .path = named,
        .name = std.fs.path.basename(init),
        .init = if (text) |t| (if (std.unicode.utf8ValidateSlice(t)) t else null) else null,
        .root = root,
        .files = files.items,
    };
}
