//! A `PrimIndex` query's answer (`Rows`: ascending row indices per kind) and the two sorts
//! the index uses: `ascending` (sort and dedup, through a bitmap when the rows are many next
//! to their span) and `merge` (two sorted cell lists into one). Failure is
//! `error.OutOfMemory`; the inputs are then unchanged or partly sorted, never corrupt.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const KINDS = @import("log.zig").KINDS;

/// Row indices per kind (`Table` order), ascending: a query's answer, reused across queries.
pub const Rows = struct {
    kinds: [KINDS]std.ArrayList(u32) = @splat(.empty),
    /// A query's bitmap of listed rows, all zero between queries.
    seen: std.ArrayList(u64) = .empty,

    /// Frees every list.
    pub fn deinit(r: *Rows, gpa: Allocator) void {
        for (&r.kinds) |*k| k.deinit(gpa);
        r.seen.deinit(gpa);
        r.* = undefined;
    }

    /// Total rows listed.
    pub fn len(r: *const Rows) usize {
        var n: usize = 0;
        for (r.kinds) |k| n += k.items.len;
        assert(n >= r.kinds[0].items.len);
        return n;
    }

    /// Whether no row is listed.
    pub fn isEmpty(r: *const Rows) bool {
        return r.len() == 0;
    }
};

/// One appended row's entry in one cell; ordered by cell, then row.
pub const CellRow = struct {
    cell: u32,
    row: u32,

    /// The sort order: cell, then row.
    pub fn lessThan(_: void, a: CellRow, b: CellRow) bool {
        if (a.cell != b.cell) return a.cell < b.cell;
        return a.row < b.row;
    }
};

/// Sorts `rows` ascending without duplicates: through the bitmap `seen` (all zero, left so)
/// when they are many next to their span, else a sort.
pub fn ascending(gpa: Allocator, rows: *std.ArrayList(u32), seen: *std.ArrayList(u64)) !void {
    for (seen.items) |w| assert(w == 0);
    const k = rows.items.len;
    if (k == 0) return;
    const lo = std.mem.min(u32, rows.items);
    const hi = std.mem.max(u32, rows.items);
    const words: usize = (hi - lo) / 64 + 1;
    if (k < 64 or words > k * 4) {
        std.mem.sortUnstable(u32, rows.items, {}, std.sort.asc(u32));
        var w: usize = 1;
        for (rows.items[1..]) |r| {
            if (r == rows.items[w - 1]) continue;
            rows.items[w] = r;
            w += 1;
        }
        rows.shrinkRetainingCapacity(w);
        return;
    }
    if (seen.items.len < words) try seen.appendNTimes(gpa, 0, words - seen.items.len);
    const bits = seen.items[0..words];
    for (rows.items) |r| bits[(r - lo) / 64] |= @as(u64, 1) << @intCast((r - lo) % 64);
    rows.clearRetainingCapacity();
    for (bits, 0..) |*word, w| {
        var m = word.*;
        word.* = 0;
        // tidy: allow(manual-bit-trick) clears the lowest set bit; @ctz reads it
        while (m != 0) : (m &= m - 1) {
            rows.appendAssumeCapacity(lo + @as(u32, @intCast(w * 64)) + @ctz(m));
        }
    }
    assert(rows.items.len <= k);
    for (seen.items) |w| assert(w == 0);
}

/// Merges the sorted `new` into the sorted `into` in one backwards pass.
pub fn merge(gpa: Allocator, into: *std.ArrayList(CellRow), new: []const CellRow) !void {
    assert(std.sort.isSorted(CellRow, into.items, {}, CellRow.lessThan));
    assert(std.sort.isSorted(CellRow, new, {}, CellRow.lessThan));
    const n = into.items.len;
    try into.resize(gpa, n + new.len);
    const all = into.items;
    var i = n;
    var j = new.len;
    var w = n + new.len;
    while (j > 0) : (w -= 1) {
        if (i > 0 and CellRow.lessThan({}, new[j - 1], all[i - 1])) {
            all[w - 1] = all[i - 1];
            i -= 1;
        } else {
            all[w - 1] = new[j - 1];
            j -= 1;
        }
    }
    // Once `new` is drained, the rest of `into` already sits in place.
    assert(w == i);
    assert(std.sort.isSorted(CellRow, all, {}, CellRow.lessThan));
}
