//! Records through grid symmetries: every coordinate, orientation and arc angle of a
//! `doc.RecordBuf` mapped through a `tool.Xform`, the pivot an in-place turn uses, and grid
//! snapping.
//!
//! Texts are rewritten in the caller's arena (the record's slots point into it after a
//! map). A coordinate that does not parse makes the map return false with the record
//! partly mapped (records read from a `doc.Document` always parse). Allocation failure is
//! the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const format = @import("../format/format.zig");
const geometry = @import("geometry.zig");

const Orient = format.Orient;
const RecordBuf = doc.RecordBuf;
const Pt = geometry.Pt;
/// `format.formatCoord`'s buffer (format does not re-export its size).
const CoordBuf = std.meta.Child(@FieldType(std.meta.ArgsTuple(@TypeOf(format.formatCoord)), "1"));

/// A grid symmetry then a translation: `p ↦ m·p + t` (the value type of `tool.Xform`,
/// which the editor converts field for field; scene does not import the tool module).
pub const Xform = struct {
    m: [4]i8,
    t: [2]i64,

    /// No change.
    pub const identity: Xform = .{ .m = .{ 1, 0, 0, 1 }, .t = .{ 0, 0 } };
};

/// Maps a point, saturating at the `i32` range.
pub fn point(x: Xform, p: Pt) Pt {
    const px: i64 = p[0];
    const py: i64 = p[1];
    const q: Pt = .{
        geometry.sat(@as(i64, x.m[0]) * px + @as(i64, x.m[1]) * py + x.t[0]),
        geometry.sat(@as(i64, x.m[2]) * px + @as(i64, x.m[3]) * py + x.t[1]),
    };
    assert((x.m[0] == 0) != (x.m[1] == 0));
    return q;
}

/// The orientation of something oriented `o` after `x`.
pub fn orient(x: Xform, o: Orient) Orient {
    const r = geometry.compose(orientOf(x.m), o);
    assert(!isTranslation(x) or r == o);
    return r;
}

/// Maps an arc `(start, sweep)` in degrees (clockwise on screen): a mirror reverses the
/// direction, so the sweep stays and the start moves. Returns the new start in `[0, 360]`.
pub fn arcStart(x: Xform, start: f64, sweep: f64) f64 {
    const o = orientOf(x.m);
    var a = start;
    if (o.mirrored()) a = 180.0 - a - sweep;
    a += 90.0 * @as(f64, @floatFromInt(o.quarterTurns()));
    const r = remEuclid(a, 360.0);
    assert(std.math.isNan(r) or (r >= 0 and r <= 360.0));
    return r;
}

/// Whether `x` only translates.
pub fn isTranslation(x: Xform) bool {
    assert((x.m[0] == 0) != (x.m[1] == 0));
    return std.mem.eql(i8, &x.m, &.{ 1, 0, 0, 1 });
}

/// Rounds world coordinate `v` to the nearest multiple of `step` (ties away from zero),
/// saturating as an `as` cast (NaN is 0).
pub fn snap(v: f64, step: i32) i32 {
    assert(step > 0);
    const s: f64 = @floatFromInt(step);
    const r = satF64(@round(v / s) * s);
    assert(@rem(r, step) == 0 or r == std.math.minInt(i32) or r == std.math.maxInt(i32) or
        std.math.isNan(v));
    return r;
}

/// The shortest decimal text of `v` milli-units, in `arena`.
pub fn coord(arena: Allocator, v: i32) Allocator.Error![]const u8 {
    var buf: CoordBuf = undefined;
    const t = try arena.dupe(u8, format.formatCoord(v, &buf));
    assert(t.len > 0);
    return t;
}

/// The point an in-place turn pivots on: an instance's origin, a label's, port's, text's
/// or noconn's anchor, a wire's first end, a pin's position, a graphic's first point.
pub fn anchor(rec: *const RecordBuf) ?Pt {
    assert(rec.kind != .unknown);
    const at: usize = switch (rec.kind) {
        .inst => {
            const a = rec.findAttr("at") orelse return null;
            if (a.values.len < 2) return null;
            return .{ readCoord(a.values[0]) orelse return null, readCoord(a.values[1]) orelse
                return null };
        },
        .wire, .label, .port, .text, .noconn => 1,
        .pin, .shape => 2,
        .line, .rect, .circle, .arc, .poly, .stext => 0,
        else => return null,
    };
    if (at + 1 >= rec.fields.len) return null;
    return .{ readCoord(rec.fields[at]) orelse return null, readCoord(rec.fields[at + 1]) orelse
        return null };
}

/// Applies `x` to every coordinate, orientation and arc angle of `rec` (kinds without
/// geometry are unchanged). Returns false when a coordinate or word does not parse. Asserts
/// a geometry record has its kind's fields.
pub fn transform(arena: Allocator, rec: *RecordBuf, x: Xform) Allocator.Error!bool {
    const n = rec.fields.len;
    const ok = try mapRecord(arena, rec, x);
    assert(rec.fields.len == n);
    return ok;
}

fn mapRecord(a: Allocator, rec: *RecordBuf, x: Xform) Allocator.Error!bool {
    const f = rec.fields;
    switch (rec.kind) {
        .inst => {
            const at = findAttrMut(rec, "at") orelse return false;
            if (at.values.len != 3) return false;
            return try pair(a, at.values, 0, x) and orientSlot(&at.values[2], x);
        },
        .wire => return try pair(a, f, 1, x) and try pair(a, f, 3, x),
        .label, .port, .text => {
            assert(f.len >= 4);
            return try pair(a, f, 1, x) and orientSlot(&f[3], x);
        },
        .noconn => return pair(a, f, 1, x),
        .pin => return pair(a, f, 2, x),
        .line, .rect => return try pair(a, f, 0, x) and try pair(a, f, 2, x),
        .circle => return pair(a, f, 0, x),
        .arc => {
            assert(f.len >= 5);
            if (!try pair(a, f, 0, x)) return false;
            const s = std.fmt.parseFloat(f64, f[3]) catch return false;
            const w = std.fmt.parseFloat(f64, f[4]) catch return false;
            f[3] = try degrees(a, arcStart(x, s, w));
            return true;
        },
        .poly => return pairs(a, f, 0, x),
        .stext => {
            assert(f.len >= 3);
            return try pair(a, f, 0, x) and orientSlot(&f[2], x);
        },
        .shape => return mapShape(a, f, x),
        else => return true,
    }
}

/// `shape <id> <form> <values…>`: the rank-2 forms shifted by two fields.
fn mapShape(a: Allocator, f: [][]const u8, x: Xform) Allocator.Error!bool {
    if (f.len < 2) return false;
    assert(f.len >= 2);
    const form = f[1];
    if (std.mem.eql(u8, form, "arc") and f.len == 7) {
        if (!try pair(a, f, 2, x)) return false;
        const s = readCoord(f[5]) orelse return false;
        const w = readCoord(f[6]) orelse return false;
        const start = arcStart(x, @as(f64, @floatFromInt(s)) / 1000.0, @as(f64, @floatFromInt(w)) /
            1000.0);
        f[5] = try degrees(a, start);
        return true;
    }
    if (std.mem.eql(u8, form, "circle") and f.len == 5) return pair(a, f, 2, x);
    const pts = std.mem.eql(u8, form, "line") or std.mem.eql(u8, form, "rect") or
        std.mem.eql(u8, form, "poly");
    if (!pts) return false;
    return pairs(a, f, 2, x);
}

/// Maps every whole pair from field `from` on.
fn pairs(a: Allocator, f: [][]const u8, from: usize, x: Xform) Allocator.Error!bool {
    var i = from;
    while (i + 1 < f.len) : (i += 2) if (!try pair(a, f, i, x)) return false;
    return true;
}

/// Maps the coordinate pair at slots `i, i + 1`.
fn pair(a: Allocator, f: [][]const u8, i: usize, x: Xform) Allocator.Error!bool {
    assert(i + 1 < f.len);
    const p: Pt = .{ readCoord(f[i]) orelse return false, readCoord(f[i + 1]) orelse return false };
    const q = point(x, p);
    f[i] = try coord(a, q[0]);
    f[i + 1] = try coord(a, q[1]);
    return true;
}

fn orientSlot(slot: *[]const u8, x: Xform) bool {
    const o = Orient.parse(slot.*) catch return false;
    slot.* = orient(x, o).asStr(); // static tag names
    return true;
}

/// The shortest text of an angle in `[0, 360)` with at most 3 fractional digits.
fn degrees(a: Allocator, v: f64) Allocator.Error![]const u8 {
    const milli = @mod(@as(i64, @intFromFloat(@round(v * 1000.0))), 360_000);
    assert(milli >= 0);
    assert(milli < 360_000);
    return coord(a, @intCast(milli));
}

fn findAttrMut(rec: *RecordBuf, key: []const u8) ?*doc.record.Attr {
    for (rec.attrs) |*at| if (std.mem.eql(u8, at.key, key)) return at;
    return null;
}

/// Parses a coordinate text; null when it is not one.
pub fn readCoord(s: []const u8) ?i32 {
    return format.parseCoord(s) catch null;
}

fn orientOf(m: [4]i8) Orient {
    for (geometry.ORIENT_MATRIX, 0..) |o, i| {
        if (std.mem.eql(i8, &o, &m)) return @fromBackingInt(@intCast(i));
    }
    unreachable; // a Xform's matrix is a grid symmetry
}

fn remEuclid(a: f64, b: f64) f64 {
    const r = @rem(a, b);
    return if (r < 0) r + b else r;
}

fn satF64(v: f64) i32 {
    if (std.math.isNan(v)) return 0;
    return @intFromFloat(std.math.clamp(@trunc(v), std.math.minInt(i32), std.math.maxInt(i32)));
}

test "a record maps through a turn and a flip; anchors are its pivots" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = try (try (try (try (try RecordBuf.init(.wire).field(a, "abc123")).field(a, "10"))
        .field(a, "0")).field(a, "20")).field(a, "0");
    try std.testing.expect(try transform(a, &w, .{ .m = .{ 0, -1, 1, 0 }, .t = .{ 0, 0 } }));
    try std.testing.expectEqualStrings("10", w.fields[2]);
    try std.testing.expectEqualStrings("20", w.fields[4]);
    try std.testing.expectEqual(Pt{ 0, 10_000 }, anchor(&w).?);
    try std.testing.expectEqual(@as(i32, 20_000), snap(15_000, 10_000));
    try std.testing.expectEqual(@as(i32, -20_000), snap(-15_000, 10_000));
    const flip: Xform = .{ .m = .{ -1, 0, 0, 1 }, .t = .{ 0, 0 } };
    try std.testing.expectEqual(@as(f64, 90.0), arcStart(flip, 0, 90));
}
