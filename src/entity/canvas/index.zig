//! A world-space grid over one `CanvasPrims` version, so drawing one tile of a large canvas
//! looks at the rows near it instead of culling every row. Square cells, about 16 live rows
//! per cell, at most `CELLS_MAX`; per kind a CSR list of rows per cell, a list of `wide` rows
//! (touching more than `SPAN_CELLS` cells, listed by every query) and the rows appended since
//! the build (`extra`, sorted by cell then row, at most `EXTRA_MAX`). It follows the table's
//! change log (`follow`) until the table is rebuilt or too many rows were appended; the
//! owner rebuilds it then. Dead rows are neither gridded nor widen the grid. Failure is
//! `error.OutOfMemory`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const log = @import("log.zig");
const row = @import("row.zig");
const sort = @import("index_sort.zig");
const CanvasPrims = @import("prims.zig").CanvasPrims;

const KINDS = log.KINDS;
const CellRow = sort.CellRow;

/// See `index_sort.Rows`.
pub const Rows = sort.Rows;

/// Cells a row may touch before it is kept in the cell-free `wide` list.
const SPAN_CELLS = 16;
/// Most cells of one grid.
const CELLS_MAX = 1 << 16;
// ponytail: past 2^16 appended cell entries the index asks to be rebuilt (~7 ms per 10^5
// rows); a per-cell growable list would remove the cap.
const EXTRA_MAX = 1 << 16;
/// Widenings `grid` may take to fit `CELLS_MAX`; the thinnest `i32` extent needs under 64.
const WIDEN_MAX = 256;

comptime {
    assert(CELLS_MAX <= std.math.maxInt(u32));
    assert(@sizeOf(CellRow) == 8);
}

/// Square cells over the live rows' extent; `cell = 0` only before a build.
const Grid = struct {
    x0: i64 = 0,
    y0: i64 = 0,
    cell: i64 = 0,
    cols: u32 = 0,
    rows: u32 = 0,
};

/// The grid of one table version and the later versions `follow` brought it to. A default
/// index describes no table: `follow` refuses and `query` asserts.
pub const PrimIndex = struct {
    grid: Grid = .{},
    /// Per kind: CSR offsets (`cells + 1`) into `items`; empty when no row was gridded.
    start: [KINDS]std.ArrayList(u32) = @splat(.empty),
    items: [KINDS]std.ArrayList(u32) = @splat(.empty),
    wide: [KINDS]std.ArrayList(u32) = @splat(.empty),
    extra: [KINDS]std.ArrayList(CellRow) = @splat(.empty),
    /// Where the table's log stood at the build or the last follow.
    seen: log.Cursor = .{},

    /// Frees every list.
    pub fn deinit(ix: *PrimIndex, gpa: Allocator) void {
        inline for (.{ &ix.start, &ix.items, &ix.wide, &ix.extra }) |lists| {
            for (lists) |*l| l.deinit(gpa);
        }
        ix.* = undefined;
    }

    /// Grids the live rows of `t`. O(rows) time in three passes, O(rows) memory.
    pub fn build(gpa: Allocator, t: *const CanvasPrims) error{OutOfMemory}!PrimIndex {
        var ix: PrimIndex = .{ .seen = t.cursor() };
        errdefer ix.deinit(gpa);
        var n: usize = 0;
        const max = std.math.maxInt(i64);
        var extent = [4]i64{ max, max, -max - 1, -max - 1 };
        for (0..KINDS) |k| {
            const kind: log.Table = @fromBackingInt(@intCast(k));
            for (0..row.len(t, kind)) |i| {
                const b = row.live(t, kind, i) orelse continue;
                n += 1;
                extent = .{
                    @min(extent[0], b[0]), @min(extent[1], b[1]),
                    @max(extent[2], b[2]), @max(extent[3], b[3]),
                };
            }
        }
        if (n == 0) {
            ix.grid = .{ .cell = 1, .cols = 1, .rows = 1 };
            return ix;
        }
        ix.grid = grid(extent, n);
        for (0..KINDS) |k| try ix.fill(gpa, t, @fromBackingInt(@intCast(k)));
        assert(ix.grid.cell > 0);
        return ix;
    }

    /// Brings the index up to `t` from its log: appended rows are gridded in, killed rows
    /// stay listed (they draw nothing). False when it cannot follow (the table was rebuilt or
    /// never stamped, the index never built, or more than `EXTRA_MAX` entries were appended):
    /// the index is then stale and the caller rebuilds it. O(appended · log) plus one merge.
    pub fn follow(ix: *PrimIndex, gpa: Allocator, t: *const CanvasPrims) !bool {
        const d = t.changesSince(&ix.seen);
        if (d == .rebuild) return false;
        assert(ix.grid.cell > 0);
        var new: std.ArrayList(CellRow) = .empty;
        defer new.deinit(gpa);
        for (0..KINDS) |k| {
            const kind: log.Table = @fromBackingInt(@intCast(k));
            new.clearRetainingCapacity();
            const a = d.rows.appended[k];
            for (a.start..a.end) |i| {
                const b = row.live(t, kind, i) orelse continue;
                const r = ix.range(b);
                if (!fits(r)) {
                    // tidy: allow(allocation-in-loop) amortized growth of a kept list
                    try ix.wide[k].append(gpa, @intCast(i));
                    continue;
                }
                try ix.appendCells(gpa, &new, r, @intCast(i));
            }
            if (new.items.len == 0) continue;
            if (ix.extra[k].items.len + new.items.len > EXTRA_MAX) return false;
            std.mem.sortUnstable(CellRow, new.items, {}, CellRow.lessThan);
            try sort.merge(gpa, &ix.extra[k], new.items);
            assert(ix.extra[k].items.len <= EXTRA_MAX);
        }
        ix.seen = t.cursor();
        assert(t.changesSince(&ix.seen).isEmpty());
        return true;
    }

    /// Replaces `out` with the rows of `t` (the version this index describes) whose cells
    /// touch world box `b`: a superset of the rows drawn inside it, ascending per kind.
    /// O(k + n/64) for k rows listed out of n, or O(k log k) when k is small next to n.
    pub fn query(
        ix: *const PrimIndex,
        gpa: Allocator,
        t: *const CanvasPrims,
        b: [4]i32,
        out: *Rows,
    ) error{OutOfMemory}!void {
        assert(b[0] <= b[2]);
        assert(b[1] <= b[3]);
        const r = ix.range(b);
        const cols = ix.grid.cols;
        for (&out.kinds, 0..) |*rows, k| {
            rows.clearRetainingCapacity();
            try rows.appendSlice(gpa, ix.wide[k].items);
            const extra = ix.extra[k].items;
            for (r[1]..r[3] + 1) |cy| {
                const c0: u32 = @intCast(cy * cols + r[0]);
                const c1: u32 = @intCast(cy * cols + r[2]);
                if (ix.start[k].items.len != 0) {
                    const s = ix.start[k].items;
                    try rows.appendSlice(gpa, ix.items[k].items[s[c0]..s[c1 + 1]]);
                }
                var e = lowerBound(extra, c0);
                while (e < extra.len and extra[e].cell <= c1) : (e += 1) {
                    try rows.append(gpa, extra[e].row);
                }
            }
            try sort.ascending(gpa, rows, &out.seen);
            if (rows.items.len != 0) {
                assert(rows.items[rows.items.len - 1] < row.len(t, @fromBackingInt(@intCast(k))));
            }
        }
    }

    /// Count, prefix-sum, fill: kind `kind`'s CSR list per cell.
    fn fill(ix: *PrimIndex, gpa: Allocator, t: *const CanvasPrims, kind: log.Table) !void {
        const k = @backingInt(kind);
        const cells: usize = @as(usize, ix.grid.cols) * ix.grid.rows;
        const start = &ix.start[k];
        try start.appendNTimes(gpa, 0, cells + 1);
        const s = start.items;
        for (0..row.len(t, kind)) |i| {
            const r = ix.range(row.live(t, kind, i) orelse continue);
            if (!fits(r)) {
                // tidy: allow(allocation-in-loop) amortized growth of a kept list
                try ix.wide[k].append(gpa, @intCast(i));
                continue;
            }
            for (r[1]..r[3] + 1) |cy| for (r[0]..r[2] + 1) |cx| {
                s[cy * ix.grid.cols + cx + 1] += 1;
            };
        }
        for (1..s.len) |c| s[c] += s[c - 1];
        try ix.items[k].resize(gpa, s[cells]);
        const at = try gpa.dupe(u32, s[0..cells]);
        defer gpa.free(at);
        for (0..row.len(t, kind)) |i| {
            const r = ix.range(row.live(t, kind, i) orelse continue);
            if (!fits(r)) continue;
            for (r[1]..r[3] + 1) |cy| for (r[0]..r[2] + 1) |cx| {
                const c = cy * ix.grid.cols + cx;
                ix.items[k].items[at[c]] = @intCast(i);
                at[c] += 1;
            };
        }
        assert(at[cells - 1] == s[cells]);
        assert(std.mem.eql(u32, at, s[1..]));
    }

    fn appendCells(
        ix: *const PrimIndex,
        gpa: Allocator,
        new: *std.ArrayList(CellRow),
        r: [4]usize,
        i: u32,
    ) error{OutOfMemory}!void {
        assert(fits(r));
        assert(ix.grid.cols > 0);
        for (r[1]..r[3] + 1) |cy| for (r[0]..r[2] + 1) |cx| {
            try new.append(gpa, .{ .cell = @intCast(cy * ix.grid.cols + cx), .row = i });
        };
    }

    /// Cells (inclusive `[cx0, cy0, cx1, cy1]`) an ordered world box touches, clamped.
    fn range(ix: *const PrimIndex, b: [4]i32) [4]usize {
        const g = ix.grid;
        assert(g.cell > 0);
        assert(g.cols > 0);
        assert(g.rows > 0);
        return .{
            cellOf(b[0], g.x0, g.cell, g.cols), cellOf(b[1], g.y0, g.cell, g.rows),
            cellOf(b[2], g.x0, g.cell, g.cols), cellOf(b[3], g.y0, g.cell, g.rows),
        };
    }
};

/// The cell of coordinate `v` on an axis of `n` cells of edge `cell` from `origin`, clamped.
fn cellOf(v: i32, origin: i64, cell: i64, n: u32) usize {
    assert(cell > 0);
    assert(n > 0);
    const c = std.math.clamp(@divFloor(@as(i64, v) - origin, cell), 0, @as(i64, n) - 1);
    return @intCast(c);
}

/// Whether a cell range touches at most `SPAN_CELLS` cells.
fn fits(r: [4]usize) bool {
    assert(r[0] <= r[2]);
    assert(r[1] <= r[3]);
    return (r[2] - r[0] + 1) * (r[3] - r[1] + 1) <= SPAN_CELLS;
}

/// The first entry of `extra` whose cell is not below `cell`.
fn lowerBound(extra: []const CellRow, cell: u32) usize {
    var lo: usize = 0;
    var hi = extra.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (extra[mid].cell < cell) lo = mid + 1 else hi = mid;
    }
    assert(lo <= extra.len);
    return lo;
}

/// Square cells, about `n / 16` of them (at most `CELLS_MAX`) over the inclusive extent.
fn grid(extent: [4]i64, n: usize) Grid {
    const w = extent[2] - extent[0] + 1;
    const h = extent[3] - extent[1] + 1;
    assert(w > 0);
    assert(h > 0);
    const cells: f64 = @floatFromInt(std.math.clamp(n / 16, 1, CELLS_MAX));
    const area = @as(f64, @floatFromInt(w)) * @as(f64, @floatFromInt(h));
    // Lossless: w and h are below 2^33, so the side is below 2^33 too.
    const side = @ceil(@sqrt(area / cells));
    assert(side < 1 << 34);
    var cell: i64 = @max(@as(i64, @intFromFloat(side)), 1);
    // Rounding up both sides may overshoot the cell budget: widen the cells until it holds.
    var widenings: u32 = 0;
    while (fit(w, cell) * fit(h, cell) > CELLS_MAX) : (widenings += 1) {
        assert(widenings < WIDEN_MAX);
        cell += @divTrunc(cell, 8) + 1;
    }
    const cols = fit(w, cell);
    const rows = fit(h, cell);
    assert(cols * rows <= CELLS_MAX);
    return .{
        .x0 = extent[0],
        .y0 = extent[1],
        .cell = cell,
        .cols = @intCast(cols),
        .rows = @intCast(rows),
    };
}

fn fit(extent: i64, cell: i64) u64 {
    assert(cell > 0);
    assert(extent > 0);
    return @intCast(@max(@divTrunc(extent + cell - 1, cell), 1));
}
