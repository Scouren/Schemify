//! What Restore takes back besides stages: the settings the agent set (`settings.set`: key, scope,
//! old literal) and the files the person accepted (`file.stage`, `config.stage`: path and old
//! bytes). The door journals each change as it is written; a turn's checkpoint keeps `mark` (the
//! journal's length at the turn's start) and `restoreTo` reverts, newest first, everything after
//! it. It never undoes what the person changed since: a setting or file that no longer holds what
//! the agent wrote is kept and said so. An install, update or removal leaves a note naming the tool
//! that reverses it.
// ponytail: the journal lives in memory for the session and keeps at most `MAX` entries (the
// oldest are dropped); old file bytes move to an artifact store
// when a session needs Restore across a restart.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../../entity/config/config.zig");
const platform = @import("../../platform/platform.zig");
const call_mod = @import("call.zig");
const Harness = call_mod.Harness;

/// Changes the journal holds.
pub const MAX = 64;

/// One journalled change (strings owned by the harness's allocator).
pub const Entry = union(enum) {
    /// A setting the agent set: the literal before (null = unset) and the one stored after.
    setting: struct { key: []u8, scope: config.settings.Scope, old: ?[]u8, now: ?[]u8 },
    /// A file written on the person's accept: its bytes before (null = it did not exist),
    /// and a hash of what was written (a later edit by hand makes them differ).
    file: struct { abs: []u8, rel: []u8, old: ?[]u8, wrote: u64 },
    /// Something Restore cannot undo, and what reverses it.
    note: []u8,
};

/// The journal's length: a checkpoint's `mark`.
pub fn mark(h: *const Harness) usize {
    return h.undos.items.len;
}

/// Journals that `settings.set` changed `key` of `scope` from `old` to `now`.
pub fn recordSetting(
    h: *Harness,
    scope: config.settings.Scope,
    key: []const u8,
    old: ?[]const u8,
    now: ?[]const u8,
) Allocator.Error!void {
    assert(key.len > 0);
    const e: Entry = .{ .setting = .{
        .key = try h.gpa.dupe(u8, key),
        .scope = scope,
        .old = if (old) |o| try h.gpa.dupe(u8, o) else null,
        .now = if (now) |n| try h.gpa.dupe(u8, n) else null,
    } };
    try push(h, e);
}

/// What a file held before the agent's write.
pub const Old = union(enum) { absent, bytes: []const u8, unreadable };

/// Bytes of an old file the journal keeps.
const OLD_MAX: usize = 1 << 20;

/// A GDS receipt hashes the input that the geometry viewer can compare, up to 64 MiB.
pub fn isGds(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    return std.ascii.eqlIgnoreCase(ext, ".gds") or std.ascii.eqlIgnoreCase(ext, ".gdsii");
}

/// The file at `abs` as shown on its card, read again before it is overwritten.
pub fn readOld(io: std.Io, a: Allocator, abs: []const u8) Allocator.Error!Old {
    assert(abs.len > 0);
    const lim: std.Io.Limit = .limited(if (isGds(abs)) 64 << 20 else OLD_MAX);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, abs, a, lim) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return .absent,
        else => return .unreadable,
    };
    return .{ .bytes = bytes };
}

/// A hash of what a file holds: 0 when there is none, 1 when it is unreadable or over the
/// applicable review limit.
pub fn baseOf(old: Old) u64 {
    return switch (old) {
        .absent => 0,
        .unreadable => 1,
        .bytes => |b| blk: {
            var d: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(b, &d, .{});
            break :blk @max(std.mem.readInt(u64, d[0..8], .little), 2);
        },
    };
}

/// Journals that `abs` (shown as `rel`) was written with `text`; `old` is what it held.
pub fn recordFile(
    h: *Harness,
    abs: []const u8,
    rel: []const u8,
    old: Old,
    text: []const u8,
) Allocator.Error!void {
    assert(abs.len > 0);
    if (old == .unreadable or (old == .bytes and old.bytes.len > OLD_MAX)) {
        return recordNote(h, "file", rel, "its old bytes were too large or unreadable to keep");
    }
    const e: Entry = .{ .file = .{
        .abs = try h.gpa.dupe(u8, abs),
        .rel = try h.gpa.dupe(u8, rel),
        .old = if (old == .bytes) try h.gpa.dupe(u8, old.bytes) else null,
        .wrote = std.hash.Wyhash.hash(0, text),
    } };
    try push(h, e);
}

/// Journals that a call of `tool` for `what` cannot be undone, and `how` reverses it.
pub fn recordNote(
    h: *Harness,
    tool: []const u8,
    what: []const u8,
    how: []const u8,
) Allocator.Error!void {
    const text = try std.fmt.allocPrint(h.gpa, "{s} {s}: not undone; {s}", .{ tool, what, how });
    try push(h, .{ .note = text });
}

/// The tool that reverses an install-effect row, for the note.
pub fn reverseOf(tool: []const u8) ?[]const u8 {
    const rows = [_][2][]const u8{
        .{ "store.install", "store.remove takes it away" },
        .{ "store.remove", "store.install brings it back" },
        .{ "store.update", "store.install with the old version goes back" },
        .{ "packages.enable", "packages.enable with the opposite state" },
    };
    for (rows) |r| if (std.mem.eql(u8, r[0], tool)) return r[1];
    return null;
}

/// Reverts every change after journal length `at`, newest first, and appends one line each
/// to `said`. The journal is then `at` long.
pub fn restoreTo(
    h: *Harness,
    a: Allocator,
    at: usize,
    said: *std.ArrayList(u8),
) Allocator.Error!void {
    const stop = @min(at, h.undos.items.len);
    // Bounded: the journal holds at most `MAX`.
    while (h.undos.items.len > stop) {
        const e = h.undos.pop().?;
        defer free(h.gpa, e);
        try revert(h, a, e, said);
    }
    assert(h.undos.items.len == stop);
}

/// Frees every entry.
pub fn deinit(h: *Harness) void {
    for (h.undos.items) |e| free(h.gpa, e);
    h.undos.deinit(h.gpa);
}

fn push(h: *Harness, e: Entry) Allocator.Error!void {
    if (h.undos.items.len == MAX) free(h.gpa, h.undos.orderedRemove(0));
    try h.undos.append(h.gpa, e);
    assert(h.undos.items.len <= MAX);
}

fn free(gpa: Allocator, e: Entry) void {
    switch (e) {
        .setting => |s| {
            gpa.free(s.key);
            if (s.old) |o| gpa.free(o);
            if (s.now) |n| gpa.free(n);
        },
        .file => |f| {
            gpa.free(f.abs);
            gpa.free(f.rel);
            if (f.old) |o| gpa.free(o);
        },
        .note => |n| gpa.free(n),
    }
}

fn same(x: ?[]const u8, y: ?[]const u8) bool {
    if (x == null or y == null) return x == null and y == null;
    return std.mem.eql(u8, x.?, y.?);
}

fn revert(h: *Harness, a: Allocator, e: Entry, said: *std.ArrayList(u8)) Allocator.Error!void {
    switch (e) {
        .note => |n| try said.print(a, "{s}\n", .{n}),
        .setting => |s| try revertSetting(h, a, s, said),
        .file => |f| try revertFile(h, a, f, said),
    }
}

fn revertSetting(
    h: *Harness,
    a: Allocator,
    s: anytype,
    said: *std.ArrayList(u8),
) Allocator.Error!void {
    const cfg = h.ports.config orelse {
        return said.print(a, "{s}: not restored (no config)\n", .{s.key});
    };
    const cur = cfg.settings[@backingInt(s.scope)].get(s.key);
    if (!same(cur, s.now)) {
        return said.print(a, "{s}: kept (changed since the agent set it)\n", .{s.key});
    }
    if (try cfg.setSetting(s.scope, s.key, s.old, a)) |why| {
        return said.print(a, "{s}: not restored ({s})\n", .{ s.key, why });
    }
    if (try @import("config.zig").persistSettings(h, a, s.scope, s.key)) |why| {
        return said.print(a, "{s}: not restored ({s})\n", .{ s.key, why });
    }
    try said.print(a, "{s}: restored to {s}\n", .{ s.key, s.old orelse "(unset)" });
}

fn revertFile(
    h: *Harness,
    a: Allocator,
    f: anytype,
    said: *std.ArrayList(u8),
) Allocator.Error!void {
    const io = (h.ports.ctx orelse return).io;
    const cur = switch (try platform.fs.read(io, a, f.abs)) {
        .ok => |b| b,
        .err => return said.print(a, "{s}: kept (gone since the agent wrote it)\n", .{f.rel}),
    };
    if (std.hash.Wyhash.hash(0, cur) != f.wrote) {
        return said.print(a, "{s}: kept (changed since the agent wrote it)\n", .{f.rel});
    }
    if (f.old) |bytes| {
        if (try platform.fs.writeAtomic(io, a, f.abs, bytes)) |why| {
            return said.print(a, "{s}: not restored ({s})\n", .{ f.rel, why });
        }
    } else std.Io.Dir.cwd().deleteFile(io, f.abs) catch |err| {
        return said.print(a, "{s}: not removed ({t})\n", .{ f.rel, err });
    };
    if (std.mem.eql(u8, std.fs.path.basename(f.abs), "init.lua")) h.config_writes +%= 1;
    try said.print(a, "{s}: {s}\n", .{ f.rel, if (f.old == null) "removed" else "put back" });
}
