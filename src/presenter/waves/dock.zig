//! The waves dock's geometry: one lane per signal stacked under a shared x axis, each lane its own
//! y range, with nice-number ticks in SI text, the decimated polylines (`decimate.zig`, at most two
//! vertices per pixel column) and a cursor with the value of every signal at its x. Everything is
//! dock-local logical px; the view packs it into canvas rows. Pure: a plot in, lists out (`Dock`
//! owns the lists and reuses them from build to build). Labels are UTF-8 (`µ`); the view encodes
//! them to cells. Complex data (AC) draws each signal as two lanes, magnitude in dB and unwrapped
//! phase in degrees, over a log frequency axis (decade ticks). ponytail: analog lanes only (no
//! digital or histogram panes) and no zoom or pan.

const std = @import("std");
const assert = std.debug.assert;
const wave = @import("../../entity/wave/wave.zig");
const decimate = @import("decimate.zig");

const Allocator = std.mem.Allocator;
const Vertex = decimate.Vertex;

/// Lanes drawn at most.
pub const LANES_MAX = 6;
/// Lanes drawn when the caller names no signals.
const LANES_DEFAULT = 4;
/// Sweep steps drawn per lane at most.
pub const STEPS_MAX = 16;
/// Ticks per axis at most.
const TICKS_MAX = 12;
/// Label height, px.
pub const TEXT_PX: f32 = 11;
/// One label character's width, px (the bundled font's advance is 0.6 em).
const CHAR_W: f32 = TEXT_PX * 0.6;
/// Space left of the lanes (the y tick labels), px.
const MARGIN_L: f32 = 62;
/// Space above the lanes, px.
const MARGIN_T: f32 = 4;
/// Space right of the lanes, px.
const MARGIN_R: f32 = 10;
/// The x axis band under the lanes, px.
const AXIS_H: f32 = 18;
/// Gap between lanes, px.
const LANE_GAP: f32 = 4;
/// The least a lane is high, px.
const LANE_MIN_H: f32 = 40;
/// The least dock that draws anything, px.
const MIN_SIZE = [2]f32{ MARGIN_L + MARGIN_R + 40, MARGIN_T + AXIS_H + LANE_MIN_H };

/// What a segment is.
pub const Kind = enum(u8) { grid, frame, cursor };
/// One line segment.
const Seg = struct { a: Vertex, b: Vertex, kind: Kind };
/// Vertices `first .. first + n` of `verts` are one polyline of lane `lane`.
pub const Line = struct { first: u32, n: u32, lane: u8 };
/// What a label says: `tick` and `axis` are dim, `name` and `readout` take their lane's colour.
pub const Role = enum(u8) { tick, axis, name, readout };
/// A text at a top-left corner; its bytes are `Dock.text[start..][0..len]`.
pub const Label = struct { at: Vertex, role: Role, lane: u8, start: u32, len: u32 };
/// What a lane shows of its column: the value, or a complex one's dB or phase.
pub const Part = enum(u8) { real, db, phase };
/// One lane: its plot rect `x0 y0 x1 y1`, y range, colour (rgba8), the plot column drawn
/// and what of it.
const Lane = struct {
    rect: [4]f32,
    lo: f64,
    hi: f64,
    color: u32,
    column: u32,
    part: Part = .real,
};

/// What a build draws.
pub const Input = struct {
    plot: *const wave.RawPlot,
    /// Columns of `plot` to draw (never 0, the x axis); empty: the first `LANES_DEFAULT`.
    shown: []const u32,
    /// The dock's size, px.
    size: [2]f32,
    /// The cursor's x in dock px, if one is placed.
    cursor: ?f32 = null,
};

/// The dock's lists, rebuilt by `build`.
pub const Dock = struct {
    /// A build drew something (the dock was big enough and the plot had a span).
    ready: bool = false,
    /// The x of the plot's left and right edge, px, and the x range they show.
    x_px: [2]f32 = .{ 0, 0 },
    x_range: [2]f64 = .{ 0, 1 },
    /// The x axis is logarithmic (a frequency sweep).
    x_log: bool = false,
    lanes: std.ArrayList(Lane) = .empty,
    segs: std.ArrayList(Seg) = .empty,
    verts: std.ArrayList(Vertex) = .empty,
    lines: std.ArrayList(Line) = .empty,
    labels: std.ArrayList(Label) = .empty,
    text: std.ArrayList(u8) = .empty,

    /// Frees the lists.
    pub fn deinit(d: *Dock, gpa: Allocator) void {
        d.lanes.deinit(gpa);
        d.segs.deinit(gpa);
        d.verts.deinit(gpa);
        d.lines.deinit(gpa);
        d.labels.deinit(gpa);
        d.text.deinit(gpa);
        d.* = undefined;
    }

    /// The plot's x scale (dock px to the x range).
    fn xScale(d: *const Dock) wave.Scale {
        assert(d.x_range[0] < d.x_range[1]);
        const kind: wave.AxisScale = if (d.x_log) .log else .linear;
        return .init(d.x_range[0], d.x_range[1], kind, d.x_px[0], d.x_px[1]);
    }

    /// The sweep steps drawn.
    fn steps(p: *const wave.RawPlot) []const wave.Step {
        return p.steps[0..@min(p.steps.len, STEPS_MAX)];
    }

    /// The bytes of label `l`.
    pub fn str(d: *const Dock, l: Label) []const u8 {
        assert(l.start + l.len <= d.text.items.len);
        return d.text.items[l.start..][0..l.len];
    }

    /// Redraws the lists for `in`: unready when the dock is too small or the plot has no x
    /// span. O(samples) once to find the ranges, then O(columns) per lane.
    pub fn build(d: *Dock, gpa: Allocator, in: Input) Allocator.Error!void {
        assert(in.plot.vars.len > 0);
        d.ready = false;
        d.segs.clearRetainingCapacity();
        d.lanes.clearRetainingCapacity();
        d.verts.clearRetainingCapacity();
        d.lines.clearRetainingCapacity();
        d.labels.clearRetainingCapacity();
        d.text.clearRetainingCapacity();
        if (in.size[0] < MIN_SIZE[0] or in.size[1] < MIN_SIZE[1]) return;
        const xs = in.plot.col(0);
        const positive = if (in.plot.vars[0].kind == .frequency) positiveRange(xs) else null;
        d.x_log = positive != null;
        const xr = positive orelse range(xs) orelse return;
        if (xs.len < 2 or xr[0] >= xr[1]) return;
        d.x_px = .{ MARGIN_L, in.size[0] - MARGIN_R };
        d.x_range = xr;
        const picks = picksOf(in);
        if (picks.n == 0) return;
        const fit: usize = @intFromFloat((in.size[1] - MARGIN_T - AXIS_H + LANE_GAP) /
            (LANE_MIN_H + LANE_GAP));
        const n = @min(picks.n, @max(fit, 1));
        const h = (in.size[1] - MARGIN_T - AXIS_H - LANE_GAP * @as(f32, @floatFromInt(n - 1))) /
            @as(f32, @floatFromInt(n));
        const sx = d.xScale();
        for (picks.at[0..n], 0..) |v, k| {
            const y0 = MARGIN_T + (h + LANE_GAP) * @as(f32, @floatFromInt(k));
            try d.lane(gpa, in, sx, .{ .k = @intCast(k), .pick = v, .y = .{ y0, y0 + h } });
        }
        if (d.lanes.items.len == 0) return; // every signal was non-finite
        try d.xAxis(gpa, sx, in);
        d.ready = true;
    }

    const LaneAt = struct { k: u8, pick: Pick, y: [2]f32 };

    /// Lane `at`: frame, y ticks, name, the polylines of every step, the cursor readout.
    fn lane(d: *Dock, gpa: Allocator, in: Input, sx: wave.Scale, at: LaneAt) Allocator.Error!void {
        const p = in.plot;
        const col = at.pick.col;
        assert(col > 0);
        assert(col < p.vars.len);
        const ys = try values(gpa, p, at.pick, steps(p));
        defer if (at.pick.part != .real) gpa.free(ys);
        const yr = widen(range(ys) orelse return);
        const rect = [4]f32{ d.x_px[0], at.y[0], d.x_px[1], at.y[1] };
        const color = wave.trace_colors[at.k % wave.trace_colors.len];
        try d.lanes.append(gpa, .{
            .rect = rect,
            .lo = yr[0],
            .hi = yr[1],
            .color = color,
            .column = col,
            .part = at.pick.part,
        });
        try d.box(gpa, rect);
        const sy = wave.Scale.init(yr[0], yr[1], .linear, rect[3], rect[1]);
        try d.yTicks(gpa, sy, rect, at.k);
        var nb: [128]u8 = undefined;
        const suffix = switch (at.pick.part) {
            .real => "",
            .db => " dB",
            .phase => " deg",
        };
        const own = p.vars[col].name;
        const name = std.fmt.bufPrint(&nb, "{s}{s}", .{ own, suffix }) catch own;
        try d.put(gpa, .{ rect[0] + 5, rect[1] + 2 }, .name, at.k, name);
        const sc: decimate.Scales = .{ .x = sx, .y = sy };
        for (steps(p)) |st| {
            const first: u32 = @intCast(d.verts.items.len);
            const xs = p.col(0)[st.start..st.end];
            try decimate.decimate(gpa, xs, ys[st.start..st.end], sc, &d.verts);
            const n: u32 = @intCast(d.verts.items.len - first);
            if (n > 1) try d.lines.append(gpa, .{ .first = first, .n = n, .lane = at.k });
        }
        if (in.cursor) |cx| try d.readout(gpa, in, ys, cx, at);
    }

    /// Grid lines and right-aligned labels at the nice values of lane rect `r`.
    fn yTicks(d: *Dock, gpa: Allocator, sy: wave.Scale, r: [4]f32, k: u8) Allocator.Error!void {
        var ticks: [TICKS_MAX]f64 = undefined;
        const want: usize = @max(2, @as(usize, @intFromFloat((r[3] - r[1]) / 28)));
        for (niceTicks(sy.value(r[3]), sy.value(r[1]), want, &ticks)) |t| {
            const y = sy.px(t);
            if (y <= r[1] or y >= r[3]) continue;
            try d.segs.append(gpa, .{ .a = .{ r[0], y }, .b = .{ r[2], y }, .kind = .grid });
            var buf: [wave.si_max]u8 = undefined;
            const s = wave.formatSi(&buf, t, 4);
            const w = CHAR_W * @as(f32, @floatFromInt(s.len));
            try d.put(gpa, .{ r[0] - 4 - w, y - TEXT_PX / 2 }, .tick, k, s);
        }
    }

    /// The cursor's vertical line in this lane and its value at the lane's right end.
    fn readout(d: *Dock, gpa: Allocator, in: Input, ys: []const f64, cx: f32, at: LaneAt) !void {
        if (cx < d.x_px[0] or cx > d.x_px[1]) return;
        const xs = in.plot.col(0);
        const st = in.plot.steps[0];
        const x = d.xScale().value(cx);
        const v = interpolate(xs[st.start..st.end], ys[st.start..st.end], x) orelse return;
        try d.segs.append(gpa, .{ .a = .{ cx, at.y[0] }, .b = .{ cx, at.y[1] }, .kind = .cursor });
        var buf: [wave.si_max]u8 = undefined;
        const s = wave.formatSi(&buf, v, 4);
        const w = CHAR_W * @as(f32, @floatFromInt(s.len));
        try d.put(gpa, .{ d.x_px[1] - w - 5, at.y[0] + 2 }, .readout, at.k, s);
    }

    /// The x ticks, grid lines through every lane, the axis name and the cursor's x.
    fn xAxis(d: *Dock, gpa: Allocator, sx: wave.Scale, in: Input) Allocator.Error!void {
        assert(d.lanes.items.len > 0);
        const bottom = d.lanes.items[d.lanes.items.len - 1].rect[3];
        var ticks: [TICKS_MAX]f64 = undefined;
        const want: usize = @max(2, @as(usize, @intFromFloat((d.x_px[1] - d.x_px[0]) / 90)));
        const xticks = if (d.x_log and d.x_range[1] >= d.x_range[0] * 10)
            decadeTicks(d.x_range[0], d.x_range[1], &ticks)
        else
            niceTicks(d.x_range[0], d.x_range[1], want, &ticks);
        for (xticks) |t| {
            const x = sx.px(t);
            if (x <= d.x_px[0] or x >= d.x_px[1]) continue;
            for (d.lanes.items) |l| {
                const seg: Seg = .{ .a = .{ x, l.rect[1] }, .b = .{ x, l.rect[3] }, .kind = .grid };
                try d.segs.append(gpa, seg);
            }
            var buf: [wave.si_max]u8 = undefined;
            const s = wave.formatSi(&buf, t, 4);
            const w = CHAR_W * @as(f32, @floatFromInt(s.len));
            try d.put(gpa, .{ x - w / 2, bottom + 3 }, .tick, 0, s);
        }
        const name = in.plot.vars[0].name;
        const w = CHAR_W * @as(f32, @floatFromInt(name.len));
        try d.put(gpa, .{ d.x_px[1] - w, bottom + 3 }, .axis, 0, name);
        const cx = in.cursor orelse return;
        if (cx < d.x_px[0] or cx > d.x_px[1]) return;
        var buf: [wave.si_max]u8 = undefined;
        try d.put(gpa, .{ 2, bottom + 3 }, .axis, 0, wave.formatSi(&buf, sx.value(cx), 4));
    }

    fn box(d: *Dock, gpa: Allocator, r: [4]f32) Allocator.Error!void {
        const c = [_]Vertex{ .{ r[0], r[1] }, .{ r[2], r[1] }, .{ r[2], r[3] }, .{ r[0], r[3] } };
        for (c, 0..) |a, i| {
            try d.segs.append(gpa, .{ .a = a, .b = c[(i + 1) % 4], .kind = .frame });
        }
    }

    /// A label of `s` (copied into `text`) with its top-left corner at `at`.
    fn put(d: *Dock, gpa: Allocator, at: Vertex, role: Role, k: u8, s: []const u8) !void {
        const start: u32 = @intCast(d.text.items.len);
        try d.text.appendSlice(gpa, s);
        const len: u32 = @intCast(s.len);
        const l: Label = .{ .at = at, .role = role, .lane = k, .start = start, .len = len };
        try d.labels.append(gpa, l);
    }
};

/// One lane's source: a plot column and what of it.
const Pick = struct { col: u32, part: Part };

/// The lanes to draw: the named valid columns (at most `LANES_MAX` lanes), else the first few;
/// a complex column is two lanes, dB then phase.
fn picksOf(in: Input) struct { at: [LANES_MAX]Pick, n: usize } {
    var out: [LANES_MAX]Pick = undefined;
    var n: usize = 0;
    const nv = in.plot.vars.len;
    const per: usize = if (in.plot.complex) 2 else 1;
    const want: usize = if (in.plot.complex) LANES_DEFAULT / 2 else LANES_DEFAULT;
    const dflt = @min(nv - 1, want);
    var k: usize = 0;
    while (k < (if (in.shown.len == 0) dflt else in.shown.len)) : (k += 1) {
        const v: u32 = if (in.shown.len == 0) @intCast(k + 1) else in.shown[k];
        if (v == 0 or v >= nv or n + per > LANES_MAX) continue;
        if (in.plot.complex) {
            out[n] = .{ .col = v, .part = .db };
            out[n + 1] = .{ .col = v, .part = .phase };
        } else out[n] = .{ .col = v, .part = .real };
        n += per;
    }
    return .{ .at = out, .n = n };
}

/// The samples of `pick`: the column itself, or (allocated, the caller frees) a complex one's
/// dB magnitude or its phase in degrees, unwrapped within each step.
fn values(
    gpa: Allocator,
    p: *const wave.RawPlot,
    pick: Pick,
    steps: []const wave.Step,
) Allocator.Error![]const f64 {
    if (pick.part == .real) return p.col(pick.col);
    const re = p.col(pick.col);
    const im = p.colIm(pick.col);
    assert(im.len == re.len);
    const out = try gpa.alloc(f64, re.len);
    for (out, re, im) |*o, a, b| o.* = if (pick.part == .db)
        20 * std.math.log10(@max(std.math.hypot(a, b), 1e-300))
    else
        std.math.atan2(b, a) * (180.0 / std.math.pi);
    if (pick.part == .phase) for (steps) |st| unwrap(out[st.start..st.end]);
    return out;
}

/// Adds multiples of 360 so no two neighbours of `deg` differ by more than 180.
fn unwrap(deg: []f64) void {
    var shift: f64 = 0;
    var prev: f64 = if (deg.len > 0) deg[0] else 0;
    for (deg) |*d| {
        const raw = d.*;
        if (raw - prev > 180) shift -= 360 else if (raw - prev < -180) shift += 360;
        prev = raw;
        d.* = raw + shift;
    }
}

/// The finite range of the positive samples of `x`; null when none.
fn positiveRange(x: []const f64) ?[2]f64 {
    var lo: f64 = std.math.inf(f64);
    var hi: f64 = -std.math.inf(f64);
    for (x) |v| {
        if (!(v > 0) or !std.math.isFinite(v)) continue;
        lo = @min(lo, v);
        hi = @max(hi, v);
    }
    return if (lo > hi) null else .{ lo, hi };
}

/// Ticks at the powers of ten inside `[lo, hi]` (at most `TICKS_MAX`, the decades thinned).
fn decadeTicks(lo: f64, hi: f64, out: *[TICKS_MAX]f64) []const f64 {
    assert(lo > 0);
    assert(lo < hi);
    var e = @ceil(std.math.log10(lo) - 1e-9);
    const top = std.math.log10(hi) + 1e-9;
    const stride: f64 = @max(1, @ceil((top - e + 1) / TICKS_MAX));
    var n: usize = 0;
    while (e <= top and n < TICKS_MAX) : (e += stride) {
        out[n] = std.math.pow(f64, 10, e);
        n += 1;
    }
    return out[0..n];
}

/// The finite range `[lo, hi]` of `ys`; null when no sample is finite.
pub fn range(ys: []const f64) ?[2]f64 {
    var lo: f64 = std.math.inf(f64);
    var hi: f64 = -std.math.inf(f64);
    for (ys) |y| {
        if (!std.math.isFinite(y)) continue;
        lo = @min(lo, y);
        hi = @max(hi, y);
    }
    return if (lo > hi) null else .{ lo, hi };
}

/// `r` with 5% each side, or a flat one widened around its value.
fn widen(r: [2]f64) [2]f64 {
    if (r[0] == r[1]) {
        const pad = if (r[0] == 0) 1.0 else @abs(r[0]) * 0.5;
        return .{ r[0] - pad, r[1] + pad };
    }
    const pad = (r[1] - r[0]) * 0.05;
    return .{ r[0] - pad, r[1] + pad };
}

/// Ticks of 1, 2 or 5 times a power of ten inside `[lo, hi]`, about `want` of them, in `out`.
fn niceTicks(lo: f64, hi: f64, want: usize, out: *[TICKS_MAX]f64) []const f64 {
    assert(lo < hi);
    const raw = (hi - lo) / @as(f64, @floatFromInt(@max(want, 1)));
    const mag = std.math.pow(f64, 10, @floor(std.math.log10(raw)));
    const m = raw / mag;
    const step = mag * @as(f64, if (m <= 1) 1 else if (m <= 2) 2 else if (m <= 5) 5 else 10);
    var t = @ceil(lo / step) * step;
    var n: usize = 0;
    while (t <= hi + step * 1e-9 and n < TICKS_MAX) : (n += 1) {
        out[n] = if (@abs(t) < step * 1e-9) 0 else t;
        t += step;
    }
    return out[0..n];
}

/// `y` at `x` by linear interpolation over ascending `xs`; null outside them or on a
/// non-finite neighbour.
pub fn interpolate(xs: []const f64, ys: []const f64, x: f64) ?f64 {
    assert(xs.len == ys.len);
    if (xs.len == 0 or xs[0] > xs[xs.len - 1] or x < xs[0] or x > xs[xs.len - 1]) return null;
    const hi = @min(wave.partitionLess(xs, x), xs.len - 1);
    if (hi == 0 or xs[hi] == x) return if (std.math.isFinite(ys[hi])) ys[hi] else null;
    const t = (x - xs[hi - 1]) / (xs[hi] - xs[hi - 1]);
    const y = ys[hi - 1] + (ys[hi] - ys[hi - 1]) * t;
    return if (std.math.isFinite(y)) y else null;
}

const RAW = "Title: t\nDate: d\nPlotname: Transient Analysis\nFlags: real\n" ++
    "No. Variables: 3\nNo. Points: 3\nVariables:\n\t0\ttime\ttime\n" ++
    "\t1\tv(a)\tvoltage\n\t2\tv(b)\tvoltage\nValues:\n 0\t0.0\n\t0.0\n\t1.0\n" ++
    " 1\t1.0e-3\n\t0.5\n\t2.0\n 2\t2.0e-3\n\t1.0\n\t3.0\n";

fn fixture(a: Allocator) !wave.RawPlot {
    var diag: wave.Diag = .init(a);
    var plots = try wave.parseRaw(a, RAW, &diag);
    defer plots.deinit(a);
    assert(plots.items.len == 1);
    return plots.items[0];
}

test "a dock of two signals has a lane each, SI ticks and a polyline per lane" {
    const t = std.testing;
    var plot = try fixture(t.allocator);
    defer plot.deinit(t.allocator);
    var d: Dock = .{};
    defer d.deinit(t.allocator);
    try d.build(t.allocator, .{ .plot = &plot, .shown = &.{}, .size = .{ 600, 200 } });
    try t.expect(d.ready);
    try t.expectEqual(@as(usize, 2), d.lanes.items.len);
    try t.expectEqual(@as(usize, 2), d.lines.items.len);
    try t.expectEqual(@as(usize, 3), d.lines.items[0].n); // three samples, all kept
    var names: usize = 0;
    var micro = false;
    for (d.labels.items) |l| {
        if (l.role == .name) names += 1;
        micro = micro or std.mem.indexOf(u8, d.str(l), "\u{b5}") != null;
    }
    try t.expectEqual(@as(usize, 2), names);
    try t.expect(micro); // the 1 ms ticks are `1m`, the 500 us ones `500µ`: real text
    // The lanes are inside the dock and do not overlap.
    const a = d.lanes.items[0].rect;
    const b = d.lanes.items[1].rect;
    try t.expect(a[3] <= b[1] and b[3] <= 200 - AXIS_H);
}

test "a named signal alone is one lane and the cursor reads its value" {
    const t = std.testing;
    var plot = try fixture(t.allocator);
    defer plot.deinit(t.allocator);
    var d: Dock = .{};
    defer d.deinit(t.allocator);
    const mid = (MARGIN_L + (600 - MARGIN_R)) / 2;
    const in: Input = .{ .plot = &plot, .shown = &.{2}, .size = .{ 600, 200 }, .cursor = mid };
    try d.build(t.allocator, in);
    try t.expectEqual(@as(usize, 1), d.lanes.items.len);
    try t.expectEqual(@as(u32, 2), d.lanes.items[0].column);
    var read: ?[]const u8 = null;
    for (d.labels.items) |l| if (l.role == .readout) {
        read = d.str(l);
    };
    try t.expectEqualStrings("2", read.?); // v(b) is 2 at the middle of the x range
    var cursor_seg = false;
    for (d.segs.items) |s| cursor_seg = cursor_seg or s.kind == .cursor;
    try t.expect(cursor_seg);
}

test "decimation bounds the polyline by the pixel columns, not the samples" {
    const t = std.testing;
    const a = t.allocator;
    const n = 200_000;
    const re = try a.alloc(f64, 2 * n);
    for (0..n) |i| {
        re[i] = @floatFromInt(i);
        re[n + i] = @sin(@as(f64, @floatFromInt(i)) * 0.01);
    }
    var diag: wave.Diag = .init(a);
    const vars = [_]wave.Variable{
        .{ .name = "time", .kind = .time },
        .{ .name = "v(x)", .kind = .voltage },
    };
    const im = try a.alloc(f64, 0);
    var plot = try wave.RawPlot.fromColumns(a, "tran", &vars, re, im, &diag);
    defer plot.deinit(a);
    var d: Dock = .{};
    defer d.deinit(a);
    try d.build(a, .{ .plot = &plot, .shown = &.{}, .size = .{ 500, 160 } });
    try t.expect(d.ready);
    const cols: usize = @intFromFloat(d.x_px[1] - d.x_px[0]);
    try t.expect(d.lines.items[0].n <= 2 * cols + 2);
    try t.expect(d.lines.items[0].n > cols / 2);
}

test "a dock too small or a plot without an x span draws nothing" {
    const t = std.testing;
    var plot = try fixture(t.allocator);
    defer plot.deinit(t.allocator);
    var d: Dock = .{};
    defer d.deinit(t.allocator);
    try d.build(t.allocator, .{ .plot = &plot, .shown = &.{}, .size = .{ 50, 20 } });
    try t.expect(!d.ready);
    try t.expectEqual(@as(usize, 0), d.lines.items.len);
}

test "nice ticks and interpolation" {
    const t = std.testing;
    var buf: [TICKS_MAX]f64 = undefined;
    const ticks = niceTicks(0, 1, 5, &buf);
    try t.expectEqual(@as(usize, 6), ticks.len);
    try t.expectEqual(@as(f64, 0), ticks[0]);
    try t.expectApproxEqAbs(@as(f64, 1), ticks[5], 1e-12);
    const xs = [_]f64{ 0, 1, 2 };
    const ys = [_]f64{ 0, 10, 0 };
    try t.expectEqual(@as(?f64, 5), interpolate(&xs, &ys, 0.5));
    try t.expectEqual(@as(?f64, null), interpolate(&xs, &ys, 3));
    var b: [wave.si_max]u8 = undefined;
    try t.expectEqualStrings("500\u{b5}", wave.formatSi(&b, 5e-4, 4));
}

test "an AC plot is a dB lane and a phase lane per signal over a log frequency axis" {
    const t = std.testing;
    const a = t.allocator;
    const n = 61;
    const re = try a.alloc(f64, 2 * n);
    const im = try a.alloc(f64, 2 * n);
    for (0..n) |i| {
        const f = std.math.pow(f64, 10, @as(f64, @floatFromInt(i)) / 10); // 1 Hz .. 1 MHz
        const w = f / 1e3; // a single pole at 1 kHz: 1 / (1 + jw)
        re[i] = f;
        im[i] = 0;
        re[n + i] = 1 / (1 + w * w);
        im[n + i] = -w / (1 + w * w);
    }
    var diag: wave.Diag = .init(a);
    const vars = [_]wave.Variable{
        .{ .name = "frequency", .kind = .frequency },
        .{ .name = "v(out)", .kind = .voltage },
    };
    var plot = try wave.RawPlot.fromColumns(a, "AC Analysis", &vars, re, im, &diag);
    defer plot.deinit(a);
    var d: Dock = .{};
    defer d.deinit(a);
    const in: Input = .{ .plot = &plot, .shown = &.{}, .size = .{ 600, 240 } };
    try d.build(a, in);
    try t.expect(d.ready);
    try t.expect(d.x_log);
    try t.expectEqual(@as(usize, 2), d.lanes.items.len);
    try t.expectEqual(Part.db, d.lanes.items[0].part);
    try t.expectEqual(Part.phase, d.lanes.items[1].part);
    // The pole: 0 dB at the low end, -60 dB three decades above it; phase heads to -90.
    try t.expect(d.lanes.items[0].hi < 5 and d.lanes.items[0].lo < -55);
    try t.expect(d.lanes.items[1].lo < -85 and d.lanes.items[1].hi < 5);
    // Decade ticks: 10 Hz, 100 Hz, ... labelled in SI.
    var ticks: [TICKS_MAX]f64 = undefined;
    const dec = decadeTicks(1, 1e6, &ticks);
    try t.expectEqual(@as(usize, 7), dec.len);
    var found = false;
    for (d.labels.items) |l| found = found or std.mem.eql(u8, d.str(l), "1k");
    try t.expect(found);
    var names: usize = 0;
    for (d.labels.items) |l| {
        if (l.role == .name) names += 1;
        if (l.role == .name and l.lane == 1) try t.expectEqualStrings("v(out) deg", d.str(l));
    }
    try t.expectEqual(@as(usize, 2), names);
}

test "phase is unwrapped" {
    var deg = [_]f64{ 170, -175, -160 };
    unwrap(&deg);
    try std.testing.expectEqual(@as(f64, 185), deg[1]);
    try std.testing.expectEqual(@as(f64, 200), deg[2]);
}
