//! The waveform viewer's tables: datasets, traces, panes, the shared x view and the cursors,
//! written only by `apply` (apply.zig) from a `Request` and by `reload` when new data replaces the
//! datasets. This file holds the tables, their computed readers and the reload.
//!
//! Data design: a viewer shows a handful of panes and tens of traces over a few datasets;
//! each trace may hold millions of points. Capacities `max_panes`, `max_traces`,
//! `max_datasets`; pane, trace and dataset indices `u8`, colours RGBA8, ranges f64 data
//! units, points and steps u32. Drawing walks traces in order reading pane, colour, style and
//! the column together, so trace rows are fixed-capacity SoA columns; the column itself is
//! the dataset's storage for a plain signal (`xy`). Session lifetime.
//!
//! Change log: `epoch` is bumped by every `apply` call (refused ones too: a spurious cache
//! miss is harmless) and every `reload`; it keys the painter's decimation caches. No per-row
//! log (ponytail: the tables are tiny; add one when a presenter caches per row).
//!
//! Invariants (`check`, after every write): every row's pane and dataset exist, columns are
//! as long as their axis, every axis and property row is valid, cursors are finite or NaN
//! (absent), and no locked pane holds a trace on its own axis.

const std = @import("std");
const assert = std.debug.assert;
const pane = @import("pane.zig");
const axis = @import("axis.zig");
const plot_mod = @import("plot.zig");
const trace = @import("trace.zig");
const digital = @import("digital.zig");
const request = @import("request.zig");

const Allocator = std.mem.Allocator;
const Axis = axis.Axis;
const PaneProps = pane.PaneProps;
const RawPlot = plot_mod.RawPlot;
const Step = plot_mod.Step;
const max_panes = pane.max_panes;
const nan = std.math.nan(f64);

/// The x and y columns of one trace, borrowed and of equal length.
pub const TraceColumns = struct { x: []const f64, y: []const f64 };

/// Indices `[start, end)` into a trace's steps.
pub const StepRange = struct { start: usize, end: usize };

/// Pane rows (fixed-capacity SoA, `1..=max_panes`): y axis, own x axis (used when
/// `props.ownX()`), properties, horizontal cursors (NaN = absent).
pub const Panes = struct {
    len: u8 = 0,
    y: [max_panes]Axis = undefined,
    x: [max_panes]Axis = undefined,
    props: [max_panes]PaneProps = undefined,
    hcursors: [max_panes][2]f64 = undefined,

    /// Appends a pane with default properties, its own x starting at `x`. Asserts capacity.
    pub fn push(p: *Panes, x: Axis) void {
        assert(p.len < max_panes);
        assert(x.valid());
        p.y[p.len] = axis.unit;
        p.x[p.len] = x;
        p.props[p.len] = .{};
        p.hcursors[p.len] = .{ nan, nan };
        p.len += 1;
    }

    /// Removes row `i`; later rows move up.
    pub fn remove(p: *Panes, i: usize) void {
        assert(i < p.len);
        assert(p.len > 1);
        for (i..p.len - 1) |k| {
            p.y[k] = p.y[k + 1];
            p.x[k] = p.x[k + 1];
            p.props[k] = p.props[k + 1];
            p.hcursors[k] = p.hcursors[k + 1];
        }
        p.len -= 1;
    }
};

/// The viewer tables. Per-trace readers assert `i < traces.len`; a row index is valid until
/// the next write (rows shift up when an earlier one is removed). Fields are read directly
/// (columns); the methods are the readers that compute.
pub const Waves = struct {
    /// Owned (`init`, `reload`).
    datasets: []RawPlot,
    traces: trace.Traces = .{},
    panes: Panes = .{},
    /// The shared x axis, shown by every locked pane.
    x: Axis,
    /// Vertical cursors (shared-x data units), indexed by `Cursor`; NaN = absent.
    cursors: [2]f64 = .{ nan, nan },
    epoch: u32 = 0,

    /// Applies one request (apply.zig).
    pub const apply = @import("apply.zig").apply;

    /// A viewer over `datasets` (taken) with one empty pane; x spans the first dataset's
    /// scale exactly. Asserts at most `max_datasets`.
    pub fn init(datasets: []RawPlot) Waves {
        assert(datasets.len <= pane.max_datasets);
        var x = axis.unit;
        if (datasets.len > 0) {
            const s = axis.span(datasets[0].scale(), .linear);
            x = axis.fitRange(s.min, s.max, .linear, 0) orelse axis.unit;
        }
        var w: Waves = .{ .datasets = datasets, .x = x };
        w.panes.push(x);
        w.check();
        assert(w.traces.len == 0);
        return w;
    }

    /// Frees the datasets and every trace.
    pub fn deinit(w: *Waves, gpa: Allocator) void {
        assert(w.datasets.len <= pane.max_datasets);
        w.check();
        w.traces.deinit(gpa);
        freeDatasets(gpa, w.datasets);
        w.* = undefined;
    }

    /// The x and y columns trace `i` draws (equal length); for a plain signal both borrow
    /// the dataset. Valid until the next write.
    pub fn xy(w: *const Waves, i: usize) TraceColumns {
        assert(i < w.traces.len);
        const d = &w.datasets[w.traces.dataset[i]];
        const e = &w.traces.eval[i];
        const x: []const f64 = if (e.axis) |a| a.x else d.scale();
        const y: []const f64 = switch (e.y) {
            .raw => |v| d.col(v),
            .owned => |o| o,
        };
        assert(x.len == y.len);
        return .{ .x = x, .y = y };
    }

    /// Sweep steps of trace `i`, partitioning its columns.
    pub fn steps(w: *const Waves, i: usize) []const Step {
        assert(i < w.traces.len);
        const own = w.traces.eval[i].axis;
        const s: []const Step = if (own) |a| a.steps else w.datasets[w.traces.dataset[i]].steps;
        assert(s.len > 0);
        return s;
    }

    /// Indices into `steps(i)` that trace `i`'s pane shows: all, the tracked one, or none
    /// when the trace has no such step.
    pub fn shownSteps(w: *const Waves, i: usize) StepRange {
        const n = w.steps(i).len;
        const r: StepRange = if (w.panes.props[w.traces.pane[i]].step) |s|
            (if (s < n) .{ .start = s, .end = s + 1 } else .{ .start = n, .end = n })
        else
            .{ .start = 0, .end = n };
        assert(r.start <= r.end);
        assert(r.end <= n);
        return r;
    }

    /// The shown steps of trace `i` as a slice of `steps(i)`.
    pub fn shownStepSlice(w: *const Waves, i: usize) []const Step {
        assert(i < w.traces.len);
        const r = w.shownSteps(i);
        assert(r.end <= w.steps(i).len);
        return w.steps(i)[r.start..r.end];
    }

    /// The x axis pane `p` shows: its own when `ownX`, else the shared one.
    pub fn xOf(w: *const Waves, p: usize) Axis {
        assert(p < w.panes.len);
        const a = if (w.panes.props[p].ownX()) w.panes.x[p] else w.x;
        assert(a.valid());
        return a;
    }

    /// True when trace `i` is on its own axis (`fft` bins, per-step results).
    pub fn hasOwnAxis(w: *const Waves, i: usize) bool {
        assert(i < w.traces.len);
        const own = w.traces.eval[i].axis != null;
        assert(!own or w.panes.props[w.traces.pane[i]].ownX());
        return own;
    }

    /// Bus width of trace `i` in bits; 0 for a single signal.
    pub fn busBits(w: *const Waves, i: usize) u8 {
        assert(i < w.traces.len);
        const b = w.traces.eval[i].bits;
        assert(b <= pane.max_bus_bits);
        return b;
    }

    /// Trace `i`'s value at `x` in the first shown step whose ascending x range holds it;
    /// null when none does. Interpolated linearly, held for a bus. O(steps + log points).
    pub fn valueAt(w: *const Waves, i: usize, x: f64) ?f64 {
        assert(i < w.traces.len);
        const how = w.sampling(i);
        const r = w.shownSteps(i);
        for (r.start..r.end) |s| {
            if (w.sampleAt(i, s, x, how)) |v| {
                assert(!std.math.isNan(x));
                return v;
            }
        }
        return null;
    }

    /// Trace `i`'s value at `x` in step `s` (an index into `steps(i)`, asserted), as
    /// `valueAt` reads one step.
    pub fn valueAtStep(w: *const Waves, i: usize, s: usize, x: f64) ?f64 {
        assert(i < w.traces.len);
        assert(s < w.steps(i).len);
        return w.sampleAt(i, s, x, w.sampling(i));
    }

    /// Trace `i`'s logic value at `x`: a bus's value (saturating), or 1 when the held sample is at
    /// or above its pane's threshold; null outside the shown steps.
    pub fn logicAt(w: *const Waves, i: usize, x: f64) ?u32 {
        assert(i < w.traces.len);
        const threshold = w.panes.props[w.traces.pane[i]].threshold;
        const r = w.shownSteps(i);
        const y = for (r.start..r.end) |s| {
            if (w.sampleAt(i, s, x, .hold)) |y| break y;
        } else return null;
        const bus = w.busBits(i) > 0;
        const level = if (bus) digital.satU32(y) else @intFromBool(y >= threshold);
        assert(bus or level <= 1);
        return level;
    }

    /// The step of pane `p`'s traces whose value at `x` is closest to `y` (in transformed
    /// units on a log y axis): dataset tracking, xschem `t`. Null for a non-analog or
    /// missing pane, or when no step covers `x`.
    pub fn closestStep(w: *const Waves, p: u8, x: f64, y: f64) ?u32 {
        assert(w.panes.len >= 1);
        if (p >= w.panes.len or w.panes.props[p].mode != .analog) return null;
        const ya = w.panes.y[p];
        var best_d = std.math.inf(f64);
        var best: ?u32 = null;
        for (0..w.traces.len) |i| {
            if (w.traces.pane[i] != p) continue;
            for (0..w.steps(i).len) |s| {
                const v = w.valueAtStep(i, s, x) orelse continue;
                const dist = @abs(ya.t(v) - ya.t(y));
                if (std.math.isFinite(dist) and (best == null or dist < best_d)) {
                    best_d = dist;
                    best = @intCast(s);
                }
            }
        }
        assert(best == null or best_d >= 0);
        return best;
    }

    /// Trace `i`'s histogram into `out[0..bins]`: its pane's `bins` counts of the shown steps'
    /// samples over the pane's x axis. Asserts `out` holds `bins`.
    pub fn histogram(w: *const Waves, i: usize, out: []u32) []u32 {
        const p = w.traces.pane[i];
        const xa = w.xOf(p);
        const bins: usize = w.panes.props[p].bins;
        assert(bins >= 2);
        assert(bins <= out.len);
        const counts = out[0..bins];
        @memset(counts, 0);
        const y = w.xy(i).y;
        for (w.shownStepSlice(i)) |s| {
            digital.binCounts(y[s.start..s.end], xa.t(xa.lo), xa.t(xa.hi), xa.scale, counts);
        }
        return counts;
    }

    /// Replaces the datasets (taken; the old ones are freed) and re-evaluates every trace, keeping
    /// panes, properties, ranges and cursors. Returns `src: reason` (in `arena`) for each trace
    /// that no longer evaluates; those are removed.
    pub fn reload(
        w: *Waves,
        gpa: Allocator,
        arena: Allocator,
        datasets: []RawPlot,
    ) ![]const []const u8 {
        assert(datasets.len <= pane.max_datasets);
        freeDatasets(gpa, w.datasets);
        w.datasets = datasets;
        const n = w.traces.len;
        var keep: [pane.max_traces]bool = @splat(true);
        var dropped: std.ArrayList([]const u8) = .empty;
        try dropped.ensureTotalCapacity(arena, n);
        for (0..n) |i| {
            const why = try w.reevaluate(gpa, arena, i) orelse continue;
            keep[i] = false;
            // tidy: allow(allocation-in-loop) the message arena: one text per dropped trace
            const msg = try std.fmt.allocPrint(arena, "{s}: {s}", .{ w.traces.src[i], why });
            dropped.appendAssumeCapacity(msg);
        }
        w.traces.retain(gpa, keep[0..n]);
        w.epoch +%= 1;
        w.check();
        assert(w.traces.len + dropped.items.len == n);
        return dropped.items;
    }

    /// Re-evaluates trace `i` over the new datasets; null when kept, else why it goes.
    fn reevaluate(w: *Waves, gpa: Allocator, arena: Allocator, i: usize) !?[]const u8 {
        assert(i < w.traces.len);
        const p = w.traces.pane[i];
        const ds = w.traces.dataset[i];
        if (ds >= w.datasets.len) return try refusalText(arena, .{ .no_dataset = ds });
        const own_x = w.panes.props[p].ownX();
        const r = try trace.evaluate(
            gpa,
            arena,
            &w.datasets[ds],
            w.traces.src[i],
            w.panes.props[p].threshold,
        );
        switch (r) {
            .trace => |e| {
                var ev = e;
                if (ev.axis == null or own_x) {
                    w.traces.eval[i].deinit(gpa);
                    w.traces.eval[i] = ev;
                    return null;
                }
                ev.deinit(gpa);
                return try refusalText(arena, .own_axis);
            },
            .value => |v| return try std.fmt.allocPrint(arena, "now a value ({s})", .{v}),
            .refused => |rf| return try refusalText(arena, rf),
        }
    }

    /// How trace `i` reads between samples: held for a bus, else interpolated.
    fn sampling(w: *const Waves, i: usize) Sampling {
        assert(i < w.traces.len);
        assert(w.busBits(i) == 0 or !w.hasOwnAxis(i));
        return if (w.busBits(i) > 0) .hold else .interpolate;
    }

    /// Trace `i`'s value at `x` in step `s`; null outside the step's x range (so a NaN x
    /// and a descending step's interior read nothing).
    fn sampleAt(w: *const Waves, i: usize, s: usize, x: f64, how: Sampling) ?f64 {
        const c = w.xy(i);
        const st = w.steps(i)[s];
        assert(st.end <= c.x.len);
        const sx = c.x[st.start..st.end];
        const sy = c.y[st.start..st.end];
        assert(sx.len > 0);
        if (!(sx[0] <= x and x <= sx[sx.len - 1])) return null;
        if (how == .hold) {
            const k = axis.partitionLessEq(sx, x);
            assert(k >= 1);
            return sy[k - 1];
        }
        const k = axis.partitionLess(sx, x);
        assert(k < sx.len);
        if (k == 0 or sx[k] == x) return sy[k];
        const x0 = sx[k - 1];
        const x1 = sx[k];
        const y0 = sy[k - 1];
        const y1 = sy[k];
        return y0 + (y1 - y0) * (x - x0) / (x1 - x0);
    }

    /// Asserts the cross-table invariants listed in the file comment.
    pub fn check(w: *const Waves) void {
        const n = w.traces.len;
        const np = w.panes.len;
        assert(n <= pane.max_traces);
        assert(np > 0);
        assert(np <= max_panes);
        assert(w.datasets.len <= pane.max_datasets);
        assert(w.x.valid());
        assert(std.math.isNan(w.cursors[0]) or std.math.isFinite(w.cursors[0]));
        assert(std.math.isNan(w.cursors[1]) or std.math.isFinite(w.cursors[1]));
        for (0..np) |p| {
            assert(w.panes.y[p].valid());
            assert(w.panes.x[p].valid());
            assert(w.panes.props[p].valid());
            for (w.panes.hcursors[p]) |h| assert(std.math.isNan(h) or std.math.isFinite(h));
        }
        for (0..n) |i| {
            assert(w.traces.pane[i] < np);
            assert(w.traces.dataset[i] < w.datasets.len);
            assert(w.traces.src[i].len > 0);
            assert(w.traces.eval[i].axis == null or w.panes.props[w.traces.pane[i]].ownX());
            const c = w.xy(i);
            assert(c.x.len == c.y.len);
        }
    }
};

/// How `Waves` reads a trace between two samples.
const Sampling = enum { interpolate, hold };

/// A refusal's display text in `arena`.
pub fn refusalText(arena: Allocator, r: request.Refusal) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    r.format(&out.writer) catch return error.OutOfMemory;
    return out.written();
}

/// Frees `datasets` and every plot in it.
pub fn freeDatasets(gpa: Allocator, datasets: []RawPlot) void {
    assert(datasets.len <= pane.max_datasets);
    for (datasets) |*d| d.deinit(gpa);
    gpa.free(datasets);
}
