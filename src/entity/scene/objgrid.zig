//! Scene objects → a uniform CSR grid over their boxes, so a pick or a small box selection looks at
//! the objects near it. Cells hold packed object keys, not indices: a removed object's key no
//! longer resolves and a renumbered one resolves to its new index, so removals cost the grid
//! nothing. An update's new objects join an unindexed tail until it passes an eighth of the indexed
//! ones (then rebuilt). Objects touching more than `SPAN_CELLS` cells go to `wide`, listed by every
//! query.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const scene = @import("scene.zig");
const conns = @import("conns.zig");

const Indices = std.ArrayList(u32);

/// Cells an object may touch before it goes to `wide`.
const SPAN_CELLS = 16;
/// Most cells per indexed object.
const CELLS_PER_OBJECT = 4;
/// Tail keys beyond an eighth of `built` before `follow` rebuilds.
const TAIL_MIN = 1024;

/// The grid over the objects of the last build, plus the keys added since.
pub const ObjGrid = struct {
    x0: i64 = 0,
    y0: i64 = 0,
    cell: i64 = 0,
    cols: usize = 0,
    rows: usize = 0,
    start: std.ArrayList(u32) = .empty,
    items: std.ArrayList(u64) = .empty,
    wide: std.ArrayList(u64) = .empty,
    tail: std.ArrayList(u64) = .empty,
    built: usize = 0,

    /// Frees the grid.
    pub fn deinit(g: *ObjGrid, gpa: Allocator) void {
        assert(g.items.items.len <= std.math.maxInt(u32));
        g.start.deinit(gpa);
        g.items.deinit(gpa);
        g.wide.deinit(gpa);
        g.tail.deinit(gpa);
        g.* = undefined;
    }

    /// Indexes every object of `objs`. Cost O(objects + cells), two passes.
    pub fn build(g: *ObjGrid, gpa: Allocator, objs: *const scene.Objects) !void {
        const n = objs.len();
        assert(n <= @import("../canvas/canvas.zig").CanvasPrims.CAPACITY);
        g.start.clearRetainingCapacity();
        g.items.clearRetainingCapacity();
        g.wide.clearRetainingCapacity();
        g.tail.clearRetainingCapacity();
        g.built = n;
        g.cell = 0;
        if (n == 0) return;
        var lo = [2]i64{ std.math.maxInt(i64), std.math.maxInt(i64) };
        var hi = [2]i64{ std.math.minInt(i64), std.math.minInt(i64) };
        for (0..n) |i| {
            const b = objs.bbox(i);
            lo = .{ @min(lo[0], b[0]), @min(lo[1], b[1]) };
            hi = .{ @max(hi[0], b[2]), @max(hi[1], b[3]) };
        }
        const w = hi[0] - lo[0] + 1;
        const h = hi[1] - lo[1] + 1;
        g.cell = conns.cellFor(w, h, n, CELLS_PER_OBJECT * n + 16);
        g.x0 = lo[0];
        g.y0 = lo[1];
        const d = conns.dims(w, h, g.cell);
        g.cols = d[0];
        g.rows = d[1];
        const cells = g.cols * g.rows;
        try g.start.appendNTimes(gpa, 0, cells + 1);
        for (0..n) |i| {
            const r = g.range(objs.bbox(i));
            if (span(r) <= SPAN_CELLS) forCells(r, g.cols, g.start.items[1..], bump);
        }
        for (0..cells) |c| g.start.items[c + 1] += g.start.items[c];
        try g.items.resize(gpa, g.start.items[cells]);
        const next = try gpa.dupe(u32, g.start.items);
        defer gpa.free(next);
        const keys = objs.keys();
        for (0..n) |i| {
            const r = g.range(objs.bbox(i));
            const key = @backingInt(keys[i]);
            if (span(r) > SPAN_CELLS) {
                try g.wide.append(gpa, key);
                continue;
            }
            var cy = r[1];
            while (cy <= r[3]) : (cy += 1) {
                var cx = r[0];
                while (cx <= r[2]) : (cx += 1) {
                    const c = cy * g.cols + cx;
                    g.items.items[next[c]] = key;
                    next[c] += 1;
                }
            }
        }
        assert(std.mem.eql(u32, next[0..cells], g.start.items[1..]));
    }

    /// Takes in the objects an update appended (`objs[from..]`).
    pub fn follow(g: *ObjGrid, gpa: Allocator, objs: *const scene.Objects, from: usize) !void {
        assert(from <= objs.len());
        for (objs.keys()[from..]) |k| try g.tail.append(gpa, @backingInt(k));
        if (g.tail.items.len > @max(TAIL_MIN, g.built / 8)) try g.build(gpa, objs);
        assert(g.tail.items.len <= @max(TAIL_MIN, g.built / 8));
    }

    /// The indices of the objects that may meet ordered world box `b`, ascending and unique,
    /// into `out`; false (`out` cleared) when `b` covers so many cells that a scan is cheaper.
    pub fn near(
        g: *const ObjGrid,
        gpa: Allocator,
        index: *const scene.KeyMap,
        b: [4]i32,
        out: *std.ArrayList(u32),
    ) !bool {
        assert(b[0] <= b[2]);
        assert(b[1] <= b[3]);
        out.clearRetainingCapacity();
        if (g.built > 0) {
            const r = g.range(b);
            if (span(r) * 4 > g.cols * g.rows + 64) return false;
            var cy = r[1];
            while (cy <= r[3]) : (cy += 1) {
                var cx = r[0];
                while (cx <= r[2]) : (cx += 1) {
                    const c = cy * g.cols + cx;
                    const cell = g.items.items[g.start.items[c]..g.start.items[c + 1]];
                    try found(gpa, index, cell, out);
                }
            }
            try found(gpa, index, g.wide.items, out);
        }
        try found(gpa, index, g.tail.items, out);
        std.mem.sort(u32, out.items, {}, std.sort.asc(u32));
        var k: usize = 0;
        for (out.items, 0..) |v, i| {
            if (i > 0 and v == out.items[k - 1]) continue;
            out.items[k] = v;
            k += 1;
        }
        out.shrinkRetainingCapacity(k);
        return true;
    }

    /// Cells `[cx0, cy0, cx1, cy1]` an ordered box touches, clamped to the grid.
    fn range(g: *const ObjGrid, b: [4]i32) [4]usize {
        assert(g.cell > 0);
        const r = [4]usize{
            clampCell(b[0], g.x0, g.cell, g.cols), clampCell(b[1], g.y0, g.cell, g.rows),
            clampCell(b[2], g.x0, g.cell, g.cols), clampCell(b[3], g.y0, g.cell, g.rows),
        };
        assert(r[0] <= r[2]);
        assert(r[1] <= r[3]);
        return r;
    }
};

fn clampCell(v: i32, o: i64, cell: i64, n: usize) usize {
    return @intCast(std.math.clamp(@divFloor(@as(i64, v) - o, cell), 0, @as(i64, @intCast(n)) - 1));
}

fn found(gpa: Allocator, index: *const scene.KeyMap, keys: []const u64, out: *Indices) !void {
    for (keys) |k| if (index.get(k)) |o| try out.append(gpa, o);
}

fn bump(c: *u32) void {
    c.* += 1;
}

fn span(r: [4]usize) usize {
    return (r[2] - r[0] + 1) * (r[3] - r[1] + 1);
}

fn forCells(r: [4]usize, cols: usize, counts: []u32, f: fn (*u32) void) void {
    assert(r[2] < cols);
    assert(r[3] * cols + r[2] < counts.len);
    var cy = r[1];
    while (cy <= r[3]) : (cy += 1) {
        var cx = r[0];
        while (cx <= r[2]) : (cx += 1) f(&counts[cy * cols + cx]);
    }
}
