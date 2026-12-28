//! An ordered set of `u128` keys with inclusive range iteration: the editor's spatial index
//! (`live_index.zig`) (std has no ordered set).
//!
//! Layout: a B-tree of height two, a directory of leaf blocks, each block a sorted array
//! of at most `B` keys, every key of block k below every key of block k + 1. A lookup is
//! a binary search of the directory and of one block; an insert shifts at most `B` keys
//! and splits a full block in two halves. Building from sorted keys is O(n).
//! ponytail: two levels and no merging of emptied blocks (an empty block is dropped):
//! inserts cost O(B + blocks) moves, ~1k at 300k keys; a third level when an index passes
//! ~10^7 keys. Keys are tuples packed big-endian (`pack3`, `pack4`) so u128 order is
//! tuple order. Allocation failure leaves the set valid.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Keys per block.
const B = 256;

const Block = struct {
    len: u32 = 0,
    keys: [B]u128 = undefined,

    fn items(b: *const Block) []const u128 {
        assert(b.len <= B);
        return b.keys[0..b.len];
    }
};

/// The ordered set.
pub const OrdSet = struct {
    blocks: std.ArrayList(*Block) = .empty,
    count: usize = 0,

    /// Frees every block.
    pub fn deinit(s: *OrdSet, gpa: Allocator) void {
        assert(s.count <= s.blocks.items.len * B);
        for (s.blocks.items) |b| assert(b.len > 0); // an emptied block is removed
        for (s.blocks.items) |b| gpa.destroy(b);
        s.blocks.deinit(gpa);
        s.* = undefined;
    }

    /// Replaces the contents with `keys` (strictly ascending). O(n).
    // tidy: allow-fn(allocation-in-loop) each block is its own allocation (a split moves blocks
    // by pointer); one per 3/4 B keys
    pub fn fromSorted(s: *OrdSet, gpa: Allocator, keys: []const u128) Allocator.Error!void {
        for (s.blocks.items) |b| gpa.destroy(b);
        s.blocks.clearRetainingCapacity();
        s.count = 0;
        const fill = B * 3 / 4;
        try s.blocks.ensureTotalCapacity(gpa, (keys.len + fill - 1) / fill);
        var i: usize = 0;
        while (i < keys.len) : (i += fill) {
            const b = try gpa.create(Block);
            const n = @min(fill, keys.len - i);
            @memcpy(b.keys[0..n], keys[i..][0..n]);
            b.len = @intCast(n);
            s.blocks.appendAssumeCapacity(b);
        }
        s.count = keys.len;
        if (keys.len > 1) assert(keys[0] < keys[keys.len - 1]);
        assert(s.blocks.items.len == (keys.len + fill - 1) / fill);
    }

    /// The block that holds `k` or where it belongs (the last block whose first key <= k).
    fn blockOf(s: *const OrdSet, k: u128) usize {
        const bs = s.blocks.items;
        assert(bs.len > 0);
        var lo: usize = 0;
        var hi: usize = bs.len;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (bs[mid].keys[0] <= k) lo = mid else hi = mid;
        }
        assert(lo < bs.len);
        return lo;
    }

    /// Inserts `k`; false when it was already present.
    pub fn insert(s: *OrdSet, gpa: Allocator, k: u128) Allocator.Error!bool {
        if (s.blocks.items.len == 0) {
            try s.blocks.ensureUnusedCapacity(gpa, 1);
            const b = try gpa.create(Block);
            b.* = .{ .len = 1 };
            b.keys[0] = k;
            s.blocks.appendAssumeCapacity(b);
            s.count = 1;
            assert(s.blocks.items.len == 1);
            return true;
        }
        var bi = s.blockOf(k);
        var b = s.blocks.items[bi];
        var at = lowerIn(b.items(), k);
        if (at < b.len and b.keys[at] == k) return false;
        if (b.len == B) {
            try s.split(gpa, bi);
            if (at > B / 2) {
                bi += 1;
                at -= B / 2;
            }
            b = s.blocks.items[bi];
        }
        std.mem.copyBackwards(u128, b.keys[at + 1 .. b.len + 1], b.keys[at..b.len]);
        b.keys[at] = k;
        b.len += 1;
        s.count += 1;
        assert(b.len <= B);
        return true;
    }

    fn split(s: *OrdSet, gpa: Allocator, bi: usize) Allocator.Error!void {
        try s.blocks.ensureUnusedCapacity(gpa, 1);
        const nb = try gpa.create(Block);
        const b = s.blocks.items[bi];
        assert(b.len == B);
        nb.len = B / 2;
        @memcpy(nb.keys[0 .. B / 2], b.keys[B / 2 .. B]);
        b.len = B / 2;
        s.blocks.insertAssumeCapacity(bi + 1, nb);
        assert(nb.keys[0] > b.keys[b.len - 1]); // the halves stay in key order
    }

    /// Removes `k`; false when it was absent.
    pub fn remove(s: *OrdSet, gpa: Allocator, k: u128) bool {
        if (s.blocks.items.len == 0) return false;
        const bi = s.blockOf(k);
        assert(bi < s.blocks.items.len);
        const b = s.blocks.items[bi];
        const at = lowerIn(b.items(), k);
        if (at >= b.len or b.keys[at] != k) return false;
        std.mem.copyForwards(u128, b.keys[at .. b.len - 1], b.keys[at + 1 .. b.len]);
        b.len -= 1;
        s.count -= 1;
        if (b.len == 0) {
            gpa.destroy(b);
            _ = s.blocks.orderedRemove(bi);
        }
        assert(s.count <= s.blocks.items.len * B);
        return true;
    }

    /// Whether `k` is in the set.
    pub fn contains(s: *const OrdSet, k: u128) bool {
        if (s.blocks.items.len == 0) return false;
        const b = s.blocks.items[s.blockOf(k)];
        const at = lowerIn(b.items(), k);
        assert(at <= b.len);
        return at < b.len and b.keys[at] == k;
    }

    /// The keys in `[lo, hi]`, ascending.
    pub fn range(s: *const OrdSet, lo: u128, hi: u128) Iter {
        var it: Iter = .{ .set = s, .hi = hi, .b = s.blocks.items.len, .i = 0 };
        if (s.blocks.items.len == 0 or lo > hi) return it;
        it.b = s.blockOf(lo);
        it.i = lowerIn(s.blocks.items[it.b].items(), lo);
        assert(it.i <= s.blocks.items[it.b].len);
        return it;
    }

    /// An inclusive range iteration.
    pub const Iter = struct {
        set: *const OrdSet,
        hi: u128,
        b: usize,
        i: usize,

        /// The next key, or null past `hi`.
        pub fn next(it: *Iter) ?u128 {
            const bs = it.set.blocks.items;
            var b = it.b;
            var i = it.i;
            while (b < bs.len and i >= bs[b].len) {
                b += 1;
                i = 0;
            }
            it.b = b;
            it.i = i;
            if (b >= bs.len) return null;
            const k = bs[b].keys[i];
            if (k > it.hi) return null;
            it.i = i + 1;
            assert(it.i <= B);
            return k;
        }
    };
};

fn lowerIn(keys: []const u128, k: u128) usize {
    var lo: usize = 0;
    var hi: usize = keys.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (keys[mid] < k) lo = mid + 1 else hi = mid;
    }
    assert(lo <= keys.len);
    if (lo < keys.len) assert(keys[lo] >= k); // the first key not below k
    return lo;
}

fn bias(v: i32) u128 {
    return @as(u32, @bitCast(v)) ^ 0x8000_0000;
}

fn unbias(v: u128) i32 {
    return @bitCast(@as(u32, @truncate(v)) ^ 0x8000_0000);
}

/// `(a, b, n)` packed so u128 order is tuple order.
pub fn pack3(a: i32, b: i32, n: u32) u128 {
    const k = (bias(a) << 64) | (bias(b) << 32) | n;
    assert(@as(u32, @truncate(k)) == n);
    return k;
}

/// Decodes `pack3`.
pub fn unpack3(k: u128) struct { i32, i32, u32 } {
    return .{ unbias(k >> 64), unbias(k >> 32), @truncate(k) };
}

/// `(a, b, c, n)` packed so u128 order is tuple order.
pub fn pack4(a: i32, b: i32, c: i32, n: u32) u128 {
    const k = (bias(a) << 96) | (bias(b) << 64) | (bias(c) << 32) | n;
    assert(@as(u32, @truncate(k)) == n);
    return k;
}

/// Decodes `pack4`.
pub fn unpack4(k: u128) struct { i32, i32, i32, u32 } {
    return .{ unbias(k >> 96), unbias(k >> 64), unbias(k >> 32), @truncate(k) };
}

const testing = std.testing;

// Oracle: a sorted array with linear inserts and removes.
test "the set equals a sorted-array oracle" {
    const gpa = testing.allocator;
    var rng = std.Random.DefaultPrng.init(0x5eed);
    const r = rng.random();
    for ([_]u32{ 10, 300, 3000 }) |domain| {
        var s: OrdSet = .{};
        defer s.deinit(gpa);
        var oracle: std.ArrayList(u128) = .empty;
        defer oracle.deinit(gpa);
        for (0..20_000) |step| {
            const k: u128 = r.uintLessThan(u32, domain);
            const at = lowerIn(oracle.items, k);
            const present = at < oracle.items.len and oracle.items[at] == k;
            if (r.boolean()) {
                try testing.expectEqual(!present, try s.insert(gpa, k));
                if (!present) try oracle.insert(gpa, at, k);
            } else {
                try testing.expectEqual(present, s.remove(gpa, k));
                if (present) _ = oracle.orderedRemove(at);
            }
            try testing.expectEqual(oracle.items.len, s.count);
            if (step % 97 != 0) continue;
            const lo: u128 = r.uintLessThan(u32, domain);
            const hi = lo + r.uintLessThan(u32, domain / 4 + 1);
            var it = s.range(lo, hi);
            for (oracle.items[lowerIn(oracle.items, lo)..]) |want| {
                if (want > hi) break;
                try testing.expectEqual(@as(?u128, want), it.next());
            }
            try testing.expectEqual(@as(?u128, null), it.next());
            try testing.expect(
                s.contains(k) == (std.mem.indexOfScalar(u128, oracle.items, k) != null),
            );
        }
        var rebuilt: OrdSet = .{};
        defer rebuilt.deinit(gpa);
        try rebuilt.fromSorted(gpa, oracle.items);
        var a = s.range(0, std.math.maxInt(u128));
        var b = rebuilt.range(0, std.math.maxInt(u128));
        while (a.next()) |k| try testing.expectEqual(@as(?u128, k), b.next());
        try testing.expectEqual(@as(?u128, null), b.next());
    }
}

test "packed tuples order like tuples" {
    const vals = [_]i32{ std.math.minInt(i32), -1, 0, 1, std.math.maxInt(i32) };
    for (vals) |a| for (vals) |b| for (vals) |c| for (vals) |d| {
        const x = pack3(a, b, 7);
        try testing.expectEqual(.{ a, b, @as(u32, 7) }, unpack3(x));
        const y = pack3(c, d, 7);
        const want = if (a != c) a < c else b < d;
        try testing.expectEqual(want, x < y);
        try testing.expectEqual(.{ a, b, c, @as(u32, 3) }, unpack4(pack4(a, b, c, 3)));
    };
}
