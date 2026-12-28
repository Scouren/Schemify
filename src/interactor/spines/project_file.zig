//! A project's own file: `schemify.lua`, a Lua table (`entity/config/sheet.zig`), or
//! `schemify.project`, the records it was before. Everybody who reads it takes `read`'s records
//! and does not see which it is. `write` gives it new records: in the Lua file only the rows of
//! `libs` and `set` that differ are changed, so comments and everything else the person wrote stay.
//! The result is read back before it is written, and a file that computes those rows is left alone,
//! with the rows to put in it.
//!
//! Failure: an expected one is a text; allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const config = @import("../../entity/config/config.zig");
const platform = @import("../platform/platform.zig");
const lua_edit = @import("lua_edit.zig");

const fs = platform.fs;
const Res = platform.Res;

pub const FILE = "schemify.lua";
pub const OLD = "schemify.project";
/// A project with no file yet, as records.
const EMPTY = "schemify 1 project\n";

/// Whether a file of this name is a project's.
pub fn isName(name: []const u8) bool {
    return std.mem.eql(u8, name, FILE) or std.mem.eql(u8, name, OLD);
}

/// The project file in `root`; null: none.
pub fn find(io: Io, a: Allocator, root: []const u8) Allocator.Error!?[]const u8 {
    assert(root.len > 0);
    for ([_][]const u8{ FILE, OLD }) |n| {
        const path = try std.fs.path.join(a, &.{ root, n });
        if (fs.exists(io, path)) return path;
    }
    return null;
}

/// The name to call it by: the file that is there, else the one that would be made.
pub fn nameIn(io: Io, a: Allocator, root: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.basename(try find(io, a, root) orelse FILE);
}

/// The project file of `root` as records; null when there is none. A Lua file that is wrong is
/// the refusal, naming the line; the records themselves are the reader's to check.
pub fn read(io: Io, a: Allocator, root: []const u8) Allocator.Error!Res(?[]const u8) {
    const path = try find(io, a, root) orelse return .{ .ok = null };
    const text = switch (try fs.read(io, a, path)) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    };
    return switch (try records(a, std.fs.path.basename(path), text)) {
        .ok => |t| .{ .ok = t },
        .err => |e| .{ .err = e },
    };
}

/// `read`, an empty project where there is no file.
pub fn readOr(io: Io, a: Allocator, root: []const u8) Allocator.Error!Res([]const u8) {
    return switch (try read(io, a, root)) {
        .ok => |t| .{ .ok = t orelse EMPTY },
        .err => |e| .{ .err = e },
    };
}

/// The records of `text`, the project file `name`.
pub fn records(a: Allocator, name: []const u8, text: []const u8) Allocator.Error!Res([]const u8) {
    if (!std.mem.endsWith(u8, name, ".lua")) return .{ .ok = text };
    return switch (try config.sheet.records(a, .project, name, text, .{})) {
        .ok => |t| .{ .ok = t },
        .err => |e| .{ .err = e },
    };
}

/// Makes `want` (records) the content of the project file in `root`; why not, or null.
pub fn write(io: Io, a: Allocator, root: []const u8, want: []const u8) Allocator.Error!?[]const u8 {
    const path = try find(io, a, root) orelse try std.fs.path.join(a, &.{ root, FILE });
    if (!std.mem.endsWith(u8, path, ".lua")) return fs.writeAtomic(io, a, path, want);
    const old = switch (try fs.read(io, a, path)) {
        .ok => |b| b,
        .err => lua_edit.NEW,
    };
    return switch (try change(a, old, want)) {
        .ok => |text| fs.writeAtomic(io, a, path, text),
        .err => |e| e,
    };
}

/// The Lua text `old` with the rows of `want` (records).
pub fn change(a: Allocator, old: []const u8, want: []const u8) Allocator.Error!Res([]const u8) {
    const have = switch (try records(a, FILE, old)) {
        .ok => |t| t,
        .err => |e| return .{ .err = e },
    };
    const from = try lua_edit.rowsOf(a, have);
    const to = try lua_edit.rowsOf(a, want);
    const text = try lua_edit.apply(a, old, from, to);
    const got: ?lua_edit.Rows = switch (try records(a, FILE, text)) {
        .ok => |t| try lua_edit.rowsOf(a, t),
        .err => null,
    };
    if (got) |g| if (g.eql(to)) return .{ .ok = text };
    const rows = try lua_edit.missing(a, from, to);
    return .{ .err = try std.fmt.allocPrint(a, FILE ++ " computes its rows, so it was left as " ++
        "it is: put these in it by hand: {s}", .{rows}) };
}
