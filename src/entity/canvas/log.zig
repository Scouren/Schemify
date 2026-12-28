//! A table's change log: its producer's kills in, the change since a consumer's `Cursor` out
//! (`Delta`: rebuild, or the rows killed and the rows appended). A row is appended or killed in
//! place and never moves, so a consumer follows a table from the kills after its cursor and
//! the rows past the lengths it last saw; a table its producer rebuilt takes a new epoch,
//! which every consumer answers by rebuilding. At most `KILLS_MAX` kills are kept; past it
//! the older half is dropped and a cursor older than what is left rebuilds. Epochs and log
//! positions are `u64`, never reused in a session. The only failure is `error.OutOfMemory`
//! from `kill`, which then leaves the log unchanged.

const std = @import("std");
const assert = std.debug.assert;

/// Kills a log keeps; past it the older half is dropped.
pub const KILLS_MAX: u32 = 1 << 16;
/// Bits of a `Kill` holding the row; the kind sits above them.
pub const ROW_BITS = 29;
/// The epoch of the default cursor: no table takes it.
const NO_EPOCH: u64 = std.math.maxInt(u64);

/// The six primitive tables in `CanvasPrims` field order: the kind of a `Kill` and the index
/// of every per-kind array. A `Marks` log uses `.lines` only.
pub const Table = enum(u3) { lines, rects, arcs, polylines, polygons, texts };

/// Number of tables.
pub const KINDS = 6;

/// One row that changed in place: killed or, for a label, rewritten with the same box.
pub const Kill = bitpack struct(u32) {
    row: u29,
    kind: Table,
};

/// Rows `start..end` of one kind.
pub const Span = struct {
    start: u32,
    end: u32,

    /// Rows in the span.
    pub fn len(s: Span) u32 {
        assert(s.start <= s.end);
        return s.end - s.start;
    }
};

/// A consumer's position in one table's log: the epoch it read, the kills it has taken and
/// the rows per kind it has seen. The default cursor follows no table: every `since`
/// answers it with `.rebuild`.
pub const Cursor = struct {
    epoch: u64 = NO_EPOCH,
    /// Kills of the epoch taken so far.
    at: u64 = 0,
    /// Rows per kind seen so far.
    len: [KINDS]u32 = @splat(0),
};

/// How a table changed since a `Cursor`. `killed` is borrowed from the log and valid until
/// the table's next write.
pub const Delta = union(enum) {
    /// In a way the log does not describe (another epoch, a cursor older than the log, a
    /// table never stamped): rebuild from the whole table.
    rebuild,
    /// Only by kills and appends. A row may be killed twice, and a killed row at or past
    /// its kind's `appended.start` was appended then killed (read it with the appended).
    rows: struct { killed: []const Kill, appended: [KINDS]Span },

    /// Whether nothing changed: no rebuild, no kill, no appended row.
    pub fn isEmpty(d: Delta) bool {
        switch (d) {
            .rebuild => return false,
            .rows => |r| {
                if (r.killed.len != 0) return false;
                for (r.appended) |s| if (s.len() != 0) return false;
                return true;
            },
        }
    }
};

comptime {
    assert(@sizeOf(Kill) == 4);
    assert(@sizeOf(Cursor) == 40);
    assert(KINDS <= 1 << (32 - ROW_BITS));
    assert(KILLS_MAX % 2 == 0);
}

/// The change log one table embeds. A copy of a table starts with `.{}` (unstamped).
pub const Log = struct {
    /// 0 until stamped.
    epoch: u64 = 0,
    /// Position of `kills[0]`: kills dropped since the epoch began.
    start: u64 = 0,
    kills: std.ArrayList(Kill) = .empty,

    /// Frees the kills.
    pub fn deinit(l: *Log, gpa: std.mem.Allocator) void {
        l.kills.deinit(gpa);
        l.* = undefined;
    }

    /// Logs row `row` of `kind` as changed in place, dropping the older half of a full log.
    pub fn kill(l: *Log, gpa: std.mem.Allocator, kind: Table, row: u32) error{OutOfMemory}!void {
        assert(row < 1 << ROW_BITS);
        assert(l.kills.items.len <= KILLS_MAX);
        try l.kills.ensureUnusedCapacity(gpa, 1);
        if (l.kills.items.len >= KILLS_MAX) {
            const half = KILLS_MAX / 2;
            const k = l.kills.items;
            @memmove(k[0 .. k.len - half], k[half..]);
            l.kills.shrinkRetainingCapacity(k.len - half);
            l.start += half;
        }
        l.kills.appendAssumeCapacity(.{ .row = @intCast(row), .kind = kind });
        assert(l.kills.items.len <= KILLS_MAX);
    }

    /// The epoch; 0 until `stamp`.
    pub fn epochOf(l: *const Log) u64 {
        assert(l.epoch != NO_EPOCH);
        return l.epoch;
    }

    /// Gives an unstamped log the next epoch of `epochs` and forgets its kills; a stamped
    /// log keeps its epoch (so the owner stamps after every producer step).
    pub fn stamp(l: *Log, epochs: *u64) void {
        assert(l.epoch != NO_EPOCH);
        if (l.epoch != 0) return;
        assert(epochs.* < NO_EPOCH - 1);
        epochs.* += 1;
        l.epoch = epochs.*;
        l.start = 0;
        l.kills.clearRetainingCapacity();
        assert(l.epoch != 0);
    }

    /// Where the log stands for a table of `len` rows per kind.
    pub fn cursor(l: *const Log, len: [KINDS]u32) Cursor {
        assert(l.epoch != NO_EPOCH);
        assert(l.kills.items.len <= KILLS_MAX);
        return .{ .epoch = l.epoch, .at = l.start + l.kills.items.len, .len = len };
    }

    /// The change of a table now `len` rows per kind since `c`. O(1).
    pub fn since(l: *const Log, c: *const Cursor, len: [KINDS]u32) Delta {
        assert(l.kills.items.len <= KILLS_MAX);
        const end = l.start + l.kills.items.len;
        // A table never stamped has no identity to follow, unless it is empty.
        const unstamped = l.epoch == 0 and !std.mem.allEqual(u32, &len, 0);
        const outside = c.at < l.start or c.at > end;
        // Rows are never removed within an epoch: a cursor ahead of the table read another.
        var shrank = false;
        for (c.len, len) |seen, now| shrank = shrank or seen > now;
        if (c.epoch != l.epoch or unstamped or outside or shrank) return .rebuild;
        var appended: [KINDS]Span = undefined;
        for (&appended, c.len, len) |*a, seen, now| a.* = .{ .start = seen, .end = now };
        const killed = l.kills.items[@intCast(c.at - l.start)..];
        assert(killed.len == end - c.at);
        return .{ .rows = .{ .killed = killed, .appended = appended } };
    }
};

const testing = std.testing;

test "a full log drops its older half" {
    const gpa = testing.allocator;
    var log: Log = .{};
    defer log.deinit(gpa);
    var epochs: u64 = 0;
    log.stamp(&epochs);
    const len: [KINDS]u32 = .{ 9, 0, 0, 0, 0, 7 };
    const old = log.cursor(len);
    for (0..KILLS_MAX) |i| {
        try log.kill(gpa, @fromBackingInt(@intCast(i % 6)), @intCast(i % 9));
    }
    const full = log.since(&old, len).rows.killed;
    try testing.expectEqual(KILLS_MAX, full.len);
    try testing.expectEqual(Table.rects, full[7].kind);
    try testing.expectEqual(7, full[7].row);
    const inside = log.cursor(len);
    try log.kill(gpa, .texts, 3);
    try testing.expect(log.since(&old, len) == .rebuild);
    const tail = log.since(&inside, len).rows.killed;
    try testing.expectEqual(1, tail.len);
    try testing.expectEqual(Table.texts, tail[0].kind);
    try testing.expectEqual(3, tail[0].row);
    try testing.expect(log.kills.items.len <= KILLS_MAX);
}

test "only a cursor of this epoch is followed" {
    var log: Log = .{};
    defer log.deinit(testing.allocator);
    var epochs: u64 = 4;
    const zero: [KINDS]u32 = @splat(0);
    const empty = log.cursor(zero);
    try testing.expect(log.since(&empty, zero).isEmpty());
    try testing.expect(log.since(&empty, .{ 1, 0, 0, 0, 0, 0 }) == .rebuild);
    log.stamp(&epochs);
    log.stamp(&epochs);
    try testing.expectEqual(5, log.epochOf());
    try testing.expectEqual(5, epochs);
    try testing.expect(log.since(&empty, zero) == .rebuild);
    try testing.expect(log.since(&Cursor{}, zero) == .rebuild);
    const seen = log.cursor(.{ 3, 0, 0, 0, 0, 0 });
    try testing.expect(log.since(&seen, .{ 2, 0, 0, 0, 0, 0 }) == .rebuild);
    const grown = log.since(&seen, .{ 5, 0, 0, 0, 0, 1 });
    try testing.expect(!grown.isEmpty());
    try testing.expectEqual(0, grown.rows.killed.len);
    try testing.expectEqual(Span{ .start = 3, .end = 5 }, grown.rows.appended[0]);
    try testing.expectEqual(Span{ .start = 0, .end = 1 }, grown.rows.appended[5]);
    const copy: Log = .{};
    try testing.expectEqual(0, copy.epochOf());
}
