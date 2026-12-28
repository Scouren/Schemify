//! The recent-files list: ≤ `RECENT_MAX` absolute paths, most recent first, no duplicates. Its
//! file, `<state dir>/recent`, has the config syntax: `schemify 1 config` and one
//! `set recent.<i> <path>` per entry. This module is the list and its text codec; reading and
//! writing the file is `interactor/platform`'s.
//!
//! The paths are `gpa`-owned. `load` never fails on bad bytes (state is optional: an
//! unparsable file is an empty list); allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");

/// Entries kept (xschem keeps 10).
pub const RECENT_MAX = 10;
/// The list's file name inside the state directory.
pub const FILE = "recent";

/// The recent-files list.
pub const Recent = struct {
    paths: std.ArrayList([]u8) = .empty,

    /// Frees the paths.
    pub fn deinit(r: *Recent, gpa: Allocator) void {
        assert(r.paths.items.len <= RECENT_MAX);
        for (r.paths.items) |p| gpa.free(p);
        r.paths.deinit(gpa);
        r.* = undefined;
    }

    /// Replaces the list with the one `bytes` holds: the `set recent.<i>` records sorted by
    /// `i`, the first `RECENT_MAX`. Bytes that do not parse give an empty list.
    pub fn load(r: *Recent, gpa: Allocator, scratch: Allocator, bytes: []const u8) !void {
        assert(bytes.len < 1 << 30);
        r.clear(gpa);
        var diags: std.ArrayList(format.Diagnostic) = .empty;
        var d = format.parse(scratch, bytes, &diags) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => return,
        };
        const Entry = struct { i: usize, path: []const u8 };
        var found: std.ArrayList(Entry) = .empty;
        for (1..d.recordCount()) |row| {
            const rec: u32 = @intCast(row);
            if (d.recordKind(rec) != .set) continue;
            const key = d.field(rec, 0) orelse continue;
            if (!std.mem.startsWith(u8, key, "recent.")) continue;
            const i = parseIndex(key["recent.".len..]) orelse continue;
            const path = d.field(rec, 1) orelse continue;
            try found.append(scratch, .{ .i = i, .path = path });
        }
        std.mem.sort(Entry, found.items, {}, struct {
            fn lt(_: void, a: Entry, b: Entry) bool {
                return a.i < b.i;
            }
        }.lt);
        for (found.items[0..@min(found.items.len, RECENT_MAX)]) |e| {
            try r.paths.append(gpa, try gpa.dupe(u8, e.path));
        }
        d.deinit(scratch);
        assert(r.paths.items.len <= RECENT_MAX);
    }

    /// Moves `path` to the front (dropping an older copy and the oldest past `RECENT_MAX`).
    pub fn push(r: *Recent, gpa: Allocator, path: []const u8) Allocator.Error!void {
        assert(r.paths.items.len <= RECENT_MAX);
        const own = try gpa.dupe(u8, path);
        errdefer gpa.free(own);
        try r.paths.ensureUnusedCapacity(gpa, 1);
        r.remove(gpa, path);
        r.paths.insertAssumeCapacity(0, own);
        assert(r.paths.items.len <= RECENT_MAX + 1);
        while (r.paths.items.len > RECENT_MAX) gpa.free(r.paths.pop().?);
        assert(r.paths.items.len <= RECENT_MAX);
    }

    /// Removes `path` (a deleted cell, a file that no longer exists).
    pub fn remove(r: *Recent, gpa: Allocator, path: []const u8) void {
        assert(r.paths.items.len <= RECENT_MAX + 1);
        var i: usize = 0;
        while (i < r.paths.items.len) {
            if (std.mem.eql(u8, r.paths.items[i], path)) {
                gpa.free(r.paths.orderedRemove(i));
            } else i += 1;
        }
        assert(i == r.paths.items.len);
    }

    /// The list as file text (caller frees).
    pub fn text(r: *const Recent, gpa: Allocator) Allocator.Error![]u8 {
        assert(r.paths.items.len <= RECENT_MAX);
        var d = try format.Document.init(gpa, .config);
        defer d.deinit(gpa);
        var key: [32]u8 = undefined;
        for (r.paths.items[0..@min(r.paths.items.len, RECENT_MAX)], 0..) |p, i| {
            _ = try d.beginRecord(gpa, .set);
            // `recent.<i>` with i < RECENT_MAX fits the buffer.
            const name = std.fmt.bufPrint(&key, "recent.{d}", .{i}) catch return error.OutOfMemory;
            try d.pushField(gpa, name);
            try d.pushField(gpa, p);
        }
        const out = try format.write(gpa, &d);
        assert(std.mem.startsWith(u8, out, "schemify 1 config\n"));
        return out;
    }

    fn clear(r: *Recent, gpa: Allocator) void {
        assert(r.paths.items.len <= RECENT_MAX);
        for (r.paths.items) |p| gpa.free(p);
        r.paths.clearRetainingCapacity();
        assert(r.paths.items.len == 0);
    }
};

/// Rust's `usize::from_str`: an optional `+`, then decimal digits only.
fn parseIndex(s: []const u8) ?usize {
    assert(s.len < 1 << 20);
    assert(@bitSizeOf(usize) >= 32);
    const digits = if (s.len > 0 and s[0] == '+') s[1..] else s;
    if (digits.len == 0) return null;
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(usize, digits, 10) catch null;
}
