//! Connection points → a uniform CSR grid, so the point nearest a query (the snap cursor, a snapped
//! wire end) looks at the cells around it, not every point. Built with the scene in two passes;
//! points an update appends are an unindexed tail, scanned, until it passes half the indexed points
//! (then rebuilt). A dead point is skipped by its owner. The answer equals the scan
//! `min (dist², index)` over live points.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const geometry = @import("geometry.zig");
const Conn = @import("scene.zig").Conn;

const Pt = [2]i32;
const NONE = std.math.maxInt(u32);
/// Most cells per indexed point.
const CELLS_PER_POINT = 4;
/// Tail points beyond half the indexed ones before `follow` rebuilds.
const TAIL_MIN = 1024;

/// The grid over `conn[0..covered]`; `conn[covered..]` is the unindexed tail.
pub const ConnGrid = struct {
    x0: i64 = 0,
    y0: i64 = 0,
    cell: i64 = 0,
    cols: usize = 0,
    rows: usize = 0,
    start: std.ArrayList(u32) = .empty,
    items: std.ArrayList(u32) = .empty,
    covered: usize = 0,

    /// Frees the grid.
    pub fn deinit(g: *ConnGrid, gpa: Allocator) void {
        g.start.deinit(gpa);
        g.items.deinit(gpa);
        g.* = undefined;
    }

    /// Indexes every point of `conn` (dead ones too). Cost O(points + cells).
    pub fn build(g: *ConnGrid, gpa: Allocator, conn: std.MultiArrayList(Conn).Slice) !void {
        assert(conn.len <= std.math.maxInt(u32));
        const ps = conn.items(.p);
        g.covered = conn.len;
        g.start.clearRetainingCapacity();
        g.items.clearRetainingCapacity();
        g.cell = 0;
        if (conn.len == 0) return;
        var lo = [2]i64{ std.math.maxInt(i64), std.math.maxInt(i64) };
        var hi = [2]i64{ std.math.minInt(i64), std.math.minInt(i64) };
        for (ps) |p| for (0..2) |k| {
            lo[k] = @min(lo[k], p[k]);
            hi[k] = @max(hi[k], p[k]);
        };
        const w = hi[0] - lo[0] + 1;
        const h = hi[1] - lo[1] + 1;
        const cell = cellFor(w, h, conn.len, CELLS_PER_POINT * conn.len + 16);
        const d = dims(w, h, cell);
        g.x0 = lo[0];
        g.y0 = lo[1];
        g.cell = cell;
        g.cols = d[0];
        g.rows = d[1];
        const cells = d[0] * d[1];
        try g.start.appendNTimes(gpa, 0, cells + 1);
        for (ps) |p| g.start.items[g.cellOf(p) + 1] += 1;
        for (0..cells) |c| g.start.items[c + 1] += g.start.items[c];
        try g.items.resize(gpa, conn.len);
        const next = try gpa.dupe(u32, g.start.items);
        defer gpa.free(next);
        for (ps, 0..) |p, i| {
            const c = g.cellOf(p);
            g.items.items[next[c]] = @intCast(i);
            next[c] += 1;
        }
        assert(g.start.items[cells] == conn.len);
    }

    /// Keeps the grid in step after points were appended: rebuilds when the tail passes
    /// `max(1024, covered / 2)`.
    pub fn follow(g: *ConnGrid, gpa: Allocator, conn: std.MultiArrayList(Conn).Slice) !void {
        assert(g.covered <= conn.len);
        if (conn.len - g.covered > @max(TAIL_MIN, g.covered / 2)) try g.build(gpa, conn);
        assert(conn.len - g.covered <= @max(TAIL_MIN, g.covered / 2));
    }

    /// The live point nearest `p` (lowest index among equals), as the scan gives it.
    pub fn nearest(g: *const ConnGrid, conn: std.MultiArrayList(Conn).Slice, p: Pt) ?Pt {
        assert(g.covered <= conn.len);
        const ps = conn.items(.p);
        const owners = conn.items(.owner);
        var best: ?Best = null;
        for (g.covered..conn.len) |i| consider(ps, owners, p, @intCast(i), &best);
        if (g.covered > 0) g.rings(ps, owners, p, &best);
        if (best) |b| assert(owners[b.i] != NONE);
        return if (best) |b| ps[b.i] else null;
    }

    fn rings(g: *const ConnGrid, ps: []const Pt, owners: []const u32, p: Pt, best: *?Best) void {
        assert(g.cell > 0);
        const cxy = g.clamped(p);
        const cx = cxy[0];
        const cy = cxy[1];
        const cols: i64 = @intCast(g.cols);
        const rows: i64 = @intCast(g.rows);
        const px: i64 = p[0];
        const py: i64 = p[1];
        var r: i64 = 0;
        while (r <= @max(cols, rows)) : (r += 1) {
            const lo_x = @max(cx - r, 0);
            const hi_x = @min(cx + r, cols - 1);
            const lo_y = @max(cy - r, 0);
            const hi_y = @min(cy + r, rows - 1);
            var gy = lo_y;
            while (gy <= hi_y) : (gy += 1) {
                const edge = @abs(gy - cy) == r;
                const from = if (edge) lo_x else cx - r;
                const to = if (edge) hi_x else cx + r;
                const step = if (edge) 1 else 2 * r;
                assert(step > 0);
                var gx = from;
                while (gx <= to) : (gx += step) {
                    if (gx < lo_x or gx > hi_x) continue;
                    const c: usize = @intCast(gy * cols + gx);
                    const cell = g.items.items[g.start.items[c]..g.start.items[c + 1]];
                    for (cell) |i| consider(ps, owners, p, i, best);
                }
            }
            // Anything unseen lies outside the rings' box, no closer than its nearest open side.
            var out: i64 = std.math.maxInt(i64);
            if (lo_x > 0) out = @min(out, @max(px - (g.x0 + lo_x * g.cell), 0));
            if (hi_x < cols - 1) out = @min(out, @max(g.x0 + (hi_x + 1) * g.cell - px, 0));
            if (lo_y > 0) out = @min(out, @max(py - (g.y0 + lo_y * g.cell), 0));
            if (hi_y < rows - 1) out = @min(out, @max(g.y0 + (hi_y + 1) * g.cell - py, 0));
            if (out == std.math.maxInt(i64)) break;
            const o: u64 = @intCast(out);
            if (best.*) |b| if (b.d < o *| o) break;
        }
    }

    fn cellOf(g: *const ConnGrid, p: Pt) usize {
        const gx: usize = @intCast(@divTrunc(@as(i64, p[0]) - g.x0, g.cell));
        const gy: usize = @intCast(@divTrunc(@as(i64, p[1]) - g.y0, g.cell));
        assert(gx < g.cols);
        assert(gy < g.rows);
        return gy * g.cols + gx;
    }

    fn clamped(g: *const ConnGrid, p: Pt) [2]i64 {
        assert(g.cell > 0);
        const cols: i64 = @intCast(g.cols);
        const rows: i64 = @intCast(g.rows);
        const gx = std.math.clamp(@divFloor(@as(i64, p[0]) - g.x0, g.cell), 0, cols - 1);
        const gy = std.math.clamp(@divFloor(@as(i64, p[1]) - g.y0, g.cell), 0, rows - 1);
        assert(gx >= 0);
        return .{ gx, gy };
    }
};

const Best = struct { d: u64, i: u32 };

fn consider(ps: []const Pt, owners: []const u32, p: Pt, i: u32, best: *?Best) void {
    assert(i < ps.len);
    assert(ps.len == owners.len);
    if (owners[i] == NONE) return;
    const d = geometry.dist2(p, ps[i]);
    if (best.*) |b| {
        if (d > b.d or (d == b.d and i >= b.i)) return;
    }
    best.* = .{ .d = d, .i = i };
}

/// The cell edge for `n` items over a `w × h` extent: about two per cell, widened until at
/// most `cells_max` cells.
pub fn cellFor(w: i64, h: i64, n: usize, cells_max: usize) i64 {
    assert(n > 0);
    const area = @as(f64, @floatFromInt(w)) * @as(f64, @floatFromInt(h));
    const ni: i64 = @intCast(n);
    const root: i64 = @intFromFloat(@min(@sqrt(2.0 * area / @as(f64, @floatFromInt(n))), 9.0e18));
    var cell = @max(@max(root, @divTrunc(@max(w, h) * 2, ni)), 1);
    for (0..64) |_| {
        const d = dims(w, h, cell);
        if (d[0] * d[1] <= cells_max) break;
        cell *= 2;
    }
    const d = dims(w, h, cell);
    assert(d[0] * d[1] <= cells_max);
    return cell;
}

/// Columns and rows of cells of edge `cell` over a `w × h` extent.
pub fn dims(w: i64, h: i64, cell: i64) [2]usize {
    assert(cell > 0);
    const c = @divTrunc(w + cell - 1, cell);
    const r = @divTrunc(h + cell - 1, cell);
    assert(c >= 1);
    assert(r >= 1);
    return .{ @intCast(c), @intCast(r) };
}
