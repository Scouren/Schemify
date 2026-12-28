//! Project files as the report readers see them: paths are project-relative with `/`. The person's
//! side reads the project as it is; the agent's side passes `refused`, project-relative prefixes
//! (the kit paths) that read as missing, list as empty and refuse with a text, so a reader never
//! sees kit text.
//!
//! Helpers shared by the readers: `newest` (by modification time, then name), `text` (lossy
//! UTF-8, empty when unreadable).
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per run or report, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const text_mod = @import("../../entity/text/text.zig");
const platform = @import("../platform/platform.zig");

/// Files directly in one directory taken at most by `list`.
pub const LIST_FILES_MAX: usize = 1 << 16;

/// A project as the readers see it.
pub const Files = struct {
    io: Io,
    /// The project's absolute directory.
    root: []const u8,
    /// Project-relative prefixes never read (the harness's kit paths).
    refused: []const []const u8 = &.{},

    /// The bytes of `rel`, or `{rel}: {why}`.
    pub fn read(f: Files, a: Allocator, rel: []const u8) Allocator.Error!platform.Res([]u8) {
        assert(f.root.len > 0);
        assert(rel.len > 0);
        if (f.isRefused(rel)) return .{ .err = try std.fmt.allocPrint(
            a,
            "{s}: a kit file is not read",
            .{rel},
        ) };
        const path = try f.abs(a, rel);
        const bytes = Io.Dir.cwd().readFileAlloc(f.io, path, a, .unlimited) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .err = try platform.fail(a, rel, e) },
        };
        return .{ .ok = bytes };
    }

    /// The regular files directly in `dir`, as `<dir>/<name>`, sorted bytewise (at most
    /// `LIST_FILES_MAX`); empty for a refused, missing or unreadable directory. Names that
    /// are not UTF-8 are skipped.
    pub fn list(f: Files, a: Allocator, dir: []const u8) Allocator.Error![]const []const u8 {
        assert(dir.len > 0);
        if (f.isRefused(dir)) return &.{};
        const trimmed = std.mem.trimEnd(u8, dir, "/");
        var d = Io.Dir.cwd().openDir(
            f.io,
            try f.abs(a, dir),
            .{ .iterate = true },
        ) catch return &.{};
        defer d.close(f.io);
        var out: std.ArrayList([]const u8) = .empty;
        var it = d.iterate();
        // Bounded by LIST_FILES_MAX and the directory's entries.
        while (out.items.len < LIST_FILES_MAX) {
            const e = (it.next(f.io) catch break) orelse break;
            if (!std.unicode.utf8ValidateSlice(e.name)) continue;
            const file = e.kind == .file or (e.kind != .directory and isFile(f.io, d, e.name));
            if (!file) continue;
            try out.append(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ trimmed, e.name }));
        }
        std.mem.sortUnstable([]const u8, out.items, {}, lessBytes);
        assert(out.items.len <= LIST_FILES_MAX);
        return out.items;
    }

    /// The modification time of `rel` (ns since the epoch); null when refused or missing.
    pub fn mtime(f: Files, a: Allocator, rel: []const u8) Allocator.Error!?i96 {
        assert(f.root.len > 0);
        assert(rel.len > 0);
        if (f.isRefused(rel)) return null;
        const st = Io.Dir.cwd().statFile(f.io, try f.abs(a, rel), .{}) catch return null;
        return st.mtime.nanoseconds;
    }

    /// `rel` as text (lossy UTF-8, as Rust's `from_utf8_lossy`); empty when refused or
    /// unreadable (a check then finds nothing).
    pub fn text(f: Files, a: Allocator, rel: []const u8) Allocator.Error![]const u8 {
        assert(rel.len > 0);
        assert(f.root.len > 0);
        const bytes = switch (try f.read(a, rel)) {
            .ok => |b| b,
            .err => return "",
        };
        if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
        var out: std.ArrayList(u8) = .empty;
        try text_mod.utf8.appendLossy(a, bytes, &out);
        assert(out.items.len >= bytes.len);
        return out.items;
    }

    /// The newest file directly in `dir` whose name ends with one of `suffixes`: the
    /// greatest (mtime, name), an unknown mtime counting as the epoch.
    pub fn newest(
        f: Files,
        a: Allocator,
        dir: []const u8,
        suffixes: []const []const u8,
    ) Allocator.Error!?[]const u8 {
        assert(suffixes.len > 0);
        var best: ?[]const u8 = null;
        var best_t: i96 = 0;
        for (try f.list(a, dir)) |rel| {
            if (!endsWithAny(rel, suffixes)) continue;
            const t = try f.mtime(a, rel) orelse 0;
            const later = if (best) |b|
                t > best_t or (t == best_t and std.mem.order(u8, rel, b) == .gt)
            else
                true;
            if (later) {
                best = rel;
                best_t = t;
            }
        }
        assert(best == null or best.?.len > dir.len);
        return best;
    }

    fn abs(f: Files, a: Allocator, rel: []const u8) Allocator.Error![]const u8 {
        assert(f.root.len > 0);
        return std.fmt.allocPrint(a, "{s}/{s}", .{ f.root, rel });
    }

    fn isRefused(f: Files, rel: []const u8) bool {
        assert(f.refused.len < 1 << 16);
        for (f.refused) |p| if (std.mem.startsWith(u8, rel, p)) return true;
        return false;
    }
};

/// Whether `s` ends with one of `suffixes`.
fn endsWithAny(s: []const u8, suffixes: []const []const u8) bool {
    for (suffixes) |x| if (std.mem.endsWith(u8, s, x)) return true;
    return false;
}

fn isFile(io: Io, d: Io.Dir, name: []const u8) bool {
    assert(name.len > 0);
    const st = d.statFile(io, name, .{}) catch return false;
    return st.kind == .file;
}

fn lessBytes(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}
