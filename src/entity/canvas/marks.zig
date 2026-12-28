//! Recoloured primitives drawn on top of a scene table: selection highlight, visual-diff
//! tint, plugin marks. Same invariant and stamping as `CanvasPrims`: within an epoch a mark is
//! appended or killed in place (colour 0) and never moves; the log's kills carry kind
//! `.lines` and the mark index, and `appended[0]` is the marks pushed. Equality compares
//! marks only; a clone starts unstamped. Failure is `error.OutOfMemory`, leaving the marks
//! unchanged.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const log = @import("log.zig");
const CanvasPrims = @import("prims.zig").CanvasPrims;

/// The tables a mark can recolour (labels cannot be marked); values match `log.Table`.
pub const PrimKind = enum(u8) { line, rect, arc, polyline, polygon };

/// One mark.
pub const Mark = struct {
    /// Row in `kind`'s table, `< CanvasPrims.CAPACITY`.
    index: u32,
    /// `0xRRGGBBAA`; alpha 0 draws nothing (a killed mark is 0).
    color: u32,
    kind: PrimKind,
};

comptime {
    assert(@sizeOf(Mark) == 12);
    assert(Marks.CAPACITY <= 1 << log.ROW_BITS);
}

/// The marks of one scene table.
pub const Marks = struct {
    rows: std.MultiArrayList(Mark) = .empty,
    /// The epoch, and the marks killed since it began.
    log: log.Log = .{},

    /// Most marks: one per row of the five markable tables.
    pub const CAPACITY: u32 = 5 * CanvasPrims.CAPACITY;

    /// Frees the columns and the log.
    pub fn deinit(m: *Marks, gpa: Allocator) void {
        m.rows.deinit(gpa);
        m.log.deinit(gpa);
        m.* = undefined;
    }

    /// Appends a mark on row `index` of `kind`'s table in the prims the marks are drawn over.
    pub fn push(
        m: *Marks,
        gpa: Allocator,
        kind: PrimKind,
        index: u32,
        color: u32,
    ) error{OutOfMemory}!void {
        assert(m.rows.len < CAPACITY);
        assert(index < CanvasPrims.CAPACITY);
        try m.rows.append(gpa, .{ .index = index, .color = color, .kind = kind });
        assert(m.rows.items(.index)[m.rows.len - 1] == index);
    }

    /// Kills mark `mark` in place and logs it: its colour becomes 0, its kind and row stay.
    pub fn kill(m: *Marks, gpa: Allocator, mark: u32) error{OutOfMemory}!void {
        assert(mark < m.rows.len);
        try m.log.kill(gpa, .lines, mark);
        m.rows.items(.color)[mark] = 0;
        assert(m.rows.items(.color)[mark] == 0);
    }

    /// Gives unstamped marks the next epoch of `epochs` (the counter the prims use too).
    pub fn stamp(m: *Marks, epochs: *u64) void {
        m.log.stamp(epochs);
        assert(m.log.epoch != 0);
    }

    /// The epoch: 0 until `stamp`.
    pub fn epoch(m: *const Marks) u64 {
        return m.log.epochOf();
    }

    /// Where the marks' log stands now.
    pub fn cursor(m: *const Marks) log.Cursor {
        return m.log.cursor(m.lens());
    }

    /// How the marks changed since `c` (kills borrowed until the next write).
    pub fn changesSince(m: *const Marks, c: *const log.Cursor) log.Delta {
        return m.log.since(c, m.lens());
    }

    /// Mark equality: the same marks in the same order; the log is not compared.
    pub fn eql(a: *const Marks, b: *const Marks) bool {
        if (a.rows.len != b.rows.len) return false;
        const eq = std.mem.eql;
        return eq(PrimKind, a.rows.items(.kind), b.rows.items(.kind)) and
            eq(u32, a.rows.items(.index), b.rows.items(.index)) and
            eq(u32, a.rows.items(.color), b.rows.items(.color));
    }

    /// A copy with the same marks and no log.
    pub fn clone(m: *const Marks, gpa: Allocator) error{OutOfMemory}!Marks {
        const c: Marks = .{ .rows = try m.rows.clone(gpa) };
        assert(c.eql(m));
        assert(c.log.epoch == 0);
        return c;
    }

    fn lens(m: *const Marks) [log.KINDS]u32 {
        assert(m.rows.len <= CAPACITY);
        return .{ @intCast(m.rows.len), 0, 0, 0, 0, 0 };
    }
};

test "marks log their kills and appends" {
    const gpa = std.testing.allocator;
    var m: Marks = .{};
    defer m.deinit(gpa);
    var epochs: u64 = 0;
    try m.push(gpa, .line, 4, 0xff0000ff);
    try m.push(gpa, .rect, 2, 0xff0000ff);
    m.stamp(&epochs);
    const seen = m.cursor();
    try m.kill(gpa, 0);
    try m.push(gpa, .arc, 1, 0x00ff00ff);
    try std.testing.expectEqualSlices(u32, &.{ 0, 0xff0000ff, 0x00ff00ff }, m.rows.items(.color));
    try std.testing.expectEqual(PrimKind.line, m.rows.items(.kind)[0]);
    try std.testing.expectEqual(4, m.rows.items(.index)[0]);
    const d = m.changesSince(&seen).rows;
    try std.testing.expectEqual(1, d.killed.len);
    try std.testing.expectEqual(log.Table.lines, d.killed[0].kind);
    try std.testing.expectEqual(0, d.killed[0].row);
    try std.testing.expectEqual(log.Span{ .start = 2, .end = 3 }, d.appended[0]);
    var copy = try m.clone(gpa);
    defer copy.deinit(gpa);
    try std.testing.expect(copy.eql(&m));
    try std.testing.expect(copy.changesSince(&seen) == .rebuild);
    copy.stamp(&epochs);
    try std.testing.expectEqual(1, m.epoch());
    try std.testing.expectEqual(2, copy.epoch());
}
