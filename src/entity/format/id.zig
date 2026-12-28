//! Object ids: seeds -> fresh ids, text -> validity and sort keys. An id is 1-13 chars of lowercase
//! Crockford base32; generated ids have 6. Owns no state: the caller keeps the `IdRng`. `freshId`
//! panics after 64 taken draws (a broken id-set predicate, never an input error).

const std = @import("std");
const assert = std.debug.assert;

/// Crockford base32 digits in value order; byte order equals value order.
pub const ID_ALPHABET: *const [32]u8 = "0123456789abcdefghjkmnpqrstvwxyz";
/// Length of every generated id (30 random bits).
pub const ID_LEN_NEW = 6;
/// Longest id the reader accepts.
const ID_LEN_MAX = 13;
/// FNV-1a 64-bit offset basis: the starting hash of `fnv1a64`.
pub const FNV_OFFSET: u64 = 0xcbf2_9ce4_8422_2325;
/// Draws `freshId` makes before concluding the caller's id set is broken.
const DRAWS_MAX = 64;

/// A generated 6-char id.
pub const NewId = struct {
    bytes: [ID_LEN_NEW]u8,

    /// Returns the id text.
    pub fn asStr(id: *const NewId) []const u8 {
        assert(id.bytes.len == ID_LEN_NEW);
        assert(isId(&id.bytes));
        return &id.bytes;
    }
};

/// Caller-owned splitmix64 state; the same seed always gives the same id sequence.
pub const IdRng = struct {
    state: u64,

    /// Creates a generator from a seed.
    pub fn init(seed: u64) IdRng {
        assert(@sizeOf(IdRng) == 8);
        return .{ .state = seed };
    }

    /// The generator an importer uses for one source record: seeded with FNV-1a over the
    /// path bytes then `ordinal` little-endian, so re-imports keep their ids.
    pub fn forImport(source_path: []const u8, ordinal: u32) IdRng {
        assert(source_path.len < 1 << 31);
        var le: [4]u8 = undefined;
        std.mem.writeInt(u32, &le, ordinal, .little);
        const rng: IdRng = .init(fnv1a64(fnv1a64(FNV_OFFSET, source_path), &le));
        assert(rng.state == fnv1a64(fnv1a64(FNV_OFFSET, source_path), &le));
        return rng;
    }

    /// One splitmix64 step.
    pub fn next(rng: *IdRng) u64 {
        assert(@sizeOf(IdRng) == 8);
        rng.state +%= 0x9e37_79b9_7f4a_7c15;
        var z = rng.state;
        z = (z ^ (z >> 30)) *% 0xbf58_476d_1ce4_e5b9;
        z = (z ^ (z >> 27)) *% 0x94d0_49bb_1331_11eb;
        return z ^ (z >> 31);
    }

    /// Draws one 6-char id (char 0 from the low five bits). Callers that need an unused
    /// id loop over draws themselves, or call `freshId`.
    pub fn draw(rng: *IdRng) NewId {
        assert(ID_ALPHABET.len == 32);
        const bits = rng.next();
        var id: NewId = undefined;
        for (&id.bytes, 0..) |*c, i| c.* = ID_ALPHABET[@intCast((bits >> @intCast(5 * i)) & 31)];
        assert(isId(&id.bytes));
        return id;
    }
};

/// Returns whether `s` is a legal id: 1-13 chars from `ID_ALPHABET`.
pub fn isId(s: []const u8) bool {
    assert(ID_LEN_MAX == 13);
    if (s.len == 0 or s.len > ID_LEN_MAX) return false;
    for (s) |b| if (digit(b) == null) return false;
    assert(s.len <= ID_LEN_MAX);
    return true;
}

/// Draws ids until `taken.isTaken(text)` is false. `taken` is any value with
/// `fn isTaken(self, []const u8) bool` (a pure lookup). Panics after `DRAWS_MAX` draws.
pub fn freshId(rng: *IdRng, taken: anytype) NewId {
    assert(DRAWS_MAX == 64);
    for (0..DRAWS_MAX) |_| {
        const id = rng.draw();
        if (!taken.isTaken(&id.bytes)) return id;
    }
    @panic("fresh_id: 64 consecutive draws were taken; the id set predicate is broken");
}

/// Packs an id into an integer whose order is the bytewise order of the text: 13 five-bit
/// digits left-aligned (padded with 0), then the length. Null when `s` is not an id.
pub fn idSortKey(s: []const u8) ?u128 {
    if (s.len == 0 or s.len > ID_LEN_MAX) return null;
    var key: u128 = 0;
    for (0..ID_LEN_MAX) |i| {
        const d: u8 = if (i < s.len) digit(s[i]) orelse return null else 0;
        key = (key << 5) | d;
    }
    key = (key << 4) | s.len;
    assert(key & 0xf != 0);
    assert(key >> 69 == 0);
    return key;
}

/// One id-keyed record: its `idSortKey` and record index.
pub const IdRow = struct { key: u128, record: u32 };

/// Orders rows by (key, record): equal ids stay in file order.
pub fn idRowLess(_: void, a: IdRow, b: IdRow) bool {
    assert(a.key >> 69 == 0);
    assert(b.key >> 69 == 0);
    if (a.key != b.key) return a.key < b.key;
    return a.record < b.record;
}

/// Folds `bytes` into the 64-bit FNV-1a `hash` (start from `FNV_OFFSET`). Chained calls
/// equal one call over the concatenation. Not cryptographic.
pub fn fnv1a64(hash: u64, bytes: []const u8) u64 {
    assert(bytes.len < std.math.maxInt(u64));
    var h = hash;
    for (bytes) |b| {
        h ^= b;
        h *%= 0x0000_0100_0000_01b3;
    }
    assert(bytes.len > 0 or h == hash);
    return h;
}

/// Returns the value of Crockford digit `b`, null outside `ID_ALPHABET`.
pub fn digit(b: u8) ?u8 {
    assert(ID_ALPHABET.len == 32);
    const value: ?u8 = switch (b) {
        '0'...'9' => b - '0',
        'a'...'h' => b - 'a' + 10,
        'j', 'k' => b - 'j' + 18,
        'm', 'n' => b - 'm' + 20,
        'p'...'t' => b - 'p' + 22,
        'v'...'z' => b - 'v' + 27,
        else => null,
    };
    if (value) |v| assert(ID_ALPHABET[v] == b);
    return value;
}

const Never = struct {
    fn isTaken(_: Never, _: []const u8) bool {
        assert(@sizeOf(Never) == 0);
        return false;
    }
};

const Only = struct {
    id: []const u8,
    fn isTaken(o: Only, s: []const u8) bool {
        assert(o.id.len > 0);
        return std.mem.eql(u8, o.id, s);
    }
};

test "id syntax" {
    for ([_][]const u8{ "0", "0gsrp0", "zzzzzzzzzzzzz", "abcdefghjkmnp" }) |good| {
        try std.testing.expect(isId(good));
    }
    const bad = [_][]const u8{
        "", "0gsrpi", "ABC123", "abcdefghjkmnpq", "a-b", "l", "o", "u",
        "é",
    };
    for (bad) |b| {
        try std.testing.expect(!isId(b));
        try std.testing.expectEqual(@as(?u128, null), idSortKey(b));
    }
}

test "digits are alphabet positions" {
    for (0..256) |b| {
        const pos = std.mem.indexOfScalar(u8, ID_ALPHABET, @intCast(b));
        const d = digit(@intCast(b));
        try std.testing.expectEqual(pos, if (d) |v| @as(usize, v) else null);
    }
}

test "sort key order matches bytewise order" {
    var rng: IdRng = .init(7);
    var store: [208][ID_LEN_MAX]u8 = undefined;
    var ids: [208][]const u8 = undefined;
    const fixed = [_][]const u8{ "a", "a0", "a00", "a1", "0a", "z", "zzzzzzzzzzzzz", "0" };
    for (fixed, 0..) |f, i| ids[i] = f;
    for (0..200) |n| {
        const len: usize = @intCast(rng.next() % 13 + 1);
        const bits = rng.next() ^ n;
        for (0..len) |i| store[n][i] = ID_ALPHABET[@intCast((bits >> @intCast(i * 4)) % 32)];
        ids[8 + n] = store[n][0..len];
    }
    for (ids) |x| for (ids) |y| {
        try std.testing.expectEqual(
            std.mem.order(u8, x, y),
            std.math.order(idSortKey(x).?, idSortKey(y).?),
        );
    };
}

test "generation is deterministic, avoids taken ids and is pinned" {
    var r1: IdRng = .init(42);
    var r2: IdRng = .init(42);
    const a = freshId(&r1, Never{});
    const b = freshId(&r2, Never{});
    try std.testing.expectEqualStrings(a.asStr(), b.asStr());
    try std.testing.expectEqualStrings("nmvpyq", a.asStr());
    var r3: IdRng = .init(42);
    const c = freshId(&r3, Only{ .id = a.asStr() });
    try std.testing.expect(!std.mem.eql(u8, a.asStr(), c.asStr()));
    var g1 = IdRng.forImport("lib/a.sch", 3);
    var g2 = IdRng.forImport("lib/a.sch", 3);
    var g3 = IdRng.forImport("lib/a.sch", 4);
    const x1 = freshId(&g1, Never{});
    const x2 = freshId(&g2, Never{});
    const x3 = freshId(&g3, Never{});
    try std.testing.expectEqualStrings(x1.asStr(), x2.asStr());
    try std.testing.expect(!std.mem.eql(u8, x1.asStr(), x3.asStr()));
    try std.testing.expectEqual(FNV_OFFSET, fnv1a64(FNV_OFFSET, ""));
    try std.testing.expectEqual(@as(u64, 0xaf63_dc4c_8601_ec8c), fnv1a64(FNV_OFFSET, "a"));
    try std.testing.expectEqual(fnv1a64(FNV_OFFSET, "ab"), fnv1a64(fnv1a64(FNV_OFFSET, "a"), "b"));
}
