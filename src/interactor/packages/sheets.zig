//! The files a package describes itself with, as the record text their readers take. A package
//! writes them in Lua, all in one folder:
//!
//!     config/plugin.lua    what it is and what it may do (it alone is required)
//!     config/programs.lua  the programs it offers
//!     config/tools.lua     the tools its child answers
//!     config/tab.lua       its marketplace page
//!     config/theme.lua     the look of a theme, which holds nothing else
//!     config/themes/*.lua  or many of them, each named as its file is
//!     config/skill.md      what the agent is told of it
//!
//! `config/plugin.lua` names none of the others: being there is enough. A package of before has
//! `schemify.project` at its top and `.records` files where that says; both are read here.
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const sheet = @import("../../entity/config/config.zig").sheet;
const platform = @import("../platform/platform.zig");

const Res = platform.Res;

const FOLDER = "config";
/// The manifest in Lua, and the one of before.
pub const PLUGIN = FOLDER ++ "/plugin.lua";
/// The folder in `config/` of a package that has more than one theme.
pub const THEMES = "themes";
pub const PROJECT = "schemify.project";

/// The record text of the package file `path`, a `kind`; why not, naming the file.
pub fn read(
    ctx: *const platform.Context,
    a: Allocator,
    kind: sheet.Kind,
    path: []const u8,
) Allocator.Error!Res([]const u8) {
    return readPicked(ctx, a, kind, path, "");
}

/// `read`; a page of the package's programs shows program `pick` ("" the first).
pub fn readPicked(
    ctx: *const platform.Context,
    a: Allocator,
    kind: sheet.Kind,
    path: []const u8,
    pick: []const u8,
) Allocator.Error!Res([]const u8) {
    assert(path.len > 0);
    const max: std.Io.Limit = .limited(sheet.TEXT_MAX);
    const text = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, a, max) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .err = try platform.fail(a, path, e) },
    };
    if (!std.mem.endsWith(u8, path, ".lua")) return .{ .ok = text };
    const dir = std.fs.path.dirname(path) orelse ".";
    var beside: sheet.Beside = .{ .pick = pick };
    if (kind == .tab) {
        const programs = try platform.fs.read(ctx.io, a, try at(a, dir, "programs.lua"));
        if (programs == .ok) beside.programs_text = programs.ok;
    }
    if (kind == .plugin) inline for (.{ "tools", "programs", "tab", "theme" }) |f| {
        @field(beside, f) = platform.fs.exists(ctx.io, try at(a, dir, f ++ ".lua"));
    };
    if (kind == .plugin) beside.themes = platform.fs.isDir(ctx.io, try at(a, dir, THEMES));
    if (kind == .plugin) beside.skill = platform.fs.exists(ctx.io, try at(a, dir, "skill.md"));
    return switch (try sheet.records(a, kind, std.fs.path.basename(path), text, beside)) {
        .ok => |t| .{ .ok = t },
        // The message starts with the file's name: its folder goes in front.
        .err => |e| .{ .err = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, e }) },
    };
}

fn at(a: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(a, &.{ dir, name });
}

/// The manifest file of the package in `dir`: the Lua one when it is there.
pub fn manifestPath(
    ctx: *const platform.Context,
    a: Allocator,
    dir: []const u8,
) Allocator.Error![]const u8 {
    assert(dir.len > 0);
    const lua = try at(a, dir, PLUGIN);
    return if (platform.fs.exists(ctx.io, lua)) lua else at(a, dir, PROJECT);
}

/// The package's folder, from the path of one of its config files: what the file names is there.
pub fn rootOf(path: []const u8) []const u8 {
    const dir = std.fs.path.dirname(path) orelse ".";
    if (!std.mem.endsWith(u8, path, ".lua")) return dir;
    return if (std.mem.eql(u8, std.fs.path.basename(dir), FOLDER))
        std.fs.path.dirname(dir) orelse "."
    else
        dir;
}
