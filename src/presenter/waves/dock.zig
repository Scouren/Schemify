//! The waves dock's geometry: one lane per signal stacked under a shared x axis, each lane its name
//! and values over its own y range, with nice-number ticks in SI text, the decimated polylines
//! (`decimate.zig`, at most two vertices per pixel column), and the cursors: A and B where the
//! person put them, else one under the pointer, with the value of every signal at each. Everything
//! is dock-local logical px; the view packs it into canvas rows. Pure: a plot in, lists out (`Dock`
//! owns the lists and reuses them from build to build). Labels are UTF-8 (`µ`); the view encodes
//! them to cells. Complex data (AC) draws each signal as two lanes, magnitude in dB and unwrapped
//! phase in degrees, over a log frequency axis. A logarithmic y axis shows magnitudes: a current
//! into a terminal is negative. ponytail: analog lanes only (no digital or histogram panes).

const std = @import("std");
const assert = std.debug.assert;
const wave = @import("../../entity/wave/wave.zig");
const decimate = @import("decimate.zig");
const ticks_mod = @import("ticks.zig");

const Allocator = std.mem.Allocator;
const Vertex = decimate.Vertex;
const TICKS_MAX = ticks_mod.TICKS_MAX;
const DIGITS = ticks_mod.DIGITS;
const digitsOf = ticks_mod.digitsOf;
const niceTicks = ticks_mod.nice;
const decadeTicks = ticks_mod.decades;
const said = ticks_mod.said;
const width = ticks_mod.width;

/// Lanes drawn at most.
pub const LANES_MAX = 8;
/// Lanes drawn when the caller names no signals.
const LANES_DEFAULT = 4;
/// Sweep steps drawn per lane at most.
pub const STEPS_MAX = 16;
/// Significant digits of a y tick that fit beside the lanes.
const DIGITS_MAX = 6;
/// Label height, px.
pub const TEXT_PX = ticks_mod.TEXT_PX;
/// Space left of the lanes (the y tick labels), px.
const MARGIN_L: f32 = 62;
/// Space above the lanes, px.
const MARGIN_T: f32 = 2;
/// Space right of the lanes, px.
const MARGIN_R: f32 = 10;
/// The x axis band under the lanes: its ticks, and under them the cursors' x, px.
const AXIS_H: f32 = 32;
/// Over each lane: its name and its values at the cursors, px.
const HEAD_H: f32 = 15;
/// Gap between lanes, px.
const LANE_GAP: f32 = 3;
/// The least a lane is high with its head, px.
const LANE_MIN_H: f32 = 44;
/// The least dock that draws anything, px.
const MIN_SIZE = [2]f32{ MARGIN_L + MARGIN_R + 40, MARGIN_T + AXIS_H + LANE_MIN_H };

/// The colours of a dock (rgba8): the theme's.
pub const Look = struct {
    background: u32 = 0x14161aff,
    grid: u32 = 0x2a2e35ff,
    frame: u32 = 0x555c66ff,
    text: u32 = 0x9aa4b0ff,
    cursor: u32 = 0xe8e8e8ff,
    /// Lane by lane.
    trace: [LANES_MAX]u32 = wave.trace_colors,
};

/// What a segment is.
pub const Kind = enum(u8) { grid, frame, cursor };
/// One line segment.
const Seg = struct { a: Vertex, b: Vertex, kind: Kind };
/// Vertices `first .. first + n` of `verts` are one polyline in the colour of lane `lane`; a vertex
/// that is not finite is a gap in it.
pub const Line = struct { first: u32, n: u32, lane: u8 };
/// What a label says: `tick` and `axis` are dim, `cursor` a cursor's place, `name` and `readout`
/// take their lane's colour.
pub const Role = enum(u8) { tick, axis, cursor, name, readout };
/// A text at a top-left corner; its bytes are `Dock.text[start..][0..len]`.
pub const Label = struct { at: Vertex, role: Role, lane: u8, start: u32, len: u32 };
/// What a lane shows of its column: the value, or a complex one's dB or phase.
pub const Part = enum(u8) { real, db, phase };
/// One lane: its plot rect `x0 y0 x1 y1`, y range, the plot column drawn and what of it.
const Lane = struct {
    rect: [4]f32,
    lo: f64,
    hi: f64,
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
    /// The x range in view; null: all of it.
    x: ?[2]f64 = null,
    /// A logarithmic x axis; null: over frequency.
    x_log: ?bool = null,
    y_log: bool = false,
    /// Cursors A and B, in the x axis's own units.
    at: [2]?f64 = .{ null, null },
    /// The pointer's x in dock px: a cursor while A and B are nowhere.
    hover: ?f32 = null,
    /// The x range being dragged over, dock px.
    band: ?[2]f32 = null,
    /// The runs the plot's steps are of, in order: a colour each, and their names over the lane.
    runs: []const wave.Run = &.{},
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
        return .init(d.x_range[0], d.x_range[1], d.kind(), d.x_px[0], d.x_px[1]);
    }

    fn kind(d: *const Dock) wave.AxisScale {
        return if (d.x_log) .log else .linear;
    }

    /// The x value under dock px `px`.
    pub fn xAt(d: *const Dock, px: f32) f64 {
        assert(d.ready);
        return d.xScale().value(std.math.clamp(px, d.x_px[0], d.x_px[1]));
    }

    /// The x range after zooming by `factor` about dock px `px`.
    pub fn zoomed(d: *const Dock, px: f32, factor: f64) [2]f64 {
        const z = wave.zoom(d.axis(), d.part(px), factor);
        return .{ z.lo, z.hi };
    }

    /// The x range after moving the plot `px` to the right.
    pub fn moved(d: *const Dock, px: f32) [2]f64 {
        const by: f64 = -px / (d.x_px[1] - d.x_px[0]);
        const z = wave.window(d.axis(), by, 1 + by);
        return .{ z.lo, z.hi };
    }

    fn axis(d: *const Dock) wave.Axis {
        assert(d.ready);
        return .{ .lo = d.x_range[0], .hi = d.x_range[1], .scale = d.kind() };
    }

    fn part(d: *const Dock, px: f32) f64 {
        const f = (px - d.x_px[0]) / (d.x_px[1] - d.x_px[0]);
        return std.math.clamp(f, 0, 1);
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
        if (!d.span(in)) return;
        const picks = picksOf(in);
        if (picks.n == 0) return;
        const room = in.size[1] - MARGIN_T - AXIS_H + LANE_GAP;
        const fit: usize = @intFromFloat(room / (LANE_MIN_H + LANE_GAP));
        const n = @min(picks.n, @max(fit, 1));
        const h = room / @as(f32, @floatFromInt(n)) - LANE_GAP;
        const sx = d.xScale();
        for (picks.at[0..n], 0..) |v, k| {
            const y0 = MARGIN_T + (h + LANE_GAP) * @as(f32, @floatFromInt(k));
            try d.lane(gpa, in, sx, .{ .k = @intCast(k), .pick = v, .y = .{ y0, y0 + h } });
        }
        if (d.lanes.items.len == 0) return; // every signal was non-finite
        try d.xAxis(gpa, sx, in);
        if (n < picks.n) try d.more(gpa, picks.n - n);
        d.ready = true;
    }

    /// The x axis `in` asks for; false when the plot has no span on it.
    fn span(d: *Dock, in: Input) bool {
        const xs = in.plot.col(0);
        const log = in.x_log orelse (in.plot.vars[0].kind == .frequency);
        const positive = if (log) positiveRange(xs) else null;
        d.x_log = positive != null;
        const all = positive orelse range(xs) orelse return false;
        if (xs.len < 2 or all[0] >= all[1]) return false;
        const view = in.x orelse all;
        const a: wave.Axis = .{ .lo = view[0], .hi = view[1], .scale = d.kind() };
        d.x_range = if (a.valid()) view else all;
        d.x_px = .{ MARGIN_L, in.size[0] - MARGIN_R };
        return true;
    }

    /// Signals that found no room, at the dock's foot.
    fn more(d: *Dock, gpa: Allocator, n: usize) Allocator.Error!void {
        var buf: [64]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d} more: make the pane taller", .{n}) catch return;
        const y = d.lanes.items[d.lanes.items.len - 1].rect[3] + 18;
        try d.put(gpa, .{ 4, y }, .axis, 0, s);
    }

    const LaneAt = struct { k: u8, pick: Pick, y: [2]f32 };

    /// Lane `at`: its head, frame, y ticks, the polylines of every step, the cursors.
    fn lane(d: *Dock, gpa: Allocator, in: Input, sx: wave.Scale, at: LaneAt) Allocator.Error!void {
        const p = in.plot;
        const col = at.pick.col;
        assert(col > 0);
        assert(col < p.vars.len);
        const log = in.y_log and at.pick.part == .real;
        const ys = try values(gpa, p, at.pick, steps(p), log);
        defer if (at.pick.part != .real or log) gpa.free(ys);
        const seen = d.inView(p, ys, log) orelse return;
        const a = wave.fitRange(seen[0], seen[1], if (log) .log else .linear, 0.05) orelse return;
        const rect = [4]f32{ d.x_px[0], at.y[0] + HEAD_H, d.x_px[1], at.y[1] };
        try d.lanes.append(gpa, .{
            .rect = rect,
            .lo = a.lo,
            .hi = a.hi,
            .column = col,
            .part = at.pick.part,
        });
        try d.box(gpa, rect);
        const sy = wave.Scale.init(a.lo, a.hi, a.scale, rect[3], rect[1]);
        const base = try d.yTicks(gpa, sy, rect, at.k);
        const own = p.vars[col].name;
        var nb: [160]u8 = undefined;
        const name = switch (at.pick.part) {
            .real => if (log) std.fmt.bufPrint(&nb, "|{s}|", .{own}) catch own else own,
            .db => std.fmt.bufPrint(&nb, "{s} dB", .{own}) catch own,
            .phase => std.fmt.bufPrint(&nb, "{s} deg", .{own}) catch own,
        };
        var said_buf: [160]u8 = undefined;
        const reads = d.readout(&said_buf, in, ys, at, name);
        const end = d.x_px[1] - width(reads);
        try d.head(gpa, in, at, .{ .name = name, .base = base, .end = end - 2 * ticks_mod.CHAR_W });
        try d.put(gpa, .{ end, at.y[0] + 1 }, .readout, at.k, reads);
        const sc: decimate.Scales = .{ .x = sx, .y = sy };
        for (steps(p)) |st| {
            const first: u32 = @intCast(d.verts.items.len);
            const xs = p.col(0)[st.start..st.end];
            try decimate.decimate(gpa, xs, ys[st.start..st.end], sc, &d.verts);
            try d.clip(gpa, first);
            const n: u32 = @intCast(d.verts.items.len - first);
            if (n < 2) continue;
            var color = at.k;
            for (in.runs, 0..) |run, i| if (run.from <= st.start) {
                color = @intCast(i % LANES_MAX);
            };
            try d.lines.append(gpa, .{ .first = first, .n = n, .lane = color });
        }
        for (d.cursors(in)) |c| if (c) |px| {
            const seg: Seg = .{ .a = .{ px, rect[1] }, .b = .{ px, rect[3] }, .kind = .cursor };
            try d.segs.append(gpa, seg);
        };
    }

    const Head = struct { name: []const u8, base: Base, end: f32 };

    /// The words over lane `at`: its name, and as far as there is room up to `end`, what its ticks
    /// count from when that is not 0, and the runs in the colours of their curves.
    fn head(d: *Dock, gpa: Allocator, in: Input, at: LaneAt, of: Head) Allocator.Error!void {
        const base = of.base;
        const y = at.y[0] + 1;
        var x = d.x_px[0];
        const role: Role = if (in.runs.len > 0) .axis else .name;
        try d.put(gpa, .{ x, y }, role, at.k, of.name);
        x += width(of.name);
        if (base.digits > 0) {
            var buf: [wave.si_max + 8]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            said(&w, " from ", base.value, base.digits, unitOf(in.plot, at.pick));
            if (x + width(w.buffered()) > of.end) return;
            try d.put(gpa, .{ x, y }, role, at.k, w.buffered());
            x += width(w.buffered());
        }
        for (in.runs, 0..) |run, i| {
            x += 2 * ticks_mod.CHAR_W;
            if (x + width(run.name) > of.end) return;
            try d.put(gpa, .{ x, y }, .name, @intCast(i % LANES_MAX), run.name);
            x += width(run.name);
        }
    }

    /// The range of `ys` over the x in view: the samples there, and the curve where it enters and
    /// leaves (all there is between two samples far apart).
    fn inView(d: *const Dock, p: *const wave.RawPlot, ys: []const f64, log: bool) ?[2]f64 {
        const xs = p.col(0);
        const lo, const hi = d.x_range;
        const m = wave.extent(xs, ys, steps(p), lo, hi);
        var out = [2]f64{ m.min, m.max };
        for (steps(p)) |st| for ([_]f64{ lo, hi }) |x| {
            const y = wave.interpolate(xs[st.start..st.end], ys[st.start..st.end], x);
            if (y) |v| out = .{ @min(out[0], v), @max(out[1], v) };
        };
        if (log and out[0] <= 0) out[0] = (positiveRange(ys) orelse return null)[0];
        return if (out[0] <= out[1]) out else null;
    }

    /// Cuts the polyline from vertex `first` on at the plot's left and right edge: decimation
    /// keeps the sample beyond each, so the curve reaches it.
    fn clip(d: *Dock, gpa: Allocator, first: u32) Allocator.Error!void {
        const x0, const x1 = d.x_px;
        const inside = for (d.verts.items[first..]) |v| {
            if (v[0] < x0 or v[0] > x1) break false;
        } else true;
        if (inside) return;
        const src = try gpa.dupe(Vertex, d.verts.items[first..]);
        defer gpa.free(src);
        d.verts.shrinkRetainingCapacity(first);
        const gap: Vertex = @splat(std.math.nan(f32));
        try d.verts.ensureUnusedCapacity(gpa, 3 * src.len);
        for (src[0 .. src.len - 1], src[1..]) |a, b| {
            if (@max(a[0], b[0]) < x0 or @min(a[0], b[0]) > x1) continue;
            var ends = [2]Vertex{ a, b };
            for (&ends) |*v| {
                const x = std.math.clamp(v[0], x0, x1);
                if (x == v[0]) continue;
                v.* = .{ x, a[1] + (b[1] - a[1]) * (x - a[0]) / (b[0] - a[0]) };
            }
            const n = d.verts.items.len;
            const joins = n > first and std.meta.eql(d.verts.items[n - 1], ends[0]);
            if (!joins and n > first) d.verts.appendAssumeCapacity(gap);
            if (!joins) d.verts.appendAssumeCapacity(ends[0]);
            d.verts.appendAssumeCapacity(ends[1]);
        }
    }

    /// The value the labels of a lane count from, which takes `digits` to tell; 0 digits: 0.
    const Base = struct { value: f64 = 0, digits: usize = 0 };

    /// Grid lines and right-aligned labels at the nice values of lane rect `r`. The labels of a
    /// nearly constant curve would all read the same, or not fit: they count from the lowest one.
    fn yTicks(d: *Dock, gpa: Allocator, sy: wave.Scale, r: [4]f32, k: u8) Allocator.Error!Base {
        var ticks: [TICKS_MAX]f64 = undefined;
        const lo, const hi = .{ sy.value(r[3]), sy.value(r[1]) };
        const want: usize = @max(3, @as(usize, @intFromFloat((r[3] - r[1]) / 24)));
        const decades = sy.scale == .log and hi >= lo * 100;
        const all = if (decades) decadeTicks(lo, hi, &ticks) else niceTicks(lo, hi, want, &ticks);
        const digits = digitsOf(all);
        const base: Base = if (digits > DIGITS_MAX) .{ .value = all[0], .digits = digits } else .{};
        var last = r[3] + TEXT_PX;
        for (all) |t| {
            const y = sy.px(t);
            if (y <= r[1] or y >= r[3]) continue;
            try d.segs.append(gpa, .{ .a = .{ r[0], y }, .b = .{ r[2], y }, .kind = .grid });
            if (last - y < TEXT_PX) continue; // its label would lie on the one below
            last = y;
            var buf: [wave.si_max]u8 = undefined;
            const s = wave.formatSi(&buf, t - base.value, @min(digits, DIGITS_MAX));
            try d.put(gpa, .{ r[0] - 4 - width(s), y - TEXT_PX / 2 }, .tick, k, s);
        }
        return base;
    }

    /// Where the cursors stand, dock px: A and B, or the pointer.
    fn cursors(d: *const Dock, in: Input) [2]?f32 {
        const sx = d.xScale();
        var out: [2]?f32 = .{ null, null };
        for (in.at, &out) |at, *o| if (at) |x| {
            const px = sx.px(x);
            if (px >= d.x_px[0] and px <= d.x_px[1]) o.* = px;
        };
        const none = in.at[0] == null and in.at[1] == null;
        if (none) if (in.hover) |px| if (px >= d.x_px[0] and px <= d.x_px[1]) {
            out[0] = px;
        };
        return out;
    }

    /// The value of lane `at` at each cursor, for its head: `A 312mV B 45mV  B-A -267mV` (without
    /// the difference where it has no room beside `name`), or that under the pointer; "" none.
    fn readout(
        d: *const Dock,
        buf: *[160]u8,
        in: Input,
        ys: []const f64,
        at: LaneAt,
        name: []const u8,
    ) []const u8 {
        const unit = unitOf(in.plot, at.pick);
        const xs = in.plot.col(0);
        const st = in.plot.steps[0];
        var v: [2]?f64 = .{ null, null };
        for (in.at, &v) |x, *o| if (x) |t| {
            o.* = wave.interpolate(xs[st.start..st.end], ys[st.start..st.end], t);
        };
        var w: std.Io.Writer = .fixed(buf);
        if (in.at[0] == null and in.at[1] == null) {
            const px = d.cursors(in)[0] orelse return "";
            const x = d.xScale().value(px);
            const y = wave.interpolate(xs[st.start..st.end], ys[st.start..st.end], x) orelse
                return "";
            said(&w, "", y, DIGITS, unit);
        }
        for (v, [2][]const u8{ "A ", "B " }) |x, of| if (x) |y| said(&w, of, y, DIGITS, unit);
        const two = w.end;
        if (v[0]) |a| if (v[1]) |b| said(&w, "B-A ", b - a, DIGITS, unit);
        const room = d.x_px[1] - d.x_px[0] - width(name) - 2 * ticks_mod.CHAR_W;
        return if (width(w.buffered()) <= room) w.buffered() else w.buffered()[0..two];
    }

    /// The x ticks, grid lines through every lane, the axis's name and the cursors' x under them.
    fn xAxis(d: *Dock, gpa: Allocator, sx: wave.Scale, in: Input) Allocator.Error!void {
        assert(d.lanes.items.len > 0);
        const bottom = d.lanes.items[d.lanes.items.len - 1].rect[3];
        const x0 = in.plot.vars[0];
        var ticks: [TICKS_MAX]f64 = undefined;
        const want: usize = @max(4, @as(usize, @intFromFloat((d.x_px[1] - d.x_px[0]) / 90)));
        const xticks = if (d.x_log and d.x_range[1] >= d.x_range[0] * 10)
            decadeTicks(d.x_range[0], d.x_range[1], &ticks)
        else
            niceTicks(d.x_range[0], d.x_range[1], want, &ticks);
        const digits = digitsOf(xticks);
        // The axis's name where two numbers fit beside it: they are worth more.
        const named = d.x_px[1] - d.x_px[0] >= width(x0.name) + 180;
        const name_w = if (named) width(x0.name) else -6;
        var last: f32 = 0; // where the label before ends
        for (xticks) |t| {
            const x = sx.px(t);
            if (x <= d.x_px[0] or x >= d.x_px[1]) continue;
            for (d.lanes.items) |l| {
                const seg: Seg = .{ .a = .{ x, l.rect[1] }, .b = .{ x, l.rect[3] }, .kind = .grid };
                try d.segs.append(gpa, seg);
            }
            var buf: [wave.si_max + 8]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            said(&w, "", t, digits, x0.kind.unit());
            const s = w.buffered();
            const at = x - width(s) / 2;
            if (at < last or at + width(s) > d.x_px[1] - name_w - 6) continue; // the axis's name
            last = at + width(s) + 6;
            try d.put(gpa, .{ at, bottom + 3 }, .tick, 0, s);
        }
        if (named) try d.put(gpa, .{ d.x_px[1] - name_w, bottom + 3 }, .axis, 0, x0.name);
        const free = in.at[0] == null and in.at[1] == null;
        var from: f32 = 0;
        for (d.cursors(in), [2][]const u8{ if (free) "" else "A ", "B " }) |c, name| {
            const px = c orelse continue;
            var buf: [wave.si_max + 8]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            said(&w, name, sx.value(px), DIGITS, x0.kind.unit());
            const s = w.buffered();
            const at = std.math.clamp(px - width(s) / 2, from, @max(in.size[0] - width(s), from));
            try d.put(gpa, .{ at, bottom + 17 }, .cursor, 0, s);
            from = at + width(s) + 8;
        }
        if (in.band) |b| for (b) |px| {
            const x = std.math.clamp(px, d.x_px[0], d.x_px[1]);
            for (d.lanes.items) |l| {
                const a: Vertex = .{ x, l.rect[1] };
                try d.segs.append(gpa, .{ .a = a, .b = .{ x, l.rect[3] }, .kind = .cursor });
            }
        };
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

/// The unit of what `pick` shows.
fn unitOf(p: *const wave.RawPlot, pick: Pick) []const u8 {
    return switch (pick.part) {
        .real => p.vars[pick.col].kind.unit(),
        .db => "dB",
        .phase => "deg",
    };
}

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

/// The samples of `pick`: the column itself, or (allocated, the caller frees) its magnitude when
/// `size`, a complex one's in dB or its phase in degrees, unwrapped within each step.
fn values(
    gpa: Allocator,
    p: *const wave.RawPlot,
    pick: Pick,
    steps: []const wave.Step,
    size: bool,
) Allocator.Error![]const f64 {
    if (pick.part == .real) {
        if (!size) return p.col(pick.col);
        const out = try gpa.dupe(f64, p.col(pick.col));
        for (out) |*x| x.* = @abs(x.*);
        return out;
    }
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
        micro = micro or std.mem.eql(u8, d.str(l), "500\u{b5}s");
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
    const in: Input = .{ .plot = &plot, .shown = &.{2}, .size = .{ 600, 200 }, .hover = mid };
    try d.build(t.allocator, in);
    try t.expectEqual(@as(usize, 1), d.lanes.items.len);
    try t.expectEqual(@as(u32, 2), d.lanes.items[0].column);
    var read: ?[]const u8 = null;
    for (d.labels.items) |l| if (l.role == .readout) {
        read = d.str(l);
    };
    try t.expectEqualStrings("2V", read.?); // v(b) is 2 at the middle of the x range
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
    var found = false; // 10 Hz, 100 Hz, ... labelled in SI
    for (d.labels.items) |l| found = found or std.mem.eql(u8, d.str(l), "1kHz");
    try t.expect(found);
    var names: usize = 0;
    for (d.labels.items) |l| {
        if (l.role == .name) names += 1;
    }
    try t.expectEqual(@as(usize, 2), names);
}

test "phase is unwrapped" {
    var deg = [_]f64{ 170, -175, -160 };
    unwrap(&deg);
    try std.testing.expectEqual(@as(f64, 185), deg[1]);
    try std.testing.expectEqual(@as(f64, 200), deg[2]);
}

fn has(d: *const Dock, role: Role, text: []const u8) bool {
    for (d.labels.items) |l| if (l.role == role and std.mem.eql(u8, d.str(l), text)) return true;
    return false;
}

test "ticks of a nearly constant curve differ: more digits, else counted from the lowest" {
    const t = std.testing;
    var diag: wave.Diag = .init(t.allocator);
    const vars = [_]wave.Variable{
        .{ .name = "v-sweep", .kind = .voltage }, .{ .name = "v(ib)", .kind = .voltage },
    };
    var d: Dock = .{};
    defer d.deinit(t.allocator);
    for ([_]f64{ 1e-4, 1e-8 }, 0..) |rise, i| {
        const re = try t.allocator.dupe(f64, &.{ 0, 1, 0.366, 0.366 + rise });
        var plot = try wave.RawPlot.fromColumns(t.allocator, "DC", &vars, re, &.{}, &diag);
        defer plot.deinit(t.allocator);
        try d.build(t.allocator, .{ .plot = &plot, .shown = &.{}, .size = .{ 600, 200 } });
        for (d.labels.items, 0..) |x, k| for (d.labels.items[0..k]) |y| {
            const same = x.role == .tick and y.role == .tick and x.at[0] < 62 and y.at[0] < 62;
            try t.expect(!same or !std.mem.eql(u8, d.str(x), d.str(y)));
        };
        try t.expect(has(&d, .tick, if (i == 0) "366.02m" else "2n"));
        try t.expectEqual(i == 1, has(&d, .name, " from 366mV"));
    }
}

test "the curves of several runs have a colour each and their names over the lane" {
    const t = std.testing;
    var plot = try fixture(t.allocator);
    defer plot.deinit(t.allocator);
    var d: Dock = .{};
    defer d.deinit(t.allocator);
    const steps = [_]wave.Step{ .{ .start = 0, .end = 1 }, .{ .start = 1, .end = 3 } };
    var two = plot;
    two.steps = &steps;
    const runs = [_]wave.Run{ .{ .name = "ff", .from = 0 }, .{ .name = "tt", .from = 1 } };
    const in: Input = .{ .plot = &two, .shown = &.{2}, .size = .{ 600, 200 }, .runs = &runs };
    try d.build(t.allocator, in);
    try t.expectEqual(@as(usize, 1), d.lines.items.len); // one point is no curve
    try t.expectEqual(@as(u8, 1), d.lines.items[0].lane);
    try t.expect(has(&d, .axis, "v(b)") and has(&d, .name, "ff") and has(&d, .name, "tt"));
}

test "a zoomed dock fits its lanes to what is in view and cuts the curves at its edges" {
    const t = std.testing;
    var plot = try fixture(t.allocator);
    defer plot.deinit(t.allocator);
    var d: Dock = .{};
    defer d.deinit(t.allocator);
    var in: Input = .{ .plot = &plot, .shown = &.{1}, .size = .{ 600, 200 } };
    in.x = .{ 0.2e-3, 0.8e-3 };
    try d.build(t.allocator, in);
    try t.expect(d.ready);
    // Between two samples: v(a) goes 0.1 to 0.4 there, 5% either side.
    try t.expectApproxEqAbs(@as(f64, 0.085), d.lanes.items[0].lo, 1e-9);
    try t.expectApproxEqAbs(@as(f64, 0.415), d.lanes.items[0].hi, 1e-9);
    for (d.verts.items) |v| try t.expect(v[0] >= d.x_px[0] and v[0] <= d.x_px[1]);
    try t.expectApproxEqAbs(@as(f64, 0.5e-3), d.xAt((d.x_px[0] + d.x_px[1]) / 2), 1e-9);
    const half = d.zoomed(d.x_px[0], 0.5);
    try t.expectApproxEqAbs(@as(f64, 0.2e-3), half[0], 1e-9);
    try t.expectApproxEqAbs(@as(f64, 0.5e-3), half[1], 1e-9);
    // Two cursors: each value and the difference, and their places under the axis.
    in.at = .{ 0.4e-3, 0.6e-3 };
    try d.build(t.allocator, in);
    var values_said = false;
    var places: usize = 0;
    for (d.labels.items) |l| {
        values_said = values_said or
            std.mem.eql(u8, d.str(l), "A 200mV  B 300mV  B-A 100mV");
        places += @intFromBool(l.role == .cursor);
    }
    try t.expect(values_said);
    try t.expectEqual(2, places);
}

test "a logarithmic y axis shows the magnitude of a negative current" {
    const t = std.testing;
    const a = t.allocator;
    const re = try a.dupe(f64, &.{ 0, 1, 2, 3, -1e-9, -1e-7, -1e-5, -1e-3 });
    var diag: wave.Diag = .init(a);
    const vars = [_]wave.Variable{
        .{ .name = "v-sweep", .kind = .voltage }, .{ .name = "i(vd)", .kind = .current },
    };
    var plot = try wave.RawPlot.fromColumns(a, "DC", &vars, re, try a.alloc(f64, 0), &diag);
    defer plot.deinit(a);
    var d: Dock = .{};
    defer d.deinit(a);
    try d.build(a, .{ .plot = &plot, .shown = &.{}, .size = .{ 600, 200 }, .y_log = true });
    try t.expect(d.ready and d.lanes.items[0].lo > 0);
    var named = false;
    for (d.labels.items) |l| named = named or std.mem.eql(u8, d.str(l), "|i(vd)|");
    try t.expect(named);
}
