//! Neovim-style `stdpath` directories: the environment and the OS layout -> one absolute directory
//! path. Pure: the caller passes the variables (`DirEnv`); reading the process environment is the
//! interactor's. Failure: a refusal text naming the variable.

const std = @import("std");
const assert = std.debug.assert;

/// A value or the refusal text (the same shape as `config.table.Res`).
pub fn Res(comptime T: type) type {
    return union(enum) { ok: T, err: []const u8 };
}

/// Which directory.
pub const Dir = enum { config, data, state, cache };

/// The directory layout to apply.
pub const Os = enum {
    /// Linux, macOS and the BSDs: XDG, also on macOS.
    unix,
    /// `%LOCALAPPDATA%`.
    windows,
};

/// The default app name; `SCHEMIFY_APPNAME` replaces it.
pub const APP = "schemify";

/// The variables `stdpath` reads (null = unset).
pub const DirEnv = struct {
    SCHEMIFY_APPNAME: ?[]const u8 = null,
    XDG_CONFIG_HOME: ?[]const u8 = null,
    XDG_DATA_HOME: ?[]const u8 = null,
    XDG_STATE_HOME: ?[]const u8 = null,
    XDG_CACHE_HOME: ?[]const u8 = null,
    HOME: ?[]const u8 = null,
    LOCALAPPDATA: ?[]const u8 = null,
    TEMP: ?[]const u8 = null,
    USERPROFILE: ?[]const u8 = null,
};

/// The directory `dir` under layout `os`: an absolute path in `arena`, or the refusal.
pub fn stdpath(arena: std.mem.Allocator, dir: Dir, os: Os, env: DirEnv) !Res([]const u8) {
    var app: []const u8 = APP;
    if (env.SCHEMIFY_APPNAME) |a| if (a.len != 0) {
        if (!isSegment(a)) return .{
            .err = try std.fmt.allocPrint(
                arena,
                "SCHEMIFY_APPNAME `{s}` is not one plain path segment",
                .{a},
            ),
        };
        app = a;
    };
    assert(isSegment(app));
    const sep: u8 = if (os == .windows) '\\' else '/';
    const xdg = switch (dir) {
        .config => env.XDG_CONFIG_HOME,
        .data => env.XDG_DATA_HOME,
        .state => env.XDG_STATE_HOME,
        .cache => env.XDG_CACHE_HOME,
    };
    if (xdg) |b| if (isAbsolute(b, os)) return .{ .ok = try join(arena, b, app, "", sep) };
    const Pick = struct { []const u8, ?[]const u8, []const u8, []const u8 };
    const pick: Pick = if (os == .windows) switch (dir) {
        .config => .{ "LOCALAPPDATA", env.LOCALAPPDATA, "", "" },
        .data, .state => .{ "LOCALAPPDATA", env.LOCALAPPDATA, "", "-data" },
        .cache => .{ "TEMP", env.TEMP, "", "" },
    } else switch (dir) {
        .config => .{ "HOME", env.HOME, ".config", "" },
        .data => .{ "HOME", env.HOME, ".local/share", "" },
        .state => .{ "HOME", env.HOME, ".local/state", "" },
        .cache => .{ "HOME", env.HOME, ".cache", "" },
    };
    const raw = pick[1] orelse "";
    if (!isAbsolute(raw, os)) return .{
        .err = try std.fmt.allocPrint(arena, "{s} is not set to an absolute path", .{pick[0]}),
    };
    const base = if (pick[2].len == 0) raw else try join(arena, raw, pick[2], "", sep);
    const path = try join(arena, base, app, pick[3], sep);
    assert(isAbsolute(path, os));
    return .{ .ok = path };
}

/// One path segment of `A–Z a–z 0–9 . _ -`, not `.` or `..`.
fn isSegment(s: []const u8) bool {
    assert(s.len != 0);
    for (s) |b| {
        if (!std.ascii.isAlphanumeric(b) and b != '.' and b != '_' and b != '-') return false;
    }
    return !std.mem.eql(u8, s, ".") and !std.mem.eql(u8, s, "..");
}

fn isAbsolute(p: []const u8, os: Os) bool {
    if (os == .windows) {
        if (std.mem.startsWith(u8, p, "\\\\")) return true;
        const sep = p.len >= 3 and (p[2] == '\\' or p[2] == '/');
        return sep and std.ascii.isAlphabetic(p[0]) and p[1] == ':';
    }
    return std.mem.startsWith(u8, p, "/");
}

/// `base` without trailing separators, one `sep`, then `rest ++ suffix`.
fn join(
    arena: std.mem.Allocator,
    base: []const u8,
    rest: []const u8,
    suffix: []const u8,
    sep: u8,
) ![]const u8 {
    assert(rest.len != 0);
    assert(rest[0] != '/');
    assert(rest[0] != '\\');
    const b = std.mem.trimEnd(u8, base, "/\\");
    return std.fmt.allocPrint(arena, "{s}{c}{s}{s}", .{ b, sep, rest, suffix });
}

fn expectAt(dir: Dir, os: Os, env: DirEnv, want: []const u8) !void {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    try std.testing.expectEqualStrings(want, (try stdpath(a.allocator(), dir, os, env)).ok);
}

fn expectErr(dir: Dir, os: Os, env: DirEnv, needle: []const u8) !void {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const e = (try stdpath(a.allocator(), dir, os, env)).err;
    try std.testing.expect(std.mem.indexOf(u8, e, needle) != null);
}

test "the spec table" {
    const home: DirEnv = .{ .HOME = "/home/u" };
    try expectAt(.config, .unix, home, "/home/u/.config/schemify");
    try expectAt(.data, .unix, home, "/home/u/.local/share/schemify");
    try expectAt(.state, .unix, home, "/home/u/.local/state/schemify");
    try expectAt(.cache, .unix, home, "/home/u/.cache/schemify");
    const win: DirEnv = .{ .LOCALAPPDATA = "C:\\Users\\u\\AppData\\Local", .TEMP = "C:\\Temp" };
    try expectAt(.config, .windows, win, "C:\\Users\\u\\AppData\\Local\\schemify");
    try expectAt(.data, .windows, win, "C:\\Users\\u\\AppData\\Local\\schemify-data");
    try expectAt(.state, .windows, win, "C:\\Users\\u\\AppData\\Local\\schemify-data");
    try expectAt(.cache, .windows, win, "C:\\Temp\\schemify");
}

test "xdg and appname override" {
    const e: DirEnv = .{
        .HOME = "/home/u",
        .XDG_CONFIG_HOME = "/cfg/",
        .XDG_DATA_HOME = "relative/ignored",
        .SCHEMIFY_APPNAME = "schemify-dev",
    };
    try expectAt(.config, .unix, e, "/cfg/schemify-dev");
    try expectAt(.data, .unix, e, "/home/u/.local/share/schemify-dev");
    const w: DirEnv = .{
        .LOCALAPPDATA = "C:\\L",
        .XDG_CONFIG_HOME = "D:\\dot",
        .SCHEMIFY_APPNAME = "x",
    };
    try expectAt(.config, .windows, w, "D:\\dot\\x");
    try expectAt(.data, .windows, w, "C:\\L\\x-data");
    try expectAt(.config, .unix, .{ .HOME = "/h", .SCHEMIFY_APPNAME = "" }, "/h/.config/schemify");
}

test "refusals name the variable" {
    for ([_][]const u8{ "..", ".", "a/b", "a\\b", "/abs", "sp ace" }) |bad| {
        try expectErr(
            .config,
            .unix,
            .{ .HOME = "/h", .SCHEMIFY_APPNAME = bad },
            "SCHEMIFY_APPNAME",
        );
    }
    try expectErr(.config, .unix, .{}, "HOME");
    try expectErr(.config, .unix, .{ .HOME = "rel" }, "HOME");
    try expectErr(.cache, .windows, .{ .LOCALAPPDATA = "C:\\L" }, "TEMP");
}
