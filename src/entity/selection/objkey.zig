//! `ObjKey`: one selectable object of a document, `(table, key)` where `key` is the record's id for
//! id-keyed tables, else its row. Packed as `table << 32 | key` in a `u64`, so one integer compare
//! orders keys as the derived `Ord` on `(table, key)` does and a sorted selection is a sorted `u64`
//! column.

const std = @import("std");
const assert = std.debug.assert;
const doc = @import("../doc/doc.zig");

/// A document table (`doc.TableId`).
pub const TableId = doc.TableId;

/// A point in milli-units.
pub const Pt = [2]i32;

/// A selectable object: its table and its id or row.
pub const ObjKey = enum(u64) {
    _,

    /// The key of record `key` of table `t`.
    pub fn init(t: TableId, id: u32) ObjKey {
        const k: ObjKey = @fromBackingInt(@intCast((@as(u64, @backingInt(t)) << 32) | id));
        assert(k.table() == t);
        assert(k.key() == id);
        return k;
    }

    /// The record's table.
    pub fn table(k: ObjKey) TableId {
        assert(@backingInt(k) >> 32 < TableId.ALL.len);
        return @fromBackingInt(@intCast(@as(u8, @intCast(@backingInt(k) >> 32))));
    }

    /// The record's id (id-keyed tables) or row.
    pub fn key(k: ObjKey) u32 {
        assert(@sizeOf(ObjKey) == 8);
        return @truncate(@backingInt(k));
    }

    /// The `(table, key)` order.
    pub fn lessThan(_: void, a: ObjKey, b: ObjKey) bool {
        assert(@sizeOf(@TypeOf(a)) <= 16);
        return @backingInt(a) < @backingInt(b);
    }
};

/// A partial wire end: wire `obj` (table `wires`) at point `at`.
pub const End = struct {
    obj: ObjKey,
    at: Pt,

    /// The `(ObjKey, Pt)` tuple order.
    pub fn lessThan(_: void, a: End, b: End) bool {
        assert(@sizeOf(@TypeOf(a)) <= 16);
        if (a.obj != b.obj) return @backingInt(a.obj) < @backingInt(b.obj);
        if (a.at[0] != b.at[0]) return a.at[0] < b.at[0];
        return a.at[1] < b.at[1];
    }

    /// Whether both name the same end.
    pub fn eql(a: End, b: End) bool {
        assert(@sizeOf(End) == 16);
        return a.obj == b.obj and a.at[0] == b.at[0] and a.at[1] == b.at[1];
    }
};

comptime {
    assert(@sizeOf(ObjKey) == 8);
    assert(@sizeOf(End) == 16);
    assert(@sizeOf(TableId) == 1);
}

test "keys order as (table, key)" {
    const a = ObjKey.init(.instances, 7);
    const b = ObjKey.init(.wires, 0);
    const c = ObjKey.init(.wires, std.math.maxInt(u32));
    try std.testing.expect(ObjKey.lessThan({}, a, b));
    try std.testing.expect(ObjKey.lessThan({}, b, c));
    try std.testing.expectEqual(TableId.wires, c.table());
    try std.testing.expectEqual(@as(u32, 7), a.key());
}
