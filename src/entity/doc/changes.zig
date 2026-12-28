//! Row writes of one document -> its change log, read back as `Change` rows since a consumer's
//! `Cursor`. Every row write the edit primitives make is logged in order, so a presenter follows an
//! edit in O(change); a null `since` means the log no longer reaches the cursor and the consumer
//! rebuilds.
//!
//! Origins are not a process global: the `Project` owns an `Origins` counter and every document
//! constructor takes one origin from it, so a cursor of one document (or of a reload, a copy, a
//! preview) never reads another. At most `LOG_MAX` changes are kept; past it the older half is
//! dropped.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const tables = @import("tables.zig");
const strings = @import("strings.zig");
const TableId = tables.TableId;
const ObjId = strings.ObjId;

/// Changes the log keeps; past it the older half is dropped.
pub const LOG_MAX: usize = 1 << 16;

/// What a row write did.
pub const Write = enum(u8) {
    /// The row now holds a new record (insert, or put replacing it): `id` is that record.
    content,
    /// Another record moved into the row (swap after a delete, an ordered shift, a
    /// reorder); `id` is that record, its content unchanged.
    moved,
    /// Record `id` left the table; `row` was where it was.
    deleted,
};

/// One row write of table `table`.
pub const Change = extern struct {
    row: u32,
    /// The record written, moved or deleted (`.none` for a table without ids).
    id: ObjId,
    table: TableId,
    what: Write,
    _pad: [2]u8 = .{ 0, 0 },
};

/// A consumer's position in one document's log.
pub const Cursor = extern struct {
    origin: u64,
    at: u64,
};

/// Hands out log origins; owned by the `Project` (or a test). Starts at 1.
pub const Origins = struct {
    next: u64 = 1,

    /// Returns a fresh origin.
    pub fn take(o: *Origins) u64 {
        assert(o.next >= 1);
        const v = o.next;
        o.next += 1;
        assert(o.next > v);
        return v;
    }
};

/// The log itself, owned by its document.
pub const ChangeLog = struct {
    origin: u64,
    /// Sequence number of `rows[0]`.
    start: u64 = 0,
    rows: std.ArrayList(Change) = .empty,

    /// Returns an empty log with origin `origin`.
    pub fn init(origin: u64) ChangeLog {
        assert(origin >= 1);
        const log: ChangeLog = .{ .origin = origin };
        assert(log.seq() == 0);
        return log;
    }

    /// Frees the rows.
    pub fn deinit(log: *ChangeLog, gpa: Allocator) void {
        assert(log.rows.items.len <= LOG_MAX);
        log.rows.deinit(gpa);
        log.* = undefined;
    }

    /// Appends one change, dropping the older half when full.
    pub fn push(
        log: *ChangeLog,
        gpa: Allocator,
        table: TableId,
        what: Write,
        row: u32,
        id: ObjId,
    ) Allocator.Error!void {
        comptime assert(LOG_MAX % 2 == 0);
        assert(row < table.capacity());
        const seq0 = log.seq();
        if (log.rows.items.len >= LOG_MAX) {
            const half = LOG_MAX / 2;
            log.rows.replaceRangeAssumeCapacity(0, half, &.{});
            log.start += half;
        }
        try log.rows.append(gpa, .{ .row = row, .id = id, .table = table, .what = what });
        assert(log.rows.items.len <= LOG_MAX);
        assert(log.seq() == seq0 + 1);
    }

    /// Every cursor taken so far stops reading through (a compaction renumbered the
    /// tables). The sequence skips one number, so even a cursor taken right before is behind.
    pub fn breakHere(log: *ChangeLog) void {
        const next = log.seq() + 1;
        log.rows.clearRetainingCapacity();
        log.start = next;
        assert(log.seq() == next);
        assert(log.rows.items.len == 0);
    }

    /// Returns where the log ends now.
    pub fn cursor(log: *const ChangeLog) Cursor {
        assert(log.origin >= 1);
        return .{ .origin = log.origin, .at = log.seq() };
    }

    /// Returns the changes since `c`, oldest first, or null when the log no longer reaches it.
    pub fn since(log: *const ChangeLog, c: Cursor) ?[]const Change {
        if (c.origin != log.origin or c.at < log.start or c.at > log.seq()) return null;
        const from: usize = @intCast(c.at - log.start);
        assert(from <= log.rows.items.len);
        const out = log.rows.items[from..];
        assert(out.len == log.seq() - c.at);
        return out;
    }

    fn seq(log: *const ChangeLog) u64 {
        assert(log.rows.items.len <= LOG_MAX);
        return log.start + log.rows.items.len;
    }
};

comptime {
    assert(@sizeOf(Change) == 12);
    assert(@sizeOf(Cursor) == 16);
    assert(@sizeOf(Write) == 1);
}

test "log drops half when full and breaks cursors" {
    const gpa = std.testing.allocator;
    var log = ChangeLog.init(7);
    defer log.deinit(gpa);
    const c0 = log.cursor();
    for (0..LOG_MAX + 1) |i| try log.push(gpa, .wires, .content, @intCast(i % 1000), .none);
    try std.testing.expectEqual(null, log.since(c0));
    const c1 = log.cursor();
    try std.testing.expectEqual(0, log.since(c1).?.len);
    log.breakHere();
    try std.testing.expectEqual(null, log.since(c1));
    try std.testing.expectEqual(null, log.since(.{ .origin = 8, .at = log.cursor().at }));
}
