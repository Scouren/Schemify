//! One instance row's attribute lines in, its parameter overrides out: an override line
//! `<key> <text>` wins (the later of two), else the value of a `cached <key> <value> <digest>` line
//! Virtuoso derived.
//!
//! `overrideOf` answers one key in O(A) over the row's A attributes; a caller asking every
//! one of P params uses `overridesOf` once and `overrideIn` per param: O(A log A + P log A).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const Document = doc.Document;
const Sym = doc.Sym;

/// What `cachedOf` found on one instance for one key.
const CachedOf = struct {
    /// The inputs digest of the `cached <key> <value> <digest>` line, if any.
    digest: ?[]const u8 = null,
    /// Whether the key also has an override of its own.
    own_override: bool = false,
};

/// One attribute of an instance row as `overridesOf` sorts it: key, rank (1 override,
/// 0 `cached`), line position, and its value (`.none` when absent).
pub const OverrideRow = struct { key: []const u8, rank: u8, seq: u32, val: Sym };

/// Returns the override text symbol of `key` on instance row `i`: the last override line
/// with that key, else the value of its last `cached <key> <value>` line.
pub fn overrideOf(d: *const Document, i: usize, key: []const u8) ?Sym {
    assert(i < d.instances.len);
    const s = &d.strings;
    const span = d.instances.items(.attrs)[i];
    var found: ?Sym = null;
    var cached: ?Sym = null;
    assert(key.len > 0);
    for (span.start..span.end()) |a| {
        const k = s.get(d.pool.attr_key.items[a]);
        const vals = d.pool.values(@intCast(a));
        if (doc.schematic.isOverride(k) and std.mem.eql(u8, k, key)) {
            found = if (vals.len > 0) vals[0] else null;
        } else if (std.mem.eql(
            u8,
            k,
            "cached",
        ) and vals.len > 0 and std.mem.eql(u8, s.get(vals[0]), key)) {
            cached = if (vals.len > 1) vals[1] else null;
        }
    }
    return found orelse cached;
}

/// Fills `out` (cleared) with instance row `i`'s override and `cached` lines, sorted so
/// that `overrideIn` answers what `overrideOf` answers for any key.
pub fn overridesOf(
    gpa: Allocator,
    d: *const Document,
    i: usize,
    out: *std.ArrayList(OverrideRow),
) Allocator.Error!void {
    assert(i < d.instances.len);
    out.clearRetainingCapacity();
    const s = &d.strings;
    const span = d.instances.items(.attrs)[i];
    try out.ensureTotalCapacity(gpa, span.len); // at most one row per attribute
    for (span.start..span.end(), 0..) |a, seq| {
        const k = s.get(d.pool.attr_key.items[a]);
        const vals = d.pool.values(@intCast(a));
        if (doc.schematic.isOverride(k)) {
            out.appendAssumeCapacity(.{
                .key = k,
                .rank = 1,
                .seq = @intCast(seq),
                .val = if (vals.len > 0) vals[0] else .none,
            });
        } else if (std.mem.eql(u8, k, "cached") and vals.len > 0) {
            out.appendAssumeCapacity(.{
                .key = s.get(vals[0]),
                .rank = 0,
                .seq = @intCast(seq),
                .val = if (vals.len > 1) vals[1] else .none,
            });
        }
    }
    std.mem.sortUnstable(OverrideRow, out.items, {}, lessRow);
    assert(out.items.len <= span.len);
}

fn lessRow(_: void, a: OverrideRow, b: OverrideRow) bool {
    switch (std.mem.order(u8, a.key, b.key)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    if (a.rank != b.rank) return a.rank < b.rank;
    return a.seq < b.seq;
}

/// What `overrideOf` returns for `key`, read from rows `overridesOf` sorted.
pub fn overrideIn(rows: []const OverrideRow, key: []const u8) ?Sym {
    var lo: usize = 0;
    var hi: usize = rows.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (std.mem.order(u8, rows[mid].key, key) == .lt) lo = mid + 1 else hi = mid;
    }
    var end = lo;
    if (lo < rows.len) assert(std.mem.order(u8, rows[lo].key, key) != .lt); // the lower bound
    while (end < rows.len and std.mem.eql(u8, rows[end].key, key)) end += 1;
    assert(lo <= end);
    const run = rows[lo..end];
    inline for (.{ 1, 0 }) |rank| {
        var k = run.len;
        while (k > 0) {
            k -= 1;
            if (run[k].rank == rank) {
                if (run[k].val == .none) break;
                return run[k].val;
            }
        }
    }
    return null;
}

/// Instance row `i`'s `cached <key> <value> <digest>` line, and whether `key` has an
/// override of its own.
pub fn cachedOf(d: *const Document, i: usize, key: []const u8) CachedOf {
    assert(i < d.instances.len);
    const s = &d.strings;
    const span = d.instances.items(.attrs)[i];
    assert(key.len > 0);
    var found: CachedOf = .{};
    for (span.start..span.end()) |a| {
        const k = s.get(d.pool.attr_key.items[a]);
        const vals = d.pool.values(@intCast(a));
        if (doc.schematic.isOverride(k) and std.mem.eql(u8, k, key)) {
            found.own_override = true;
        } else if (std.mem.eql(
            u8,
            k,
            "cached",
        ) and vals.len == 3 and std.mem.eql(u8, s.get(vals[0]), key)) {
            found.digest = s.get(vals[2]);
        }
    }
    assert(found.digest == null or overrideOf(d, i, key) != null);
    return found;
}
