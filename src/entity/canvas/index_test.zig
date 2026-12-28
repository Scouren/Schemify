//! Queries cover every row a brute-force box test finds, an index follows kills and appends (and
//! refuses a copy, a rebuilt or a shrunk table), dead rows do not widen the grid, `ascending`
//! equals sort + dedup, `merge` equals sort.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Allocator = std.mem.Allocator;

const canvas = @import("canvas.zig");
const log = @import("log.zig");
const row = @import("row.zig");
const sort = @import("index_sort.zig");
const Rng = @import("prims_test.zig").Rng;

const CanvasPrims = canvas.CanvasPrims;
const PrimIndex = canvas.PrimIndex;
const KINDS = log.KINDS;

const Shown = enum { all, live };

/// Oracle: every `shown` row of `t` whose box meets `b` is listed; each list ascends without
/// duplicates and stays inside its table.
fn expectCovers(t: *const CanvasPrims, b: [4]i32, got: *const canvas.Rows, shown: Shown) !void {
    for (got.kinds, 0..) |list, k| {
        const kind: log.Table = @fromBackingInt(@intCast(k));
        const rows = list.items;
        for (1..@max(rows.len, 1)) |i| try testing.expect(rows[i - 1] < rows[i]);
        for (rows) |r| try testing.expect(r < row.len(t, kind));
        for (0..row.len(t, kind)) |i| {
            const drawn = switch (shown) {
                .live => row.live(t, kind, i),
                .all => row.bounds(t, kind, i),
            };
            const r = drawn orelse continue;
            const meets = r[0] <= b[2] and r[2] >= b[0] and r[1] <= b[3] and r[3] >= b[1];
            if (!meets) continue;
            const at = std.sort.binarySearch(u32, rows, @as(u32, @intCast(i)), order);
            try testing.expect(at != null);
        }
    }
}

fn order(key: u32, item: u32) std.math.Order {
    return std.math.order(key, item);
}

/// A random query box around the `w` x `h` area at the origin, reaching `pad` past it.
fn queryBox(rng: *Rng, w: u64, h: u64, pad: i32) [4]i32 {
    const p: u64 = @intCast(pad);
    const x = rng.int(w + 2 * p) - pad;
    const y = rng.int(h + 2 * p) - pad;
    return .{ x, y, x + rng.int(200_000), y + rng.int(200_000) };
}

/// `n` random lines, rects, arcs (when `arcs`) and labels over 10^6 x 6*10^5 milli-units.
pub fn scatter(gpa: Allocator, rng: *Rng, n: usize, kinds: u64) !CanvasPrims {
    assert(kinds >= 3);
    var t: CanvasPrims = .{};
    errdefer t.deinit(gpa);
    for (0..n) |_| {
        const x = rng.int(1_000_000);
        const y = rng.int(600_000);
        switch (rng.next(kinds)) {
            0, 1 => |k| {
                // Operands in this order: the second corner's x, then its y.
                const w: u64 = if (k == 0) 50_000 else 20_000;
                const x1 = x + rng.int(w);
                const y1 = y + rng.int(if (k == 0) 9_000 else 20_000);
                const l: canvas.Line = .{ .x0 = x, .y0 = y, .x1 = x1, .y1 = y1, .layer = 1 };
                if (k == 0) try t.line(gpa, l) else try t.rect(gpa, withLayer(l, 4));
            },
            3 => {
                const r = rng.int(10_000);
                const a: canvas.Arc = .{
                    .cx = x,
                    .cy = y,
                    .r = r,
                    .start = 0,
                    .sweep = 360_000,
                    .layer = 4,
                };
                try t.arc(gpa, a);
            },
            4 => {
                var pts: [5][2]i32 = undefined;
                const k = 2 + rng.next(4);
                for (pts[0..k]) |*p| {
                    const px = x + rng.int(30_000);
                    p.* = .{ px, y + rng.int(30_000) };
                }
                try t.poly(gpa, pts[0..k], rng.next(2) == 0, 4, .plain);
            },
            5 => {
                const rot: u8 = @intCast(rng.next(4));
                const size = 1 + rng.int(8_000);
                const at: canvas.Text = .{ .x = x, .y = y, .size = size, .layer = 3, .rot = rot };
                try t.text(gpa, at, "abcdefg");
            },
            else => try t.text(gpa, .{ .x = x, .y = y, .size = 5_000, .layer = 3 }, "abc"),
        }
    }
    return t;
}

test "queries cover every row they should" {
    const gpa = testing.allocator;
    var rng: Rng = .init(0x9e37_79b9_7f4a_7c15);
    var t = try scatter(gpa, &rng, 3000, 4);
    defer t.deinit(gpa);
    try t.line(gpa, .{ .x0 = -5_000_000, .y0 = 0, .x1 = 5_000_000, .y1 = 0, .layer = 1 });
    var index = try PrimIndex.build(gpa, &t);
    defer index.deinit(gpa);
    var got: canvas.Rows = .{};
    defer got.deinit(gpa);
    for (0..200) |_| {
        const b = queryBox(&rng, 1_000_000, 600_000, 50_000);
        try index.query(gpa, &t, b, &got);
        try expectCovers(&t, b, &got, .all);
    }
    const wide: u32 = @intCast(t.lines.len - 1);
    try testing.expect(std.mem.indexOfScalar(u32, got.kinds[0].items, wide) != null);
}

/// One random edit step: a few kills of lines, rects or labels, then a few appends.
pub fn edit(gpa: Allocator, t: *CanvasPrims, rng: *Rng) !void {
    for (0..rng.next(4)) |_| {
        const kinds = [3]log.Table{ .lines, .rects, .texts };
        const kind = kinds[rng.next(3)];
        try t.kill(gpa, kind, @intCast(rng.next(row.len(t, kind))));
    }
    for (0..rng.next(6)) |_| {
        // Some land outside the extent the index was built over.
        const x = rng.int(1_400_000) - 200_000;
        const y = rng.int(900_000) - 150_000;
        switch (rng.next(3)) {
            0 => {
                const x1 = x + rng.int(30_000);
                try t.line(gpa, .{ .x0 = x, .y0 = y, .x1 = x1, .y1 = y, .layer = 1 });
            },
            1 => {
                const x1 = x + rng.int(20_000);
                const y1 = y + rng.int(20_000);
                try t.rect(gpa, .{ .x0 = x, .y0 = y, .x1 = x1, .y1 = y1, .layer = 4 });
            },
            else => try t.text(gpa, .{ .x = x, .y = y, .size = 5_000, .layer = 3 }, "abcd"),
        }
    }
}

fn withLayer(l: canvas.Line, layer: u8) canvas.Line {
    var out = l;
    out.layer = layer;
    assert(out.x0 == l.x0);
    assert(out.layer < canvas.LAYERS);
    return out;
}

test "queries follow killed and appended rows" {
    const gpa = testing.allocator;
    var rng: Rng = .init(0x2545_f491_4f6c_dd1d);
    var t = try scatter(gpa, &rng, 2000, 3);
    defer t.deinit(gpa);
    var epochs: u64 = 0;
    t.stamp(&epochs);
    var index = try PrimIndex.build(gpa, &t);
    defer index.deinit(gpa);
    var got: canvas.Rows = .{};
    defer got.deinit(gpa);
    for (0..60) |_| {
        try edit(gpa, &t, &rng);
        try testing.expect(try index.follow(gpa, &t));
        for (0..20) |_| {
            const b = queryBox(&rng, 1_000_000, 600_000, 250_000);
            try index.query(gpa, &t, b, &got);
            try expectCovers(&t, b, &got, .live);
        }
    }
    var never: PrimIndex = .{};
    try testing.expect(!try never.follow(gpa, &t));
    var copy = try t.clone(gpa);
    defer copy.deinit(gpa);
    const seen = index.seen;
    try testing.expect(!try index.follow(gpa, &copy));
    copy.stamp(&epochs);
    try testing.expect(!try index.follow(gpa, &copy));
    try testing.expectEqual(seen, index.seen);
    t.lines.shrinkRetainingCapacity(t.lines.len - 1);
    try testing.expect(!try index.follow(gpa, &t));
}

test "dead rows do not widen the grid" {
    const gpa = testing.allocator;
    var t: CanvasPrims = .{};
    defer t.deinit(gpa);
    for (0..100) |j| {
        const i: i32 = @intCast(j);
        const x = i * 1_000;
        try t.line(gpa, .{ .x0 = x, .y0 = 0, .x1 = x + 500, .y1 = 500, .layer = 1 });
    }
    var want = try PrimIndex.build(gpa, &t);
    defer want.deinit(gpa);
    const far = 2_000_000_000;
    try t.line(gpa, .{ .x0 = -far, .y0 = -far, .x1 = far, .y1 = far, .layer = 1 });
    try t.kill(gpa, .lines, 100);
    var index = try PrimIndex.build(gpa, &t);
    defer index.deinit(gpa);
    try testing.expectEqual(want.grid, index.grid);
    try testing.expectEqual(0, index.wide[0].items.len);
    try testing.expect(std.mem.indexOfScalar(u32, index.items[0].items, 100) == null);
    var dead: CanvasPrims = .{};
    defer dead.deinit(gpa);
    try dead.line(gpa, .{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 10, .layer = 1 });
    try dead.kill(gpa, .lines, 0);
    var one = try PrimIndex.build(gpa, &dead);
    defer one.deinit(gpa);
    try testing.expectEqual(1, one.grid.cols);
}

test "ascending equals sort and dedup" {
    const gpa = testing.allocator;
    var rng: Rng = .init(0x2545_f491_4f6c_dd1d);
    const cases = [_][2]u64{
        .{ 10, 1000 }, .{ 100, 50 }, .{ 5000, 3000 }, .{ 5000, 1 << 30 }, .{ 70, 64 },
    };
    var seen: std.ArrayList(u64) = .empty;
    defer seen.deinit(gpa);
    for (cases) |c| {
        var rows: std.ArrayList(u32) = .empty;
        defer rows.deinit(gpa);
        for (0..c[0]) |_| try rows.append(gpa, 7 + @as(u32, @intCast(rng.next(c[1]))));
        const want = try gpa.dupe(u32, rows.items);
        defer gpa.free(want);
        std.mem.sort(u32, want, {}, std.sort.asc(u32));
        var n: usize = 0;
        for (want, 0..) |r, i| {
            if (i > 0 and r == want[n - 1]) continue;
            want[n] = r;
            n += 1;
        }
        try sort.ascending(gpa, &rows, &seen);
        try testing.expectEqualSlices(u32, want[0..n], rows.items);
        for (seen.items) |w| try testing.expectEqual(0, w);
    }
}

test "merge equals sort" {
    const gpa = testing.allocator;
    var rng: Rng = .init(0x1234_5678_9abc_def1);
    for (0..50) |_| {
        var a: std.ArrayList(sort.CellRow) = .empty;
        defer a.deinit(gpa);
        var b: std.ArrayList(sort.CellRow) = .empty;
        defer b.deinit(gpa);
        for (0..rng.next(40)) |_| try a.append(gpa, .{ .cell = @intCast(rng.next(9)), .row = 0 });
        for (0..rng.next(40)) |_| try b.append(gpa, .{ .cell = @intCast(rng.next(9)), .row = 1 });
        const lt = sort.CellRow.lessThan;
        std.mem.sort(sort.CellRow, a.items, {}, lt);
        std.mem.sort(sort.CellRow, b.items, {}, lt);
        var want: std.ArrayList(sort.CellRow) = .empty;
        defer want.deinit(gpa);
        try want.appendSlice(gpa, a.items);
        try want.appendSlice(gpa, b.items);
        std.mem.sort(sort.CellRow, want.items, {}, lt);
        try sort.merge(gpa, &a, b.items);
        try testing.expectEqualSlices(sort.CellRow, want.items, a.items);
    }
}
