//! The elaboration string arena: text in, `Name` handles out. Every name elab derives (net and bit
//! names, element names, cell names, value texts) is a `Name` into one `Names`; plus the base32
//! digits of specialization names and the `(key, index)` radix sort the node sorts share.
//!
//! Invariants: rows only grow; equal text <=> equal handle within one arena; the table is an
//! open-addressing, linear-probing array of `(hash << 32) | (name + 1)` entries (0 empty),
//! power-of-two length, load <= 1/2, so a probe ends within one lap. The hash is exact and
//! deterministic, so the handle order equals the. Capacity `NAMES_MAX` names and < 4 GiB of bytes
//! (asserted). Allocation failure leaves the arena valid.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");

/// Handle of a string in a `Names` arena; valid only for the arena that made it.
pub const Name = u32;
/// "No name" in optional columns; sorts first in `Names.cmp`.
pub const NONE: Name = std.math.maxInt(u32);
/// Most strings one arena holds.
pub const NAMES_MAX: u32 = 1 << 26;

/// Inputs below this `radixSort` sorts by comparison.
const RADIX_MIN: usize = 1 << 12;
/// Bits per radix digit of `radixSort` (6 passes cover a 64-bit key).
const KEY_DIGIT_BITS: usize = 11;
const DIGITS: usize = (64 + KEY_DIGIT_BITS - 1) / KEY_DIGIT_BITS;

/// One `(key, index)` pair of `radixSort`.
pub const KeyIdx = struct { key: u64, idx: u32 };

/// Interned strings: `ends[i]` is where name `i` ends in `bytes`.
pub const Names = struct {
    bytes: std.ArrayList(u8) = .empty,
    ends: std.ArrayList(u32) = .empty,
    table: []u64 = &.{},

    /// Frees the arena.
    pub fn deinit(n: *Names, gpa: Allocator) void {
        assert(n.ends.items.len <= NAMES_MAX);
        n.bytes.deinit(gpa);
        n.ends.deinit(gpa);
        gpa.free(n.table);
        n.* = undefined;
    }

    /// Returns a deep copy.
    pub fn clone(n: *const Names, gpa: Allocator) Allocator.Error!Names {
        var out: Names = .{};
        errdefer out.deinit(gpa);
        out.bytes = try n.bytes.clone(gpa);
        out.ends = try n.ends.clone(gpa);
        out.table = try gpa.dupe(u64, n.table);
        assert(out.len() == n.len());
        assert(out.bytes.items.len == n.bytes.items.len);
        return out;
    }

    /// Returns the number of interned names.
    pub fn len(n: *const Names) u32 {
        assert(n.ends.items.len <= NAMES_MAX);
        return @intCast(n.ends.items.len);
    }

    /// Returns the text of `name`; asserts it is in range (not `NONE`).
    pub fn get(n: *const Names, name: Name) []const u8 {
        assert(name < n.ends.items.len);
        const start: u32 = if (name == 0) 0 else n.ends.items[name - 1];
        assert(start <= n.ends.items[name]);
        return n.bytes.items[start..n.ends.items[name]];
    }

    /// Returns the name of `text` without interning it.
    pub fn find(n: *const Names, text: []const u8) ?Name {
        if (n.table.len == 0) return null;
        assert(std.math.isPowerOfTwo(n.table.len)); // the probe masks with len - 1
        const h = hash(text);
        const found = switch (n.probeFrom(text, h, h & (n.table.len - 1))) {
            .found => |f| f,
            .empty => null,
        };
        if (found) |f| assert(std.mem.eql(u8, n.get(f), text));
        return found;
    }

    /// Compares two names bytewise by text; `NONE` sorts first.
    pub fn cmp(n: *const Names, a: Name, b: Name) std.math.Order {
        if (a == b) return .eq;
        if (a == NONE) return .lt;
        if (b == NONE) return .gt;
        assert(a < n.len());
        assert(b < n.len());
        return std.mem.order(u8, n.get(a), n.get(b));
    }

    /// Returns whether `a` sorts before `b` by text.
    pub fn less(n: *const Names, a: Name, b: Name) bool {
        return n.cmp(a, b) == .lt;
    }

    /// Sorts `rows` by (text of the name, tag): with distinct tags a stable text sort.
    pub fn sortByText(n: *const Names, rows: []NameTag) void {
        std.mem.sort(NameTag, rows, n, lessTag);
        if (rows.len > 1) assert(n.cmp(rows[0].name, rows[rows.len - 1].name) != .gt);
    }

    /// Sorts `v` by text (equal names are equal handles, so the order is total).
    pub fn sort(n: *const Names, v: []Name) void {
        std.mem.sort(Name, v, n, less);
        if (v.len > 1) assert(n.cmp(v[0], v[v.len - 1]) != .gt);
    }

    /// Makes room for `additional` more names without growing the table on the way.
    pub fn reserve(n: *Names, gpa: Allocator, additional: usize) Allocator.Error!void {
        assert(additional <= NAMES_MAX);
        const want = std.math.ceilPowerOfTwoAssert(usize, @max(1, (n.ends.items.len +
            additional) * 2));
        while (n.table.len < want) try n.grow(gpa);
        try n.ends.ensureUnusedCapacity(gpa, additional);
        assert((n.ends.items.len + additional) * 2 <= n.table.len);
    }

    /// Interns `text`; equal text always yields the same name.
    pub fn intern(n: *Names, gpa: Allocator, text: []const u8) Allocator.Error!Name {
        if ((n.ends.items.len + 1) * 2 > n.table.len) try n.grow(gpa);
        const h = hash(text);
        const slot = switch (n.probeFrom(text, h, h & (n.table.len - 1))) {
            .found => |f| return f,
            .empty => |s| s,
        };
        assert(n.table[slot] == 0);
        const name = try n.append(gpa, text);
        n.table[slot] = (@as(u64, h) << 32) | (@as(u64, name) + 1);
        assert(n.ends.items.len * 2 <= n.table.len);
        return name;
    }

    /// Interns every text of `texts` and appends their names to `out`: the same names, in
    /// the same numbering, as interning them one by one.
    pub fn internBatch(
        n: *Names,
        gpa: Allocator,
        texts: []const []const u8,
        out: *std.ArrayList(Name),
    ) Allocator.Error!void {
        // ponytail: one by one; the slot-order sweep (BATCH_MIN 4096) when flat-1M asks.
        const before = out.items.len;
        assert(texts.len <= NAMES_MAX);
        try out.ensureUnusedCapacity(gpa, texts.len);
        try n.reserve(gpa, texts.len);
        for (texts) |t| out.appendAssumeCapacity(try n.intern(gpa, t));
        assert(out.items.len == before + texts.len);
    }

    const Probe = union(enum) { found: Name, empty: usize };

    fn probeFrom(n: *const Names, text: []const u8, h: u32, start: usize) Probe {
        assert(std.math.isPowerOfTwo(n.table.len));
        const mask = n.table.len - 1;
        var slot = start;
        for (0..n.table.len) |_| {
            const e = n.table[slot];
            if (e == 0) return .{ .empty = slot };
            const name: Name = @as(u32, @truncate(e)) - 1;
            assert(name < n.len());
            if (@as(u32, @intCast(e >> 32)) == h and std.mem.eql(u8, n.get(name), text)) {
                return .{ .found = name };
            }
            slot = (slot + 1) & mask;
        }
        unreachable; // the table is never full (load <= 1/2)
    }

    fn append(n: *Names, gpa: Allocator, text: []const u8) Allocator.Error!Name {
        assert(n.len() < NAMES_MAX);
        assert(n.bytes.items.len + text.len < std.math.maxInt(u32));
        try n.bytes.ensureUnusedCapacity(gpa, text.len);
        try n.ends.ensureUnusedCapacity(gpa, 1);
        n.bytes.appendSliceAssumeCapacity(text);
        n.ends.appendAssumeCapacity(@intCast(n.bytes.items.len));
        return n.len() - 1;
    }

    fn grow(n: *Names, gpa: Allocator) Allocator.Error!void {
        const new_len = @max(n.table.len * 2, 64);
        assert(std.math.isPowerOfTwo(new_len));
        const table = try gpa.alloc(u64, new_len);
        @memset(table, 0);
        const mask = new_len - 1;
        for (n.table) |e| {
            if (e == 0) continue;
            var slot: usize = @as(usize, @intCast(e >> 32)) & mask;
            while (table[slot] != 0) slot = (slot + 1) & mask;
            table[slot] = e;
        }
        gpa.free(n.table);
        n.table = table;
        assert(n.ends.items.len * 2 <= n.table.len);
        assert(std.math.isPowerOfTwo(n.table.len));
    }
};

/// A name with a tie-breaking tag (`Names.sortByText`).
pub const NameTag = struct { name: Name, tag: u32 };

fn lessTag(n: *const Names, a: NameTag, b: NameTag) bool {
    return switch (n.cmp(a.name, b.name)) {
        .lt => true,
        .gt => false,
        .eq => a.tag < b.tag,
    };
}

/// Appends the first `chars` base32 digits of `h`, most significant first, in the format's
/// id alphabet. Asserts `chars` is 1..=13.
pub fn pushBase32(gpa: Allocator, h: u64, chars: u32, out: *std.ArrayList(u8)) !void {
    assert(chars >= 1);
    assert(chars <= 13);
    const before = out.items.len;
    try out.ensureUnusedCapacity(gpa, chars);
    for (0..chars) |i| {
        const shift: i32 = 64 - 5 * (@as(i32, @intCast(i)) + 1);
        const digit = if (shift >= 0) (h >> @intCast(shift)) & 31 else (h << @intCast(-shift)) & 31;
        out.appendAssumeCapacity(format.ID_ALPHABET[@intCast(digit)]);
    }
    assert(out.items.len - before == chars);
}

/// Sorts `(key, index)` pairs whose indices are ascending by (key, index): LSD radix on the
/// key (a digit every key shares is skipped) at 2^12 pairs and above. `tmp` is scratch of
/// the same length.
pub fn radixSort(v: []KeyIdx, tmp: []KeyIdx) []KeyIdx {
    assert(tmp.len == v.len);
    if (v.len < RADIX_MIN) {
        std.mem.sort(KeyIdx, v, {}, lessKeyIdx);
        return v;
    }
    var counts: [DIGITS][1 << KEY_DIGIT_BITS]u32 = @splat(@splat(0));
    for (v) |e| {
        inline for (0..DIGITS) |d| counts[d][digitOf(e.key, d)] += 1;
    }
    var src = v;
    var dst = tmp;
    for (&counts, 0..) |*c, d| {
        if (std.mem.indexOfScalar(u32, c, @intCast(v.len)) != null) continue;
        var sum: u32 = 0;
        for (c) |*k| {
            const here = k.*;
            k.* = sum;
            sum += here;
        }
        assert(sum == v.len);
        for (src) |e| {
            const slot = &c[digitOf(e.key, d)];
            dst[slot.*] = e;
            slot.* += 1;
        }
        std.mem.swap([]KeyIdx, &src, &dst);
    }
    if (src.len > 1) assert(!lessKeyIdx({}, src[1], src[0]));
    return src;
}

fn digitOf(k: u64, d: usize) usize {
    const shift: u6 = @intCast(d * KEY_DIGIT_BITS);
    return @intCast((k >> shift) & ((1 << KEY_DIGIT_BITS) - 1));
}

/// Sorts `v` ascending by handle and drops repeats in place; returns the distinct prefix.
pub fn sortDedup(v: []Name) []Name {
    std.mem.sortUnstable(Name, v, {}, std.sort.asc(Name));
    var k: usize = 0;
    for (v) |x| {
        if (k > 0 and v[k - 1] == x) continue;
        v[k] = x;
        k += 1;
    }
    assert(k <= v.len);
    for (1..@max(1, k)) |i| assert(v[i - 1] < v[i]);
    return v[0..k];
}

/// Orders rows by (key, idx): the sort the radix sort must equal.
pub fn lessKeyIdx(_: void, a: KeyIdx, b: KeyIdx) bool {
    if (a.key != b.key) return a.key < b.key;
    return a.idx < b.idx;
}

/// Multiply-rotate hash over 8-byte words, folded to 32 bits.
pub fn hash(text: []const u8) u32 {
    const K: u64 = 0x517c_c1b7_2722_0a95;
    var h: u64 = text.len;
    var i: usize = 0;
    while (i + 8 <= text.len) : (i += 8) {
        const w = std.mem.readInt(u64, text[i..][0..8], .little);
        h = (std.math.rotl(u64, h, 5) ^ w) *% K;
    }
    var tail: [8]u8 = @splat(0);
    assert(text.len - i < 8);
    @memcpy(tail[0 .. text.len - i], text[i..]);
    h = (std.math.rotl(u64, h, 5) ^ std.mem.readInt(u64, &tail, .little)) *% K;
    return @as(u32, @truncate((h ^ (h >> 29)) >> 32)) ^ @as(u32, @truncate(h));
}

const testing = std.testing;

test "text sorts equal a stable sort by cmp" {
    const gpa = testing.allocator;
    var n: Names = .{};
    defer n.deinit(gpa);
    var pool: [8]Name = undefined;
    for ([_][]const u8{ "b", "a10", "", "a", "a1", "B", "a" }, 0..) |t, i| {
        pool[i] = try n.intern(gpa, t);
    }
    pool[7] = NONE;
    var seed: u32 = 0x9e37_79b9;
    for (0..40) |len| {
        var want: [40]NameTag = undefined;
        var got: [40]NameTag = undefined;
        for (0..len) |i| {
            seed = seed *% 1_664_525 +% 1_013_904_223;
            want[i] = .{ .name = pool[(seed >> 16) % pool.len], .tag = @intCast(i) };
        }
        got = want;
        std.sort.insertion(NameTag, want[0..len], &n, lessTextOnly);
        n.sortByText(got[0..len]);
        try testing.expectEqualSlices(NameTag, want[0..len], got[0..len]);
        var names: [40]Name = undefined;
        for (0..len) |i| names[i] = want[i].name;
        var sorted = names;
        n.sort(sorted[0..len]);
        try testing.expectEqualSlices(Name, names[0..len], sorted[0..len]);
    }
}

fn lessTextOnly(n: *const Names, a: NameTag, b: NameTag) bool {
    return n.cmp(a.name, b.name) == .lt;
}

test "sortDedup sorts and keeps one of each handle" {
    var v = [_]Name{ 5, 3, 5, 1, 3, 3, 9 };
    try testing.expectEqualSlices(Name, &.{ 1, 3, 5, 9 }, sortDedup(&v));
    var one = [_]Name{7};
    try testing.expectEqualSlices(Name, &.{7}, sortDedup(&one));
    try testing.expectEqual(@as(usize, 0), sortDedup(v[0..0]).len);
    var same = [_]Name{ 2, 2, 2 };
    try testing.expectEqualSlices(Name, &.{2}, sortDedup(&same));
}

test "interning dedups and survives growth" {
    const gpa = testing.allocator;
    var n: Names = .{};
    defer n.deinit(gpa);
    var ids: [2000]Name = undefined;
    var buf: [16]u8 = undefined;
    for (&ids, 0..) |*id, i| id.* = try n.intern(gpa, try std.fmt.bufPrint(&buf, "n{d}", .{i}));
    for (ids, 0..) |id, i| {
        const t = try std.fmt.bufPrint(&buf, "n{d}", .{i});
        try testing.expectEqualStrings(t, n.get(id));
        try testing.expectEqual(id, try n.intern(gpa, t));
    }
    try testing.expectEqual(@as(?Name, null), n.find("absent"));
    try testing.expectEqual(std.math.Order.lt, n.cmp(ids[1], ids[10]));
    try testing.expectEqual(std.math.Order.lt, n.cmp(NONE, ids[0]));
}

test "a batch interns like one by one" {
    const gpa = testing.allocator;
    const cases = [_][2]usize{ .{ 0, 0 }, .{ 100, 50 }, .{ 5000, 0 }, .{ 20_000, 7000 } };
    for (cases) |c| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var seq: Names = .{};
        defer seq.deinit(gpa);
        for (0..c[1]) |k| _ = try seq.intern(gpa, try std.fmt.allocPrint(a, "t{d}", .{k * 3}));
        var batch = try seq.clone(gpa);
        defer batch.deinit(gpa);
        const texts = try a.alloc([]const u8, c[0]);
        const want = try a.alloc(Name, c[0]);
        for (texts, want, 0..) |*t, *w, k| {
            t.* = try std.fmt.allocPrint(a, "t{d}", .{(k * 7919) % (@max(c[0], 1) * 2 / 3 + 1)});
            w.* = try seq.intern(gpa, t.*);
        }
        var got: std.ArrayList(Name) = .empty;
        defer got.deinit(gpa);
        try got.append(gpa, 7);
        try batch.internBatch(gpa, texts, &got);
        try testing.expectEqualSlices(Name, want, got.items[1..]);
        try testing.expectEqual(seq.len(), batch.len());
        for (0..seq.len()) |i| {
            try testing.expectEqualStrings(seq.get(@intCast(i)), batch.get(@intCast(i)));
            try testing.expectEqual(@as(?Name, @intCast(i)), batch.find(seq.get(@intCast(i))));
        }
    }
}

test "base32 is the reference value" {
    const gpa = testing.allocator;
    var s: std.ArrayList(u8) = .empty;
    defer s.deinit(gpa);
    try pushBase32(gpa, std.math.maxInt(u64), 6, &s);
    try testing.expectEqualStrings("zzzzzz", s.items);
    s.clearRetainingCapacity();
    try pushBase32(gpa, 0, 13, &s);
    try testing.expectEqualStrings("0000000000000", s.items);
    s.clearRetainingCapacity();
    try pushBase32(gpa, 1 << 59, 2, &s);
    try testing.expectEqualStrings("10", s.items);
}

test "radix sort equals a comparison sort" {
    const gpa = testing.allocator;
    var seed: u64 = 0x2545_f491_4f6c_dd1d;
    for ([_]usize{ 10, 5000, 70_000 }) |len| {
        const v = try gpa.alloc(KeyIdx, len);
        defer gpa.free(v);
        const tmp = try gpa.alloc(KeyIdx, len);
        defer gpa.free(tmp);
        const want = try gpa.alloc(KeyIdx, len);
        defer gpa.free(want);
        for (v, 0..) |*e, i| {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            e.* = .{ .key = seed % 5000, .idx = @intCast(i) };
        }
        @memcpy(want, v);
        std.mem.sort(KeyIdx, want, {}, lessKeyIdx);
        try testing.expectEqualSlices(KeyIdx, want, radixSort(v, tmp));
    }
}
