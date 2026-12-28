//! Local crash reports on disk: a report text (`crash_scrub.report`) →
//! `<state>/crashes/<unix-ms>.txt`, at most `REPORTS_MAX` kept, and the one-time notice the next
//! start shows. Nothing is ever sent anywhere.
//!
//! The panic hook itself is the binary's: it calls `crash_scrub.report` and then `save` with the
//! state directory it was given. Errors are the texts: the OS text alone (no path), or
//! `no free report name`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("../platform/platform.zig");
const Res = platform.Res;

/// Reports kept; the oldest go first.
pub const REPORTS_MAX = 20;
/// The reports' directory inside the state directory.
pub const DIR = "crashes";
/// The file naming the newest report until the next start has told the user.
const NOTICE_FILE = "unseen";
/// Report names tried after a taken one (`<ms>`, `<ms+1>`, …).
pub const NAMES_MAX = 16;

const cwd = Io.Dir.cwd();

/// Writes `text` as `<dir>/<ms>.txt` (the next free millisecond if taken), names it in the
/// notice file, and deletes the oldest reports past `REPORTS_MAX`. The report's path, in `a`.
// tidy: allow-fn(allocation-in-loop, io-call-in-loop) at most 16 names tried, once per crash
pub fn save(
    io: Io,
    a: Allocator,
    dir: []const u8,
    ms: u64,
    text: []const u8,
) Allocator.Error!Res([]const u8) {
    assert(dir.len > 0);
    assert(ms <= std.math.maxInt(u64) - NAMES_MAX);
    cwd.createDirPath(io, dir) catch |e| return .{ .err = platform.osText(e) };
    const path = for (0..NAMES_MAX) |n| {
        const p = try std.fmt.allocPrint(a, "{s}/{d}.txt", .{ dir, ms + n });
        const f = cwd.createFile(io, p, .{ .exclusive = true }) catch continue;
        defer f.close(io);
        f.writeStreamingAll(io, text) catch |e| return .{ .err = platform.osText(e) };
        break p;
    } else return .{ .err = "no free report name" };
    // A notice that cannot be written only means the next start says nothing.
    const notice = try std.fmt.allocPrint(a, "{s}/" ++ NOTICE_FILE, .{dir});
    _ = try platform.fs.writeAtomic(io, a, notice, path);
    if (try prune(io, a, dir)) |e| return .{ .err = e };
    assert(platform.fs.exists(io, path));
    return .{ .ok = path };
}

/// The newest report if the user has not been told about it yet, and marks it told: the
/// next start says "Schemify crashed last time" once. The path is in `a`.
pub fn takeNotice(io: Io, a: Allocator, dir: []const u8) Allocator.Error!?[]const u8 {
    assert(dir.len > 0);
    const notice = try std.fmt.allocPrint(a, "{s}/" ++ NOTICE_FILE, .{dir});
    const path = switch (try platform.fs.read(io, a, notice)) {
        .ok => |b| b,
        .err => return null,
    };
    _ = try platform.fs.remove(io, a, notice);
    assert(!platform.fs.exists(io, notice));
    if (path.len == 0 or !std.unicode.utf8ValidateSlice(path)) return null;
    const st = cwd.statFile(io, path, .{}) catch return null;
    return if (st.kind == .file) path else null;
}

/// Deletes the oldest `<n>.txt` reports in `dir` past `REPORTS_MAX`: null, or the OS text.
// tidy: allow-fn(allocation-in-loop) a few paths per crash, in the caller's arena
fn prune(io: Io, a: Allocator, dir: []const u8) Allocator.Error!?[]const u8 {
    assert(dir.len > 0);
    var d = cwd.openDir(io, dir, .{ .iterate = true }) catch |e| return platform.osText(e);
    defer d.close(io);
    var stems: std.ArrayList(u64) = .empty;
    var it = d.iterate();
    // Bounded by the directory's entries.
    while (it.next(io) catch |e| return platform.osText(e)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".txt")) continue;
        const stem = entry.name[0 .. entry.name.len - 4];
        try stems.append(a, rustU64(stem) orelse continue);
    }
    std.mem.sortUnstable(u64, stems.items, {}, std.sort.asc(u64));
    const extra = stems.items.len -| REPORTS_MAX;
    for (stems.items[0..extra]) |old| {
        const p = try std.fmt.allocPrint(a, "{s}/{d}.txt", .{ dir, old });
        _ = try platform.fs.remove(io, a, p);
    }
    assert(extra <= stems.items.len);
    return null;
}

/// Rust's `str::parse::<u64>`: an optional `+`, then decimal digits only.
fn rustU64(s: []const u8) ?u64 {
    const digits = if (std.mem.startsWith(u8, s, "+")) s[1..] else s;
    if (digits.len == 0) return null;
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u64, digits, 10) catch null;
}
