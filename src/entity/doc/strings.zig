//! Record texts -> `Sym` handles (one arena per document, one per project), and record id text ->
//! `ObjId`. ids and texts as narrow integers;: the id alphabet.
//!
//! `Strings` is one byte arena plus an open-addressing table (linear probing, load < 1/2,
//! power-of-two length, 0 = empty else `sym + 1`). Strings are never freed; what edits
//! intern is counted against `settled` so `outgrown` tells the document to rebuild.
//! Capacities: `SYMS_MAX` strings, `BYTES_MAX` bytes (asserted). Allocation failure leaves
//! the arena as it was.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");

/// Most strings one arena interns.
const SYMS_MAX: u32 = 1 << 24;
/// Largest arena in bytes.
pub const BYTES_MAX: usize = 1 << 31;
/// Bit 31 of an `ObjId`: the low bits are a `Sym` of the id text.
const ALIAS: u32 = 1 << 31;

/// Handle of an interned string; valid only for the arena that interned it.
pub const Sym = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    /// Returns the handle of string index `i`.
    pub fn of(i: u32) Sym {
        assert(i < SYMS_MAX);
        const s: Sym = @fromBackingInt(@intCast(i));
        assert(s != .none);
        return s;
    }

    /// Returns the string index.
    pub fn index(s: Sym) u32 {
        assert(s != .none);
        assert(@backingInt(s) < SYMS_MAX);
        return @backingInt(s);
    }
};

/// A record id as stored in tables. A 6-char id is its base32 value, most significant
/// digit first (30 bits, orders like the text, needs no arena). Any other length is
/// `ALIAS | sym` of its text in the document arena.
pub const ObjId = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    /// Decodes a 6-char id to its 30-bit value; null for any other text.
    pub fn decode(text: []const u8) ?ObjId {
        if (text.len != format.ID_LEN_NEW) return null;
        var v: u32 = 0;
        for (text) |b| {
            const d = DIGIT[b];
            if (d == NOT_DIGIT) return null;
            v = (v << 5) | d;
        }
        assert(v < 1 << 30);
        assert(format.isId(text));
        return @fromBackingInt(@intCast(v));
    }

    /// Returns the id of `text` without interning; null when `text` is not an id or is an
    /// alias this arena never saw (so no record carries it).
    pub fn find(text: []const u8, strings: *const Strings) ?ObjId {
        if (!format.isId(text)) return null;
        assert(text.len > 0);
        const id = decode(text) orelse blk: {
            const s = strings.find(text) orelse return null;
            break :blk aliasOf(s);
        };
        assert(id != .none);
        return id;
    }

    /// Returns the id of `text`, interning an alias when it is not 6 chars long.
    pub fn intern(gpa: Allocator, text: []const u8, strings: *Strings) Allocator.Error!ObjId {
        assert(format.isId(text));
        const id = decode(text) orelse aliasOf(try strings.intern(gpa, text));
        assert(id != .none);
        return id;
    }

    /// Returns whether this id's text lives in the document arena (it is not 6 chars).
    pub fn isAlias(id: ObjId) bool {
        assert(id != .none);
        return @backingInt(id) & ALIAS != 0;
    }

    /// Writes the id text into `buf` (at most 13 bytes) and returns it. An alias returns
    /// the arena text instead and leaves `buf` alone.
    pub fn str(id: ObjId, strings: *const Strings, buf: *[13]u8) []const u8 {
        assert(id != .none);
        if (id.isAlias()) return strings.get(Sym.of(@backingInt(id) & ~ALIAS));
        const v = @backingInt(id);
        assert(v < 1 << 30);
        for (0..format.ID_LEN_NEW) |i| {
            const shift: u5 = @intCast(5 * (format.ID_LEN_NEW - 1 - i));
            buf[i] = format.ID_ALPHABET[(v >> shift) & 31];
        }
        return buf[0..format.ID_LEN_NEW];
    }

    /// Returns the id text in `arena` (cold path).
    pub fn dupe(id: ObjId, arena: Allocator, strings: *const Strings) Allocator.Error![]u8 {
        var buf: [13]u8 = undefined;
        assert(id != .none);
        const out = try arena.dupe(u8, id.str(strings, &buf));
        assert(format.isId(out));
        return out;
    }
};

/// Interned strings of one document: a byte arena plus an open-addressing table.
pub const Strings = struct {
    bytes: std.ArrayList(u8) = .empty,
    /// End offset of symbol `i`; it starts where symbol `i - 1` ends.
    ends: std.ArrayList(u32) = .empty,
    /// 0 = empty, else `sym + 1`. Power-of-two length (or 0 before the first intern).
    table: []u32 = &.{},
    /// `(strings, bytes)` at the last load or rebuild: everything after is edit output.
    settled: [2]u32 = .{ 0, 0 },

    /// Frees the arena.
    pub fn deinit(s: *Strings, gpa: Allocator) void {
        assert(s.ends.items.len <= SYMS_MAX);
        assert(s.bytes.items.len < BYTES_MAX);
        s.bytes.deinit(gpa);
        s.ends.deinit(gpa);
        gpa.free(s.table);
        s.* = undefined;
    }

    /// Returns a deep copy.
    pub fn clone(s: *const Strings, gpa: Allocator) Allocator.Error!Strings {
        var out: Strings = .{ .settled = s.settled };
        errdefer out.deinit(gpa);
        out.bytes = try s.bytes.clone(gpa);
        out.ends = try s.ends.clone(gpa);
        out.table = try gpa.dupe(u32, s.table);
        assert(out.ends.items.len == s.ends.items.len);
        assert(out.bytes.items.len == s.bytes.items.len);
        return out;
    }

    /// Returns the number of interned strings.
    pub fn len(s: *const Strings) u32 {
        assert(s.ends.items.len <= SYMS_MAX);
        return @intCast(s.ends.items.len);
    }

    /// Returns the text of `sym`; asserts it was interned by this arena.
    pub fn get(s: *const Strings, sym: Sym) []const u8 {
        const i = sym.index();
        assert(i < s.ends.items.len);
        const start = if (i == 0) 0 else s.ends.items[i - 1];
        assert(start <= s.ends.items[i]);
        return s.bytes.items[start..s.ends.items[i]];
    }

    /// Returns the symbol of `text` if interned, without interning it.
    pub fn find(s: *const Strings, text: []const u8) ?Sym {
        assert(text.len < BYTES_MAX);
        if (s.table.len == 0) return null;
        return switch (s.probe(text)) {
            .found => |sym| sym,
            .empty => null,
        };
    }

    /// Interns `text`, returning the existing symbol when already present.
    pub fn intern(s: *Strings, gpa: Allocator, text: []const u8) Allocator.Error!Sym {
        if ((s.ends.items.len + 1) * 2 > s.table.len) try s.grow(gpa);
        const slot = switch (s.probe(text)) {
            .found => |sym| return sym,
            .empty => |slot| slot,
        };
        assert(s.len() < SYMS_MAX);
        assert(s.bytes.items.len + text.len < BYTES_MAX);
        try s.bytes.ensureUnusedCapacity(gpa, text.len);
        try s.ends.ensureUnusedCapacity(gpa, 1);
        const sym = Sym.of(s.len());
        s.bytes.appendSliceAssumeCapacity(text);
        s.ends.appendAssumeCapacity(@intCast(s.bytes.items.len));
        s.table[slot] = @backingInt(sym) + 1;
        assert(std.mem.eql(u8, s.get(sym), text));
        return sym;
    }

    /// Marks what is interned now as loaded (not edit output).
    pub fn settle(s: *Strings) void {
        s.settled = .{ s.len(), @intCast(s.bytes.items.len) };
        assert(!s.outgrown(1));
    }

    /// Returns whether edits interned `k` times as many strings or bytes as were loaded
    /// (and at least `k`*2^16 strings or `k` MiB): the document is rebuilt then.
    pub fn outgrown(s: *const Strings, k: u32) bool {
        assert(k >= 1);
        const n = s.settled[0];
        const b = s.settled[1];
        assert(n <= s.len());
        assert(b <= s.bytes.items.len);
        const dn: u64 = s.len() - n;
        const db: u64 = s.bytes.items.len - b;
        const kk: u64 = k;
        return (dn >= kk << 16 and dn >= @as(u64, n) * kk) or
            (db >= kk << 20 and db >= @as(u64, b) * kk);
    }

    const Probe = union(enum) { found: Sym, empty: usize };

    /// Finds `text`'s symbol, or the empty slot where it belongs. Bounded: load < 1/2.
    fn probe(s: *const Strings, text: []const u8) Probe {
        assert(std.math.isPowerOfTwo(s.table.len));
        assert(s.ends.items.len < s.table.len);
        const mask = s.table.len - 1;
        var slot: usize = @intCast(hash(text) & mask);
        for (0..s.table.len) |_| {
            const e = s.table[slot];
            if (e == 0) return .{ .empty = slot };
            if (std.mem.eql(u8, s.get(Sym.of(e - 1)), text)) return .{ .found = Sym.of(e - 1) };
            slot = (slot + 1) & mask;
        }
        unreachable; // the load factor stays below 1/2, so a probe meets an empty slot
    }

    fn grow(s: *Strings, gpa: Allocator) Allocator.Error!void {
        const n = @max(s.table.len * 2, 64);
        assert(std.math.isPowerOfTwo(n));
        const table = try gpa.alloc(u32, n);
        @memset(table, 0);
        gpa.free(s.table);
        s.table = table;
        for (0..s.len()) |i| {
            const slot = switch (s.probe(s.get(Sym.of(@intCast(i))))) {
                .found => unreachable, // strings are distinct
                .empty => |slot| slot,
            };
            s.table[slot] = @as(u32, @intCast(i)) + 1;
        }
        assert(s.ends.items.len * 2 < s.table.len);
    }
};

const NOT_DIGIT: u8 = std.math.maxInt(u8);
/// Byte -> Crockford digit value, built from the id alphabet at compile time.
const DIGIT: [256]u8 = blk: {
    var t: [256]u8 = @splat(NOT_DIGIT);
    for (format.ID_ALPHABET, 0..) |c, i| t[c] = i;
    break :blk t;
};

fn aliasOf(s: Sym) ObjId {
    const i = s.index();
    assert(i < ALIAS);
    const id: ObjId = @fromBackingInt(@intCast(ALIAS | i));
    assert(id != .none);
    return id;
}

/// Multiply-rotate hash over 8-byte little-endian words, deterministic (no seed).
fn hash(text: []const u8) u64 {
    const K: u64 = 0x517c_c1b7_2722_0a95;
    var h: u64 = text.len;
    var i: usize = 0;
    while (i + 8 <= text.len) : (i += 8) {
        const w = std.mem.readInt(u64, text[i..][0..8], .little);
        h = (std.math.rotl(u64, h, 5) ^ w) *% K;
    }
    assert(i <= text.len);
    var tail: [8]u8 = @splat(0);
    @memcpy(tail[0 .. text.len - i], text[i..]);
    assert(text.len - i < 8);
    h = (std.math.rotl(u64, h, 5) ^ std.mem.readInt(u64, &tail, .little)) *% K;
    return h ^ (h >> 29);
}

test "interning dedups and survives growth" {
    const gpa = std.testing.allocator;
    var s: Strings = .{};
    defer s.deinit(gpa);
    var syms: [1000]Sym = undefined;
    var buf: [16]u8 = undefined;
    for (&syms, 0..) |*sym, i| sym.* = try s.intern(gpa, try std.fmt.bufPrint(&buf, "n{d}", .{i}));
    for (syms, 0..) |sym, i| {
        const t = try std.fmt.bufPrint(&buf, "n{d}", .{i});
        try std.testing.expectEqualStrings(t, s.get(sym));
        try std.testing.expectEqual(sym, try s.intern(gpa, t));
        try std.testing.expectEqual(sym, s.find(t).?);
    }
    try std.testing.expectEqual(null, s.find("missing"));
    try std.testing.expectEqual(1000, s.len());
    const e = try s.intern(gpa, "");
    try std.testing.expectEqualStrings("", s.get(e));
}

test "ids round trip and order like text" {
    const gpa = std.testing.allocator;
    var s: Strings = .{};
    defer s.deinit(gpa);
    var buf: [13]u8 = undefined;
    for ([_][]const u8{ "000000", "0gsrp0", "zzzzzz", "1j446r" }) |t| {
        const id = try ObjId.intern(gpa, t, &s);
        try std.testing.expect(!id.isAlias());
        try std.testing.expectEqualStrings(t, id.str(&s, &buf));
    }
    try std.testing.expect(@backingInt(ObjId.decode("0gsrp0").?) <
        @backingInt(ObjId.decode("1j446r").?));
    const short = try ObjId.intern(gpa, "0abc", &s);
    try std.testing.expect(short.isAlias());
    try std.testing.expectEqualStrings("0abc", short.str(&s, &buf));
    try std.testing.expectEqual(short, ObjId.find("0abc", &s).?);
    try std.testing.expectEqual(null, ObjId.find("0abd", &s));
    try std.testing.expectEqual(null, ObjId.find("ABC", &s));
    try std.testing.expectEqual(null, ObjId.decode("0gsrpi"));
}
