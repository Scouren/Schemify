//! Changed line ranges of an embedded body or code block. The diff owns the ranges and
//! the records own the source bytes. The line alignment table is temporary.

const std = @import("std");
const assert = std.debug.assert;
const format = @import("../format/format.zig");
const Record = @import("record.zig").RecordBuf;
const Allocator = std.mem.Allocator;

/// Half-open line ranges in a changed record, zero-based on each side.
pub const Hunk = struct {
    row: u32,
    old: [2]u32,
    new: [2]u32,
    /// A changed middle too large to align is shown whole.
    whole: bool = false,
};

/// Appends the edits between two optional records, preserving unchanged internal lines.
pub fn append(
    scratch: Allocator,
    arena: Allocator,
    out: *std.ArrayList(Hunk),
    row: u32,
    before: ?Record,
    after: ?Record,
) Allocator.Error!void {
    const old = if (before) |r| r.verbatim else &.{};
    const new = if (after) |r| r.verbatim else &.{};
    assert(old.len < format.NONE);
    assert(new.len < format.NONE);
    var first: u32 = 0;
    while (first < @min(old.len, new.len) and std.mem.eql(u8, old[first], new[first])) first += 1;
    var oe: u32 = @intCast(old.len);
    var ne: u32 = @intCast(new.len);
    while (oe > first and ne > first and std.mem.eql(u8, old[oe - 1], new[ne - 1])) {
        oe -= 1;
        ne -= 1;
    }
    if (oe == first and ne == first) return;
    var h: Hunk = .{ .row = row, .old = .{ first, oe }, .new = .{ first, ne } };
    if (first == oe or first == ne) return out.append(arena, h);
    const map = try format.alignLines(scratch, old[first..oe], new[first..ne]) orelse {
        h.whole = true;
        return out.append(arena, h);
    };
    defer scratch.free(map);
    for (map, first..) |index, oi| {
        if (index == format.NONE) continue;
        const ni = first + index;
        h.old[1] = @intCast(oi);
        h.new[1] = ni;
        if (h.old[0] != oi or h.new[0] != ni) try out.append(arena, h);
        h.old[0] = @intCast(oi + 1);
        h.new[0] = ni + 1;
    }
    h.old[1] = oe;
    h.new[1] = ne;
    if (h.old[0] != oe or h.new[0] != ne) try out.append(arena, h);
}
