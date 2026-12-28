//! Wire geometry for `connect.zig`: the sorted node keys, the range searches over them and
//! the join of every node lying on a wire. Every function reads caller-owned slices; only
//! `sortedNodes` allocates (its output in `sa`, its radix scratch in `arena`).
//!
//! Invariant: `Seed.xy` (and `Seed.yx` when there are horizontal wires) is sorted by key,
//! ties in node order, so `lower`/`upper` bracket every node at one point.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const names_mod = @import("names.zig");
const nets = @import("nets.zig");
const KeyIdx = names_mod.KeyIdx;
const Seed = nets.Seed;
const NONE: u32 = std.math.maxInt(u32);

/// Joins every node lying on wire `s` (`x1 y1 x2 y2`) with the wire's first node `wn`.
pub fn joinWire(geo: *const Seed, parent: []u32, s: [4]i32, wn: u32) void {
    const xy = geo.xy.items;
    assert(xy.len == parent.len);
    assert(wn + 1 < parent.len);
    const x1, const y1, const x2, const y2 = s;
    if (x1 == x2 or y1 == y2) {
        const vertical = x1 == x2;
        const sorted = if (vertical) xy else geo.yx.items;
        const lo = if (vertical) nets.key(x1, @min(y1, y2)) else nets.key(y1, @min(x1, x2));
        const hi = if (vertical) nets.key(x1, @max(y1, y2)) else nets.key(y1, @max(x1, x2));
        var at = lower(sorted, lo);
        while (at < sorted.len and sorted[at].key <= hi) : (at += 1) {
            nets.@"union"(parent, sorted[at].idx, wn);
        }
        return;
    }
    const start = lower(xy, nets.key(@min(x1, x2), std.math.minInt(i32)));
    const end = upper(xy, nets.key(@max(x1, x2), std.math.maxInt(i32)));
    const dx = @as(i64, x2) - x1;
    const dy = @as(i64, y2) - y1;
    const g = gcd(@intCast(@abs(dx)), @intCast(@abs(dy)));
    assert(g > 0);
    if (@as(u64, @intCast(g)) + 1 < end - start) {
        const sx = @divExact(dx, g);
        const sy = @divExact(dy, g);
        var t: i64 = 0;
        while (t <= g) : (t += 1) {
            const k = nets.key(@intCast(x1 + t * sx), @intCast(y1 + t * sy));
            var at = lower(xy, k);
            while (at < xy.len and xy[at].key == k) : (at += 1) {
                nets.@"union"(parent, xy[at].idx, wn);
            }
        }
    } else {
        for (xy[start..end]) |e| {
            const px = geo.px.items[e.idx];
            const py = geo.py.items[e.idx];
            if (nets.onSegment(px, py, x1, y1, x2, y2)) nets.@"union"(parent, e.idx, wn);
        }
    }
}

/// First index whose key is >= `k`.
pub fn lower(v: []const KeyIdx, k: u64) usize {
    var lo: usize = 0;
    var hi: usize = v.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (v[mid].key < k) lo = mid + 1 else hi = mid;
    }
    assert(lo <= v.len);
    assert(lo == 0 or v[lo - 1].key < k);
    assert(lo == v.len or v[lo].key >= k);
    return lo;
}

/// First index whose key is > `k`.
pub fn upper(v: []const KeyIdx, k: u64) usize {
    var lo: usize = 0;
    var hi: usize = v.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (v[mid].key <= k) lo = mid + 1 else hi = mid;
    }
    assert(lo <= v.len);
    assert(lo == 0 or v[lo - 1].key <= k);
    assert(lo == v.len or v[lo].key > k);
    return lo;
}

/// `(key(a, b), i)` for every node `i`, sorted into `out` (ties keep index order).
pub fn sortedNodes(
    sa: Allocator,
    arena: Allocator,
    a: []const i32,
    b: []const i32,
    out: *std.ArrayList(KeyIdx),
) Allocator.Error!void {
    assert(a.len == b.len);
    assert(a.len < NONE);
    try out.resize(sa, a.len);
    for (out.items, a, b, 0..) |*e, x, y, i| e.* = .{ .key = nets.key(x, y), .idx = @intCast(i) };
    const tmp = try arena.alloc(KeyIdx, a.len);
    const sorted = names_mod.radixSort(out.items, tmp);
    if (sorted.ptr != out.items.ptr) @memcpy(out.items, sorted);
    assert(out.items.len == a.len);
    assert(out.items.len < 2 or out.items[0].key <= out.items[1].key);
}

/// Greatest common divisor of two non-negative spans (Euclid).
fn gcd(a0: i64, b0: i64) i64 {
    assert(a0 >= 0);
    assert(b0 >= 0);
    var a = a0;
    var b = b0;
    while (b != 0) {
        const t = @mod(a, b);
        a = b;
        b = t;
    }
    assert(a >= 0);
    assert(a0 == 0 or @mod(a0, a) == 0);
    return a;
}

test "sorted nodes equals a pair sort" {
    const gpa = std.testing.allocator;
    var rng: u64 = 0x2545_f491_4f6c_dd1d;
    const cases = [_][2]u64{ .{
        0,
        1,
    }, .{ 100, 7 }, .{ 5000, 1 << 32 }, .{ 9000, 40 }, .{ 20_000, 1 << 20 } };
    for (cases) |cs| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const ar = arena.allocator();
        const n: usize = @intCast(cs[0]);
        const a = try ar.alloc(i32, n);
        const b = try ar.alloc(i32, n);
        for (0..n) |i| {
            inline for (.{ a, b }) |col| {
                rng ^= rng << 13;
                rng ^= rng >> 7;
                rng ^= rng << 17;
                col[i] = @truncate(@as(i64, @bitCast(rng % cs[1])));
            }
        }
        const want = try ar.alloc(KeyIdx, n);
        for (want, 0..) |*e, i| e.* = .{ .key = nets.key(a[i], b[i]), .idx = @intCast(i) };
        std.mem.sort(KeyIdx, want, {}, names_mod.lessKeyIdx);
        var got: std.ArrayList(KeyIdx) = .empty;
        try sortedNodes(ar, ar, a, b, &got);
        try std.testing.expectEqualSlices(KeyIdx, want, got.items);
    }
}
