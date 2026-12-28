//! A package's on-demand skills: `skills/<name>/SKILL.md`, at most
//! `SKILLS_MAX` of them, each with its files. The manifest's `skill` line (the header the agent's
//! prompt always has) is their description, so a package with skills has one. `check` says what a
//! host would leave out: the host notes it at load, `plugin check` refuses it. Directories are
//! visited in name order. Allocation failure is the only error.
// tidy: allow-file(allocation-in-loop) cold, arena-backed: one package's few files

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const pk = @import("packages.zig");
const file = @import("../../entity/harness/harness.zig").skill_file;

/// The folder in a package.
const DIR = "skills";
/// Skills a package may have.
const SKILLS_MAX = file.PACK_MAX;
/// Files of one skill, and bytes of one such file.
const FILES_MAX = 64;
const BYTES_MAX = 256 << 10;

const Lines = std.ArrayList([]const u8);

/// Appends every problem of the skills of the package at `dir`, one line each; nothing for a
/// package without a `skills` folder. `header`: its manifest has a `skill` line.
pub fn check(
    ctx: *const pk.Context,
    a: Allocator,
    dir: []const u8,
    header: bool,
    out: *Lines,
) Allocator.Error!void {
    const path = try std.fs.path.join(a, &.{ dir, DIR });
    const names = try listed(ctx.io, a, path) orelse return;
    if (!header) try say(a, out, "", "the manifest needs a `skill` line: their description");
    if (names.len > SKILLS_MAX) try say(a, out, "", "over 16 skills");
    for (names[0..@min(names.len, SKILLS_MAX)]) |name| try one(ctx.io, a, path, name, out);
    assert(names.len <= NAMES_MAX);
}

fn one(io: Io, a: Allocator, path: []const u8, name: []const u8, out: *Lines) Allocator.Error!void {
    assert(name.len > 0);
    const dir = try std.fs.path.join(a, &.{ path, name });
    const md = try std.fs.path.join(a, &.{ dir, "SKILL.md" });
    const at = Io.Dir.cwd();
    const st = at.statFile(io, md, .{ .follow_symlinks = false }) catch
        return say(a, out, name, "not a folder with a SKILL.md");
    if (st.kind != .file) return say(a, out, name, "its SKILL.md is a link, or no file");
    if (st.size > file.TEXT_MAX) return say(a, out, name, "its SKILL.md is over 32 KiB");
    const text = at.readFileAlloc(io, md, a, .limited(file.TEXT_MAX + 1)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return say(a, out, name, "its SKILL.md cannot be read"),
    };
    if (!std.unicode.utf8ValidateSlice(text)) return say(a, out, name, "its SKILL.md is not UTF-8");
    const h = try file.parse(a, text);
    const why = file.wrong(name, h);
    if (why.len > 0) return say(a, out, name, why);
    if (h.body > file.HEAD_MAX) return say(a, out, name, "its front matter is over 8 KiB");
    if (h.name.len == 0 or h.about.len == 0) {
        return say(a, out, name, "its front matter needs `name` and `description`");
    }
    try files(io, a, dir, name, out);
}

/// The caps on what is beside a `SKILL.md`.
fn files(
    io: Io,
    a: Allocator,
    dir: []const u8,
    name: []const u8,
    out: *Lines,
) Allocator.Error!void {
    var dirs: Lines = .empty;
    try dirs.append(a, dir);
    var n: usize = 0;
    var next: usize = 0;
    // Bounded: each entry is counted, and the count is capped.
    while (next < dirs.items.len) : (next += 1) {
        const at = dirs.items[next];
        for (try listed(io, a, at) orelse continue) |e| {
            n += 1;
            if (n > FILES_MAX) return say(a, out, name, "over 64 files");
            const p = try std.fs.path.join(a, &.{ at, e });
            const st = Io.Dir.cwd().statFile(io, p, .{ .follow_symlinks = false }) catch continue;
            switch (st.kind) {
                .directory => try dirs.append(a, p),
                .file => if (st.size > BYTES_MAX) try say(a, out, name, "a file over 256 KiB"),
                else => try say(a, out, name, "a link: a skill's files are files"),
            }
        }
    }
    assert(next == dirs.items.len);
}

/// Entries of one folder looked at.
const NAMES_MAX = 256;

/// The names in `path` in order, hidden ones left out; null when it is no folder.
fn listed(io: Io, a: Allocator, path: []const u8) Allocator.Error!?[]const []const u8 {
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var names: Lines = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (names.items.len == NAMES_MAX) break;
        if (e.name[0] == '.') continue;
        try names.append(a, try a.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.less);
    return names.items;
}

fn say(a: Allocator, out: *Lines, name: []const u8, why: []const u8) Allocator.Error!void {
    assert(why.len > 0);
    // A name is the package's: its control bytes do not reach a terminal.
    const shown = try a.dupe(u8, name);
    for (shown) |*c| if (c.* < ' ' or c.* == 127) {
        c.* = '?';
    };
    const slash = if (name.len > 0) "/" else "";
    try out.append(a, try std.fmt.allocPrint(a, DIR ++ "{s}{s}: {s}", .{ slash, shown, why }));
}
