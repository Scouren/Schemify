//! Display decimation: a trace step of up to millions of samples becomes a polyline of at most two
//! vertices per pixel column (its min and max there), so drawing costs O(width), not O(samples).
//! The hot loop is expr's `minmax` over each column's run of samples (the 8-lane fold with its
//! scalar oracle). A frame that changes neither the data nor the scales needs no decimation at all:
//! a `DecimateCache` per drawn trace step keeps the last polyline until the wave epoch or a scale
//! moves. Pure: slices in, vertices appended to a caller list.
// tidy: hot-file

const std = @import("std");
const assert = std.debug.assert;
const expr = @import("../../entity/expr/expr.zig");
const wave = @import("../../entity/wave/wave.zig");

const Allocator = std.mem.Allocator;
const Scale = wave.Scale;
const MinMax = expr.MinMax;

/// One pixel vertex `[x, y]`.
pub const Vertex = [2]f32;

/// The x and y scales a trace step is drawn under (`x` increasing left to right).
pub const Scales = struct {
    x: Scale,
    y: Scale,

    /// Exact equality of both (the cache key).
    pub fn eql(a: Scales, b: Scales) bool {
        assert(@sizeOf(Scales) == 64);
        return a.x.eql(b.x) and a.y.eql(b.y);
    }
};

/// A column's min/max kernel: `expr.minmax`, or its scalar oracle in tests.
const Kernel = *const fn ([]const f64) MinMax;

/// Whole pixel columns `sx` spans, at least one. Asserts `sx` increases left to right.
pub fn pixelColumns(sx: Scale) usize {
    assert(std.math.isFinite(sx.p0));
    assert(sx.p1 > sx.p0);
    return @max(1, @as(usize, @intFromFloat(@floor(sx.p1 - sx.p0))));
}

/// First index in `from..=end` whose x is `>= edge` (`xs` ascending): exponential probe from
/// `from`, then a binary search in the bracket, so a run of k samples costs O(log k).
pub fn gallop(xs: []const f64, from: usize, end: usize, edge: f64) usize {
    assert(from <= end);
    assert(end <= xs.len);
    var lo = from;
    var step: usize = 1;
    // Invariant: xs[from..lo] < edge. Bounded: `step` doubles every pass.
    while (lo + step <= end and xs[lo + step - 1] < edge) {
        lo += step;
        step *= 2;
    }
    const hi = @min(lo + step, end);
    const k = lo + wave.partitionLess(xs[lo..hi], edge);
    assert(k == end or xs[k] >= edge);
    return k;
}

/// Appends the polyline of one sweep step to `out`: every sample when the visible part has
/// at most two per pixel column, else each column's min and max (entered from the side
/// nearer its first sample) plus the nearest sample beyond each edge. Non-finite samples
/// are skipped in the sparse path. A step whose x is not ascending (judged by its ends) is
/// drawn sample by sample. Asserts equal lengths and an increasing `sc.x`.
pub fn decimate(
    gpa: Allocator,
    xs: []const f64,
    ys: []const f64,
    sc: Scales,
    out: *std.ArrayList(Vertex),
) !void {
    assert(xs.len == ys.len);
    return decimateWith(expr.minmax, gpa, xs, ys, sc, out);
}

/// `decimate` with its min/max kernel as a parameter.
pub fn decimateWith(
    kernel: Kernel,
    gpa: Allocator,
    xs: []const f64,
    ys: []const f64,
    sc: Scales,
    out: *std.ArrayList(Vertex),
) !void {
    assert(xs.len == ys.len);
    const sx = sc.x;
    const cols = pixelColumns(sx);
    const n = xs.len;
    if (n == 0) return;
    if (xs[0] > xs[n - 1] or !std.math.isFinite(xs[0])) {
        // ponytail: non-ascending steps are drawn point by point, O(samples) per frame;
        // decimate them by sorting a copy once if X-Y plots of millions of points matter.
        try out.ensureUnusedCapacity(gpa, n);
        for (xs, ys) |x, y| push(sc, x, y, out);
        return;
    }
    const first = wave.partitionLess(xs, sx.value(sx.p0));
    const end = @max(first, wave.partitionLessEq(xs, sx.value(sx.p1)));
    const a = first -| 1;
    const b = @min(end + 1, n);
    if (b - a <= 2 * cols) {
        try out.ensureUnusedCapacity(gpa, b - a);
        for (a..b) |i| push(sc, xs[i], ys[i], out);
        return;
    }
    try out.ensureUnusedCapacity(gpa, 2 * cols + 2);
    const before = out.items.len;
    if (a < first) push(sc, xs[a], ys[a], out);
    columns(kernel, xs, ys, sc, .{ first, end, cols }, out);
    if (end < b) push(sc, xs[b - 1], ys[b - 1], out);
    assert(out.items.len - before <= 2 * cols + 2);
}

/// The dense path: per pixel column, its min and max. `r` = first, end, cols. Capacity for
/// `2 * cols` vertices is reserved by the caller.
fn columns(
    kernel: Kernel,
    xs: []const f64,
    ys: []const f64,
    sc: Scales,
    r: [3]usize,
    out: *std.ArrayList(Vertex),
) void {
    const end = r[1];
    const cols = r[2];
    assert(r[0] <= end);
    assert(out.unusedCapacitySlice().len >= 2 * cols);
    const sx = sc.x;
    var i = r[0];
    for (0..cols) |c| {
        // Predictable: only the last column takes the other arm.
        const j = if (c + 1 == cols) end else gallop(
            xs,
            i,
            end,
            sx.value(sx.p0 + @as(f32, @floatFromInt(c + 1))),
        );
        // Predictable: a dense trace has samples in every column (rare empty ones).
        if (j > i) {
            const m = kernel(ys[i..j]);
            // Predictable: false only for an all-NaN column, which is rare.
            if (m.min <= m.max) {
                const x = sx.p0 + @as(f32, @floatFromInt(c)) + 0.5;
                const pl = sc.y.px(m.min);
                const ph = sc.y.px(m.max);
                const f = ys[i];
                // The extreme nearer the column's first sample first (ties: min first).
                const lo_first = @abs(f - m.min) <= @abs(m.max - f);
                const p = if (lo_first) pl else ph; // a select, not a branch: predictable
                const q = if (lo_first) ph else pl; // a select, not a branch: predictable
                out.appendAssumeCapacity(.{ x, p });
                out.appendAssumeCapacity(.{ x, q });
            }
        }
        i = j;
    }
}

fn push(sc: Scales, x: f64, y: f64, out: *std.ArrayList(Vertex)) void {
    assert(sc.x.p1 > sc.x.p0);
    assert(out.unusedCapacitySlice().len > 0);
    if (std.math.isFinite(x) and std.math.isFinite(y)) out.appendAssumeCapacity(
        .{ sc.x.px(x), sc.y.px(y) },
    );
}

/// One trace step's polyline from its last `get`, with what decided it. The presenter owns
/// one per (trace, step) it draws and keeps it between frames.
pub const DecimateCache = struct {
    key: ?Key = null,
    points: std.ArrayList(Vertex) = .empty,

    const Key = struct { sc: Scales, epoch: u32, len: u32 };

    comptime {
        assert(@sizeOf(Key) == 72);
    }

    /// `decimate`'s polyline of `xs`, `ys` under `sc`, recomputed only when `epoch` (the
    /// data's, `Waves.epoch`), the point count or a scale differs from the last call. Valid
    /// until the next call. O(1) on a hit. Asserts fewer than 2^32 points.
    pub fn get(
        c: *DecimateCache,
        gpa: Allocator,
        epoch: u32,
        xs: []const f64,
        ys: []const f64,
        sc: Scales,
    ) ![]const Vertex {
        assert(xs.len == ys.len);
        assert(xs.len <= std.math.maxInt(u32));
        const len: u32 = @intCast(xs.len);
        const hit = if (c.key) |k| k.epoch == epoch and k.len == len and k.sc.eql(sc) else false;
        if (!hit) {
            c.key = null;
            c.points.clearRetainingCapacity();
            try decimate(gpa, xs, ys, sc, &c.points);
            c.key = .{ .sc = sc, .epoch = epoch, .len = len };
        }
        assert(c.key != null);
        return c.points.items;
    }

    /// Frees the polyline.
    pub fn deinit(c: *DecimateCache, gpa: Allocator) void {
        assert(c.key == null or c.points.items.len <= c.points.capacity);
        assert(c.points.items.len <= c.points.capacity);
        c.points.deinit(gpa);
        c.* = undefined;
    }
};

comptime {
    // The 64-bit layout; wasm32's pointers and lengths are half as wide.
    if (@sizeOf(usize) == 8) {
        assert(@sizeOf(DecimateCache.Key) == 72);
        assert(@sizeOf(DecimateCache) == 112);
    }
}
