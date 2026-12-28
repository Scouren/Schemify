//! The viewer tables' writer: one `Request` in, the tables changed (or, refused, unchanged) and an
//! `Outcome` out. The only Zig error is `OutOfMemory`; every bad field is a `Refusal` row. Messages
//! and value texts live in the caller's `arena`; evaluated columns are owned by the tables (`gpa`).

const std = @import("std");
const assert = std.debug.assert;
const axis = @import("axis.zig");
const pane = @import("pane.zig");
const trace = @import("trace.zig");
const autoscale = @import("autoscale.zig");
const request = @import("request.zig");
const Waves = @import("waves.zig").Waves;

const Allocator = std.mem.Allocator;
const Axis = axis.Axis;
const Request = request.Request;
const Outcome = request.Outcome;
const done: Outcome = .{ .applied = .done };

/// Applies one request. The epoch moves on every call, a refused one too: a spurious cache
/// miss is harmless, a missed bump after a partial write would draw stale data.
pub fn apply(w: *Waves, gpa: Allocator, arena: Allocator, r: Request) !Outcome {
    const before = w.epoch;
    w.epoch +%= 1;
    assert(w.epoch != before);
    const out = try dispatch(w, gpa, arena, r);
    w.check();
    if (out == .applied and out.applied == .trace) assert(out.applied.trace + 1 == w.traces.len);
    return out;
}

fn dispatch(w: *Waves, gpa: Allocator, arena: Allocator, r: Request) !Outcome {
    assert(w.traces.len <= pane.max_traces);
    assert(w.panes.len >= 1);
    switch (r) {
        .add_trace => |a| return addTrace(w, gpa, arena, a.src, a.dataset, a.pane),
        .remove_trace => |t| {
            if (t >= w.traces.len) return refuse(.{ .no_trace = t });
            const p = w.traces.pane[t];
            var keep: [pane.max_traces]bool = @splat(true);
            keep[t] = false;
            w.traces.retain(gpa, keep[0..w.traces.len]);
            _ = autoscale.y(w, p);
        },
        .move_trace => |m| return moveTrace(w, gpa, arena, m.trace, m.pane),
        .set_style => |s| {
            if (s.trace >= w.traces.len) return refuse(.{ .no_trace = s.trace });
            w.traces.style[s.trace] = s.style;
        },
        .set_color => |s| {
            if (s.trace >= w.traces.len) return refuse(.{ .no_trace = s.trace });
            w.traces.color[s.trace] = s.color;
        },
        .add_pane => {
            if (w.panes.len >= pane.max_panes) return refuse(.{ .full = "panes" });
            w.panes.push(w.x);
        },
        .remove_pane => |p| {
            if (p >= w.panes.len) return refuse(.{ .no_pane = p });
            if (w.panes.len > 1) removePane(w, gpa, p);
        },
        .set_pane => |s| return setPane(w, gpa, arena, s.pane, s.props),
        .log_x => |l| return logX(w, l.pane, l.on),
        .log_y => |l| return logY(w, l.pane, l.on),
        .autoscale => {
            _ = autoscale.x(w);
            for (0..w.panes.len) |p| {
                if (w.panes.props[p].ownX()) _ = autoscale.ownX(w, p);
            }
            autoscale.everyY(w);
        },
        .autoscale_y => |p| {
            if (p >= w.panes.len) return refuse(.{ .no_pane = p });
            _ = autoscale.y(w, p);
        },
        .cursor => |c| w.cursors[@backingInt(c.which)] = finiteOrNan(c.at),
        .hcursor => |c| {
            if (c.pane >= w.panes.len) return refuse(.{ .no_pane = c.pane });
            w.panes.hcursors[c.pane][@backingInt(c.which)] = finiteOrNan(c.at);
        },
        .swap_cursors => std.mem.swap(f64, &w.cursors[0], &w.cursors[1]),
        else => return axisRequest(w, r),
    }
    return done;
}

/// Zoom, pan, box and typed-range requests: one axis moved.
fn axisRequest(w: *Waves, r: Request) Outcome {
    const p: u8 = switch (r) {
        .zoom_x, .zoom_y => |z| z.pane,
        .pan_x, .pan_y => |z| z.pane,
        .box_x, .box_y => |z| z.pane,
        .set_x, .set_y => |z| z.pane,
        else => unreachable, // dispatch handles every other request
    };
    if (p >= w.panes.len) return refuse(.{ .no_pane = p });
    const ax = shownX(w, p);
    const ay = &w.panes.y[p];
    switch (r) {
        .zoom_x => |z| ax.* = axis.zoom(ax.*, z.at, z.factor),
        .zoom_y => |z| ay.* = axis.zoom(ay.*, z.at, z.factor),
        .pan_x => |z| ax.* = axis.window(ax.*, z.by, 1 + z.by),
        .pan_y => |z| ay.* = axis.window(ay.*, z.by, 1 + z.by),
        .box_x => |b| ax.* = axis.window(ax.*, @min(b.from, b.to), @max(b.from, b.to)),
        .box_y => |b| ay.* = axis.window(ay.*, @min(b.from, b.to), @max(b.from, b.to)),
        .set_x => |s| ax.* = typedAxis(s.lo, s.hi, ax.scale) orelse return refuse(
            .{ .range = .{ s.lo, s.hi } },
        ),
        .set_y => |s| ay.* = typedAxis(s.lo, s.hi, ay.scale) orelse return refuse(
            .{ .range = .{ s.lo, s.hi } },
        ),
        else => unreachable, // matched above
    }
    assert(ax.valid());
    assert(ay.valid());
    return done;
}

fn refuse(r: request.Refusal) Outcome {
    assert(r != .expr or r.expr.msg.len > 0);
    assert(@backingInt(std.meta.activeTag(r)) <= 9);
    return .{ .refused = r };
}

fn finiteOrNan(v: f64) f64 {
    assert(!std.math.isNan(v) or !std.math.isFinite(v));
    const r = if (std.math.isFinite(v)) v else std.math.nan(f64);
    assert(std.math.isNan(r) or r == v);
    return r;
}

/// The x axis pane `p` shows, for writing.
fn shownX(w: *Waves, p: usize) *Axis {
    assert(p < w.panes.len);
    const a = if (w.panes.props[p].ownX()) &w.panes.x[p] else &w.x;
    assert(a.valid());
    return a;
}

/// The axis a typed range names, keeping `scale`; null when not valid.
fn typedAxis(lo: f64, hi: f64, scale: axis.AxisScale) ?Axis {
    assert(@backingInt(scale) <= 1);
    const a: Axis = .{ .lo = lo, .hi = hi, .scale = scale };
    if (!a.valid()) return null;
    assert(a.lo < a.hi);
    return a;
}

fn removePane(w: *Waves, gpa: Allocator, p: u8) void {
    assert(w.panes.len > 1);
    var keep: [pane.max_traces]bool = @splat(true);
    for (0..w.traces.len) |i| keep[i] = w.traces.pane[i] != p;
    w.traces.retain(gpa, keep[0..w.traces.len]);
    for (w.traces.pane[0..w.traces.len]) |*tp| tp.* -= @intFromBool(tp.* > p);
    w.panes.remove(p);
    assert(w.panes.len >= 1);
}

fn addTrace(w: *Waves, gpa: Allocator, arena: Allocator, src: []const u8, ds: u8, p: u8) !Outcome {
    if (w.traces.len >= pane.max_traces) return refuse(.{ .full = "traces" });
    if (p >= w.panes.len) return refuse(.{ .no_pane = p });
    if (ds >= w.datasets.len) return refuse(.{ .no_dataset = ds });
    var e = switch (try trace.evaluate(
        gpa,
        arena,
        &w.datasets[ds],
        src,
        w.panes.props[p].threshold,
    )) {
        .value => |v| return .{ .applied = .{ .value = v } },
        .refused => |rf| return refuse(rf),
        .trace => |e| e,
    };
    errdefer e.deinit(gpa);
    const to = admit(w, p, e.axis != null) orelse {
        e.deinit(gpa);
        return refuse(.{ .full = "panes" });
    };
    assert(e.axis == null or w.panes.props[to].ownX());
    const own = w.panes.props[to].ownX();
    // The first trace on the axis it lands on fits that axis.
    var first = true;
    for (0..w.traces.len) |i| {
        const tp = w.traces.pane[i];
        if (if (own) tp == to else !w.panes.props[tp].ownX()) first = false;
    }
    try w.traces.push(gpa, .{ .src = src, .dataset = ds, .pane = to, .color = freeColor(w) }, e);
    const row: u8 = w.traces.len - 1;
    assert(w.traces.pane[row] == to);
    if (first and own) {
        _ = autoscale.ownX(w, to);
    } else if (first) {
        _ = autoscale.x(w);
    }
    _ = autoscale.y(w, to);
    return .{ .applied = .{ .trace = row } };
}

/// The first trace colour no trace uses, else the next in turn.
fn freeColor(w: *const Waves) u32 {
    assert(w.traces.len < pane.max_traces);
    const used = w.traces.color[0..w.traces.len];
    for (pane.trace_colors) |c| {
        if (std.mem.indexOfScalar(u32, used, c) == null) return c;
    }
    assert(used.len >= pane.trace_colors.len);
    return pane.trace_colors[used.len % pane.trace_colors.len];
}

/// The pane a new trace lands in: `p` itself, unless the trace is on its own axis and `p` shows the
/// shared one; then `p` unlocks when empty, else a new unlocked pane is appended. Null when that
/// would pass `max_panes`.
fn admit(w: *Waves, p: u8, own_axis: bool) ?u8 {
    if (!own_axis or w.panes.props[p].ownX()) return p;
    if (std.mem.indexOfScalar(u8, w.traces.pane[0..w.traces.len], p) == null) {
        w.panes.props[p].locked = false;
        w.panes.x[p] = w.x;
        assert(w.panes.props[p].ownX());
        return p;
    }
    if (w.panes.len >= pane.max_panes) return null;
    w.panes.push(w.x);
    const k = w.panes.len - 1;
    w.panes.props[k].locked = false;
    assert(w.panes.props[k].ownX());
    return k;
}

/// Moves a trace to pane `p`, re-evaluating a bus at the new pane's threshold, and refits
/// both panes' y (and the new pane's own x when the trace is its first).
fn moveTrace(w: *Waves, gpa: Allocator, arena: Allocator, t: u8, p: u8) !Outcome {
    if (t >= w.traces.len) return refuse(.{ .no_trace = t });
    if (p >= w.panes.len) return refuse(.{ .no_pane = p });
    if (w.hasOwnAxis(t) and !w.panes.props[p].ownX()) return refuse(.own_axis);
    const from = w.traces.pane[t];
    const threshold = w.panes.props[p].threshold;
    if (w.busBits(t) > 0 and threshold != w.panes.props[from].threshold) {
        const ds = &w.datasets[w.traces.dataset[t]];
        switch (try trace.busValues(gpa, arena, ds, w.traces.src[t], threshold)) {
            .refused => |rf| return refuse(rf),
            .values => |v| replaceBus(w, gpa, t, v),
        }
    }
    const was_empty = std.mem.indexOfScalar(u8, w.traces.pane[0..w.traces.len], p) == null;
    w.traces.pane[t] = p;
    if (was_empty and w.panes.props[p].ownX()) _ = autoscale.ownX(w, p);
    _ = autoscale.y(w, from);
    _ = autoscale.y(w, p);
    assert(w.traces.pane[t] == p);
    assert(!w.hasOwnAxis(t) or w.panes.props[p].ownX());
    return done;
}

/// Trace `t`'s evaluation replaced by the bus values `v` (taken), keeping its width.
fn replaceBus(w: *Waves, gpa: Allocator, t: usize, v: []f64) void {
    assert(t < w.traces.len);
    const bits = w.traces.eval[t].bits;
    w.traces.eval[t].deinit(gpa);
    w.traces.eval[t] = .{ .y = .{ .owned = v }, .axis = null, .complex = false, .bits = bits };
}

/// `set_pane`: buses of the pane are re-evaluated when the threshold changes (all or
/// nothing), and the pane is refitted when its mode or shown step changes.
fn setPane(w: *Waves, gpa: Allocator, arena: Allocator, p: u8, props: pane.PaneProps) !Outcome {
    if (p >= w.panes.len) return refuse(.{ .no_pane = p });
    if (!props.valid()) return refuse(.props);
    const n = w.traces.len;
    if (!props.ownX()) {
        for (0..n) |i| {
            if (w.traces.pane[i] == p and w.hasOwnAxis(i)) return refuse(.own_axis);
        }
    }
    const old = w.panes.props[p];
    // Evaluate first, commit after: a refused request changes nothing.
    var buses: [pane.max_traces]?[]f64 = @splat(null);
    defer for (buses[0..n]) |b| if (b) |v| gpa.free(v);
    if (props.threshold != old.threshold) {
        for (0..n) |i| {
            if (w.traces.pane[i] != p or w.busBits(i) == 0) continue;
            const ds = &w.datasets[w.traces.dataset[i]];
            switch (try trace.busValues(gpa, arena, ds, w.traces.src[i], props.threshold)) {
                .refused => |rf| return refuse(rf),
                .values => |v| buses[i] = v,
            }
        }
    }
    for (buses[0..n], 0..) |*b, i| {
        const v = b.* orelse continue;
        replaceBus(w, gpa, i, v);
        b.* = null;
    }
    if (props.ownX() and !old.ownX()) w.panes.x[p] = w.x;
    w.panes.props[p] = props;
    if (props.mode != old.mode or !std.meta.eql(props.step, old.step)) {
        if (props.ownX()) _ = autoscale.ownX(w, p);
        _ = autoscale.y(w, p);
    }
    assert(w.panes.props[p].eql(props));
    assert(w.xOf(p).valid());
    return done;
}

/// Switches the x axis pane `p` shows to log or linear, refitting it when its range does
/// not suit the new scale; refused when no data does.
fn logX(w: *Waves, p: u8, on: bool) Outcome {
    assert(w.panes.len >= 1);
    if (p >= w.panes.len) return refuse(.{ .no_pane = p });
    const scale: axis.AxisScale = if (on) .log else .linear;
    if (w.panes.props[p].ownX()) {
        if (scale != w.panes.x[p].scale) {
            const keep = w.panes.x[p];
            w.panes.x[p].scale = scale;
            if (!w.panes.x[p].valid() and !autoscale.ownX(w, p)) {
                w.panes.x[p] = keep;
                return refuse(.not_positive);
            }
            _ = autoscale.y(w, p);
        }
    } else if (scale != w.x.scale) {
        const keep = w.x;
        w.x.scale = scale;
        if (!w.x.valid() and !autoscale.x(w)) {
            w.x = keep;
            return refuse(.not_positive);
        }
        autoscale.everyY(w);
    }
    assert(w.xOf(p).scale == scale);
    return done;
}

fn logY(w: *Waves, p: u8, on: bool) Outcome {
    assert(w.panes.len >= 1);
    if (p >= w.panes.len) return refuse(.{ .no_pane = p });
    const scale: axis.AxisScale = if (on) .log else .linear;
    if (scale != w.panes.y[p].scale) {
        const keep = w.panes.y[p];
        w.panes.y[p].scale = scale;
        if (!autoscale.y(w, p) and !w.panes.y[p].valid()) {
            w.panes.y[p] = keep;
            return refuse(.not_positive);
        }
    }
    assert(w.panes.y[p].valid());
    return done;
}
