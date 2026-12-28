//! Tests of `snapshot.zig`: rows, epochs and spliced columns.

const std = @import("std");
const testing = std.testing;
const assert = std.debug.assert;
const snapshot = @import("snapshot.zig");
const Snapshots = snapshot.Snapshots;
const col = @import("schema.zig").col;

test "int and text read one cell" {
    const gpa = testing.allocator;
    var s = try Snapshots.init(gpa);
    defer s.deinit(gpa);
    try s.fill(gpa, .labels, col.labels.doc, u32, &.{ 7, 7 });
    try s.fill(gpa, .labels, col.labels.id, u32, &.{ 1, std.math.maxInt(u32) });
    try s.fill(gpa, .labels, col.labels.x, i32, &.{ -5, std.math.minInt(i32) });
    try s.fill(gpa, .labels, col.labels.y, i32, &.{ 0, 0 });
    try s.fill(gpa, .labels, col.labels.net, u32, &.{ 0, 0 });
    try s.fillStrings(gpa, .labels, col.labels.text, &.{ "", "out" });
    try s.fill(gpa, .nets, col.nets.width, u16, &.{std.math.maxInt(u16)});
    try testing.expectEqual(std.math.maxInt(u32), s.int(.labels, col.labels.id, 1).?);
    try testing.expectEqual(std.math.minInt(i32), s.int(.labels, col.labels.x, 1).?);
    try testing.expectEqual(-5, s.int(.labels, col.labels.x, 0).?);
    try testing.expectEqual(std.math.maxInt(u16), s.int(.nets, col.nets.width, 0).?);
    try testing.expectEqualStrings("", s.text(.labels, col.labels.text, 0).?);
    try testing.expectEqualStrings("out", s.text(.labels, col.labels.text, 1).?);
    try testing.expectEqual(null, s.int(.labels, col.labels.text, 0));
    try testing.expectEqual(null, s.text(.labels, col.labels.x, 0));
    try testing.expectEqual(null, s.int(.labels, col.labels.x, 2));
    try testing.expectEqual(null, s.text(.labels, col.labels.text, 2));
    try testing.expectEqual(null, s.int(.labels, 99, 0));
}

test "columns slice and validate" {
    const gpa = testing.allocator;
    var s = try Snapshots.init(gpa);
    defer s.deinit(gpa);
    try s.fill(gpa, .docs, col.docs.handle, u32, &.{ 7, 9 });
    try s.fill(gpa, .docs, col.docs.kind, u8, &.{ 1, 2 });
    try s.fill(gpa, .docs, col.docs.dirty, u8, &.{ 0, 1 });
    try s.fillStrings(gpa, .docs, col.docs.path, &.{ "a.shcomp", "b.shbench" });
    try testing.expectEqual(.docs, s.check().?);
    try s.fillStrings(gpa, .docs, col.docs.cell, &.{ "a", "" });
    try testing.expectEqual(null, s.check());
    try testing.expectEqual(2, s.rows(.docs));
    try testing.expectEqual(5, s.epoch(.docs));
    try testing.expect(s.hasDoc(9));
    try testing.expect(!s.hasDoc(8));
    try testing.expectEqualSlices(
        u8,
        &.{ 9, 0, 0, 0 },
        try s.columnBytes(0, col.docs.handle, 1, 1),
    );
    try testing.expectError(error.Range, s.columnBytes(0, col.docs.handle, 1, 2));
    try testing.expectError(
        error.Range,
        s.columnBytes(0, col.docs.handle, std.math.maxInt(u32), 2),
    );
    try testing.expectError(error.Column, s.columnBytes(0, col.docs.path, 0, 1));
    try testing.expectError(error.Column, s.columnBytes(0, 99, 0, 0));
    try testing.expectError(error.Table, s.columnBytes(99, 0, 0, 0));
    const need = try s.stringsLen(0, col.docs.cell, 0, 2);
    try testing.expectEqual(4 + 1 + 4, need);
    var wire: [9]u8 = undefined;
    s.writeStrings(0, col.docs.cell, 0, 2, &wire);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 'a', 0, 0, 0, 0 }, &wire);
    try testing.expectEqual(0, try s.stringsLen(0, col.docs.cell, 2, 0));
    try testing.expectError(error.Column, s.stringsLen(0, col.docs.handle, 0, 1));
    var copy = try s.clone(gpa);
    defer copy.deinit(gpa);
    try testing.expectEqualStrings("a", copy.text(.docs, col.docs.cell, 0).?);
}

const xs = "xxxx";

test "splices equal fills of the spliced rows" {
    const gpa = testing.allocator;
    var seed: u64 = 0x2545_f491_4f6c_dd1d;
    const next = struct {
        fn f(state: *u64, modulus: u64) u64 {
            state.* ^= state.* << 13;
            state.* ^= state.* >> 7;
            state.* ^= state.* << 17;
            return state.* % modulus;
        }
    }.f;
    var ids: std.ArrayList(u32) = .empty;
    defer ids.deinit(gpa);
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    var s = try Snapshots.init(gpa);
    defer s.deinit(gpa);
    for (0..400) |_| {
        const rows: u64 = ids.items.len;
        const start: usize = @intCast(next(&seed, rows + 1));
        const end = start + @as(usize, @intCast(@min(next(&seed, rows - start + 1), 3)));
        const count: usize = @intCast(next(&seed, 4));
        var new_ids: [3]u32 = undefined;
        for (new_ids[0..count]) |*id| id.* = @intCast(next(&seed, 1000));
        var new_names: [3][]const u8 = undefined;
        for (new_names[0..count]) |*n| n.* = xs[0..@intCast(next(&seed, 5))];
        try ids.replaceRange(gpa, start, end - start, new_ids[0..count]);
        try names.replaceRange(gpa, start, end - start, new_names[0..count]);
        const epoch = s.epoch(.wires);
        try s.splice(gpa, .wires, col.wires.id, u32, start, end, new_ids[0..count]);
        try s.spliceStrings(gpa, .labels, col.labels.text, start, end, new_names[0..count]);
        try testing.expectEqual(epoch +% 1, s.epoch(.wires));
        var filled = try Snapshots.init(gpa);
        defer filled.deinit(gpa);
        try filled.fill(gpa, .wires, col.wires.id, u32, ids.items);
        try filled.fillStrings(gpa, .labels, col.labels.text, names.items);
        const n: u32 = @intCast(ids.items.len);
        try testing.expectEqualSlices(
            u8,
            try filled.columnBytes(2, col.wires.id, 0, n),
            try s.columnBytes(2, col.wires.id, 0, n),
        );
        const a = s.tables[3].columns[col.labels.text];
        const b = filled.tables[3].columns[col.labels.text];
        try testing.expectEqualSlices(u8, b.bytes.items, a.bytes.items);
        try testing.expectEqualSlices(u32, b.ends.items, a.ends.items);
        assert(ids.items.len == names.items.len);
    }
}
