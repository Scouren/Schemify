//! The app's update check: the manifest at a URL, fetched by `platform.http.get` (curl, the path
//! packages use), verified by `update.verify`, checked against the rollback mark in
//! `<state>/update.mark`, and told as one status-line message. Notify only: nothing is downloaded
//! or installed.
//!
//! The mark file holds `x.y.z\n`; a mark that cannot be read is no mark, one that cannot be written
//! only weakens the next rollback check. The mark's text is trimmed of ASCII whitespace (the file
//! is the app's own).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const update = @import("../../entity/update/manifest.zig");
const platform = @import("../platform/platform.zig");
const Res = platform.Res;
const Version = update.Version;

/// The rollback mark inside the state directory: the highest manifest version seen.
pub const MARK_FILE = "update.mark";

/// What is said where there is no manifest, and where nothing answered.
pub const NONE_YET = "no release is published yet";
pub const UNREACHED = "cannot reach the update server";

/// What a check found. A `Manifest` borrows its strings from the fetched text (in `a`).
pub const Found = union(enum) {
    /// A release newer than the running one.
    newer: update.Manifest,
    /// Nothing newer.
    current,
};

/// What one check asks.
pub const Query = struct {
    /// The manifest's URL (`update.stable_url`).
    url: []const u8,
    /// The keys a manifest must be signed with (`update.keys`).
    keys: []const update.Key,
    /// The state directory holding the mark; null: no mark.
    state: ?[]const u8,
    /// The running build's version.
    running: Version,
    /// Seconds since 1970.
    now: i64,
};

/// Fetches the stable manifest at `q.url`, verifies it against `q.keys` at `q.now`, refuses
/// one older than the mark in `q.state`, and keeps the new mark. Without a state directory
/// there is no mark, so only `q.running` bounds the offer. Texts are in `a`.
pub fn check(ctx: *const platform.Context, a: Allocator, q: Query) Allocator.Error!Res(Found) {
    assert(q.url.len > 0);
    const url = q.url;
    const keys = q.keys;
    const state = q.state;
    const running = q.running;
    const now = q.now;
    const text = switch (try platform.http.get(ctx, a, url, null)) {
        .ok => |b| b,
        .err => |e| {
            std.log.info("update check: {s}: {s}", .{ url, e });
            const none = std.mem.endsWith(u8, e, "404"); // curl's last word
            return .{ .err = if (none) NONE_YET else UNREACHED };
        },
    };
    if (text.len > update.text_max) return .{ .err = std.fmt.comptimePrint(
        "the manifest is over {d} bytes",
        .{update.text_max},
    ) };
    if (!std.unicode.utf8ValidateSlice(text)) return .{ .err = "the manifest is not UTF-8" };
    var why: update.Error = undefined;
    const m = update.verify(text, keys, .stable, now, &why) catch
        return .{ .err = try std.fmt.allocPrint(a, "{f}", .{why}) };
    const mark_path = if (state) |s| try std.fmt.allocPrint(a, "{s}/" ++ MARK_FILE, .{s}) else null;
    const mark = if (mark_path) |p| try readMark(ctx.io, a, p) else null;
    const d = update.decide(m, running, mark, &why) catch
        return .{ .err = try std.fmt.allocPrint(a, "{f}", .{why}) };
    if (mark_path) |p| {
        const line = try std.fmt.allocPrint(a, "{f}\n", .{d.mark});
        _ = try platform.fs.writeAtomic(ctx.io, a, p, line);
    }
    assert(mark == null or d.mark.order(mark.?) != .lt);
    return .{ .ok = if (d.offer) .{ .newer = m } else .current };
}

/// The status-line text for a check's result, in `a`.
pub fn message(a: Allocator, result: Res(Found), running: Version) Allocator.Error![]const u8 {
    const text = switch (result) {
        .ok => |f| switch (f) {
            .newer => |m| try std.fmt.allocPrint(
                a,
                "Schemify {f} is available: {s}",
                .{ m.version, m.notes },
            ),
            .current => try std.fmt.allocPrint(a, "Schemify {f} is up to date", .{running}),
        },
        .err => |e| try std.fmt.allocPrint(a, "No update: {s}", .{e}),
    };
    assert(text.len > 0);
    return text;
}

fn readMark(io: std.Io, a: Allocator, path: []const u8) Allocator.Error!?Version {
    assert(std.mem.endsWith(u8, path, MARK_FILE));
    assert(path.len > 0);
    const bytes = switch (try platform.fs.read(io, a, path)) {
        .ok => |b| b,
        .err => return null,
    };
    return Version.parse(std.mem.trim(u8, bytes, &std.ascii.whitespace));
}
