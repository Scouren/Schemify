//! Autoscale: fits the shared x, a pane's own x and a pane's y axis to the data they show. Each
//! returns false and changes nothing when no data fits the axis (no positive value on a log axis).
//! Writes only through the `Waves` it is given; callers are `apply` and its helpers.

const std = @import("std");
const assert = std.debug.assert;
const expr = @import("../expr/expr.zig");
const axis = @import("axis.zig");
const pane = @import("pane.zig");
const Waves = @import("waves.zig").Waves;
const Step = @import("plot.zig").Step;

/// The full extent of the traces in panes that show the shared x axis (the first dataset's
/// scale when there are none), unpadded.
pub fn x(w: *Waves) bool {
    assert(w.panes.len >= 1);
    var lo = std.math.inf(f64);
    var hi = -std.math.inf(f64);
    var any = false;
    for (0..w.traces.len) |i| {
        if (w.panes.props[w.traces.pane[i]].ownX()) continue;
        any = true;
        const s = axis.span(w.xy(i).x, w.x.scale);
        lo = @min(lo, s.min);
        hi = @max(hi, s.max);
    }
    if (!any and w.datasets.len > 0) {
        const s = axis.span(w.datasets[0].scale(), w.x.scale);
        lo = s.min;
        hi = s.max;
    }
    const a = axis.fitRange(lo, hi, w.x.scale, 0) orelse return false;
    assert(a.scale == w.x.scale);
    w.x = a;
    return true;
}

/// Pane `p`'s own x axis fitted to its traces' shown steps: their x extent, or their value
/// extent in histogram mode. Asserts the pane shows its own x.
pub fn ownX(w: *Waves, p: usize) bool {
    assert(w.panes.props[p].ownX());
    const scale = w.panes.x[p].scale;
    const histogram = w.panes.props[p].mode == .histogram;
    var lo = std.math.inf(f64);
    var hi = -std.math.inf(f64);
    for (0..w.traces.len) |i| {
        if (w.traces.pane[i] != p) continue;
        const c = w.xy(i);
        const col = if (histogram) c.y else c.x;
        for (w.shownStepSlice(i)) |s| {
            const m = axis.span(col[s.start..s.end], scale);
            lo = @min(lo, m.min);
            hi = @max(hi, m.max);
        }
    }
    const a = axis.fitRange(lo, hi, scale, 0) orelse return false;
    assert(a.scale == scale);
    w.panes.x[p] = a;
    return true;
}

/// Every pane's y axis refitted.
pub fn everyY(w: *Waves) void {
    assert(w.panes.len >= 1);
    assert(w.panes.len <= pane.max_panes);
    for (0..w.panes.len) |p| _ = y(w, p);
}

/// Pane `p`'s y over its visible x, padded 5% (the bin counts in histogram mode: `0` (log
/// `0.5`) to 1.05 × the largest count).
pub fn y(w: *Waves, p: usize) bool {
    assert(p < w.panes.len);
    const scale = w.panes.y[p].scale;
    if (w.panes.props[p].mode == .histogram) {
        var counts: [pane.max_bins]u32 = undefined;
        var most: u32 = 1;
        for (0..w.traces.len) |i| {
            if (w.traces.pane[i] != p) continue;
            for (w.histogram(i, &counts)) |c| most = @max(most, c);
        }
        const lo: f64 = if (scale == .linear) 0 else 0.5;
        w.panes.y[p] = .{ .lo = lo, .hi = @as(f64, @floatFromInt(most)) * 1.05, .scale = scale };
        assert(w.panes.y[p].valid());
        return true;
    }
    const xa = w.xOf(p);
    var all = expr.MinMax.empty;
    for (0..w.traces.len) |i| {
        if (w.traces.pane[i] != p) continue;
        const c = w.xy(i);
        const st = w.shownStepSlice(i);
        const seen = axis.extent(c.x, c.y, st, xa.lo, xa.hi);
        const min = if (scale == .log and seen.min <= 0) minPositive(
            c.x,
            c.y,
            st,
            xa.lo,
            xa.hi,
        ) else seen.min;
        all.min = @min(all.min, min);
        all.max = @max(all.max, seen.max);
    }
    const a = axis.fitRange(all.min, all.max, scale, 0.05) orelse return false;
    assert(a.scale == scale);
    w.panes.y[p] = a;
    return true;
}

/// Smallest positive y over the samples with x in `[x_lo, x_hi]` (log-y autoscale); `+inf`
/// when none is.
// ponytail: scalar scan, only on log-y panes whose data crosses zero.
fn minPositive(xs: []const f64, ys: []const f64, st: []const Step, x_lo: f64, x_hi: f64) f64 {
    assert(xs.len == ys.len);
    var m = std.math.inf(f64);
    for (st) |s| {
        assert(s.end <= xs.len);
        for (s.start..s.end) |k| {
            if (xs[k] >= x_lo and xs[k] <= x_hi and ys[k] > 0 and ys[k] < m) m = ys[k];
        }
    }
    assert(m > 0);
    return m;
}
