//! Readouts against a reference interpolator, buses against their bits, own x axes (fft, per-step
//! results, unlocked panes), histogram mode, dataset tracking, cursors, colours, and reloading new
//! data.
// tidy: allow-file(allocation-in-loop) test data generation, sized per case

const std = @import("std");
const wave = @import("../wave.zig");
const u = @import("util.zig");

const testing = std.testing;
const gpa = u.gpa;
const nan = std.math.nan(f64);

/// The reference readout: a linear scan for the first sample equal to `x`, else the segment
/// strictly around it, interpolated.
fn reference(xs: []const f64, ys: []const f64, x: f64) ?f64 {
    if (xs.len == 0 or x < xs[0] or x > xs[xs.len - 1]) return null;
    for (0..xs.len) |k| {
        if (xs[k] == x) return ys[k];
        if (k + 1 < xs.len and xs[k] < x and x < xs[k + 1]) {
            return ys[k] + (ys[k + 1] - ys[k]) * (x - xs[k]) / (xs[k + 1] - xs[k]);
        }
    }
    return null;
}

test "readouts equal the reference interpolator (256 cases)" {
    var r: u.Rng = .{ .s = 0xabc1 };
    for (0..256) |_| {
        var x: std.ArrayList(f64) = .empty;
        defer x.deinit(gpa);
        var y: std.ArrayList(f64) = .empty;
        defer y.deinit(gpa);
        for (0..1 + r.below(3)) |_| {
            var t: f64 = 0;
            for (0..2 + r.below(28)) |k| {
                const dx: f64 = @floatFromInt(r.below(4));
                if (k == 1) t += 1 + dx else if (k > 1) t += dx * 0.5;
                try x.append(gpa, t);
                try y.append(gpa, @as(f64, @floatFromInt(r.int(-50, 50))) * 0.1);
            }
        }
        const q = r.float(-1, 60);
        var v: u.View = .init(try u.one(try u.dataset(x.items, &.{.{ "v(y)", y.items }})));
        defer v.deinit();
        _ = try v.ok(.{ .add_trace = .{ .src = "v(y)", .dataset = 0, .pane = 0 } });
        const c = v.w.xy(0);
        const steps = v.w.steps(0);
        var first: ?f64 = null;
        for (steps, 0..) |s, k| {
            const want = reference(c.x[s.start..s.end], c.y[s.start..s.end], q);
            try testing.expectEqual(want, v.w.valueAtStep(0, k, q));
            if (first == null) first = want;
        }
        try testing.expectEqual(first, v.w.valueAt(0, q));
        const last = steps.len - 1;
        var props = v.w.panes.props[0];
        props.step = @intCast(last);
        _ = try v.ok(.{ .set_pane = .{ .pane = 0, .props = props } });
        try testing.expectEqual(
            wave.StepRange{ .start = last, .end = last + 1 },
            v.w.shownSteps(0),
        );
        try testing.expectEqual(v.w.valueAtStep(0, last, q), v.w.valueAt(0, q));
    }
}

test "a bus is its thresholded bits (256 cases)" {
    var r: u.Rng = .{ .s = 0xabc2 };
    var names: [5][8]u8 = undefined;
    for (0..256) |_| {
        const nb = 1 + r.below(5);
        var bits: [5][12]f64 = undefined;
        var cols: [5]u.Col = undefined;
        var src: std.ArrayList(u8) = .empty;
        defer src.deinit(gpa);
        try src.append(gpa, '{');
        for (0..nb) |k| {
            for (&bits[k]) |*b| b.* = @floatFromInt(r.int(-8, 8));
            const n = try std.fmt.bufPrint(&names[k], "v(b{d})", .{k});
            cols[k] = .{ n, &bits[k] };
            if (k > 0) try src.appendSlice(gpa, ", ");
            try src.appendSlice(gpa, n);
        }
        try src.append(gpa, '}');
        var x: [12]f64 = undefined;
        for (&x, 0..) |*a, i| a.* = @floatFromInt(i);
        var v: u.View = .init(try u.one(try u.dataset(&x, cols[0..nb])));
        defer v.deinit();
        const t = @as(f64, @floatFromInt(r.int(-8, 8))) + 0.5;
        var props = v.w.panes.props[0];
        props.threshold = t;
        _ = try v.ok(.{ .set_pane = .{ .pane = 0, .props = props } });
        try testing.expectEqual(
            @as(u8, 0),
            (try v.ok(.{ .add_trace = .{ .src = src.items, .dataset = 0, .pane = 0 } })).trace,
        );
        try testing.expectEqual(@as(u8, @intCast(nb)), v.w.busBits(0));
        for (0..12) |k| {
            const want = busWord(bits[0..nb], t, k);
            try testing.expectEqual(@as(f64, @floatFromInt(want)), v.w.xy(0).y[k]);
            try testing.expectEqual(@as(?u32, want), v.w.logicAt(0, x[k]));
        }
        props.threshold = t - 1;
        _ = try v.ok(.{ .set_pane = .{ .pane = 0, .props = props } });
        for (0..12) |k| try testing.expectEqual(
            @as(f64, @floatFromInt(busWord(bits[0..nb], t - 1, k))),
            v.w.xy(0).y[k],
        );
    }
}

fn busWord(bits: []const [12]f64, t: f64, k: usize) u32 {
    var acc: u32 = 0;
    for (bits) |b| acc = (acc << 1) | @intFromBool(b[k] >= t);
    return acc;
}

test "bus values hold between samples and follow their pane" {
    const x = [_]f64{ 0, 1, 2 };
    var v: u.View = .init(
        try u.one(try u.dataset(&x, &.{ .{ "v(a)", &.{ 0, 1, 1 } }, .{ "v(b)", &.{ 1, 0, 1 } } })),
    );
    defer v.deinit();
    _ = try v.ok(.{ .add_trace = .{ .src = "{v(a), v(b)}", .dataset = 0, .pane = 0 } });
    try testing.expectEqualSlices(f64, &.{ 1, 2, 3 }, v.w.xy(0).y);
    try testing.expectEqual(@as(?f64, 1), v.w.valueAt(0, 0.9));
    try testing.expectEqual(@as(?f64, 3), v.w.valueAt(0, 2.0));
    _ = try v.ok(.add_pane);
    var props = v.w.panes.props[1];
    props.threshold = 2;
    _ = try v.ok(.{ .set_pane = .{ .pane = 1, .props = props } });
    _ = try v.ok(.{ .move_trace = .{ .trace = 0, .pane = 1 } });
    try testing.expectEqualSlices(f64, &.{ 0, 0, 0 }, v.w.xy(0).y);
    for ([_][]const u8{ "{}", "{v(a),}", "{v(a), 1}", "{v(nope)}" }) |bad| {
        try testing.expect((try v.add(bad, 0)) == .refused);
    }
    var wide: std.ArrayList(u8) = .empty;
    defer wide.deinit(gpa);
    try wide.append(gpa, '{');
    for (0..33) |k| try wide.appendSlice(gpa, if (k == 0) "v(a)" else ",v(a)");
    try wide.append(gpa, '}');
    const o = try v.add(wide.items, 0);
    try testing.expect(o == .refused and o.refused == .bus);
    try testing.expectEqual(@as(u8, 1), v.w.traces.len);
}

test "fft traces get their own frequency axis" {
    var v: u.View = .init(try u.datasets("rc_tran.bin.raw", false));
    defer v.deinit();
    _ = try v.add("v(out)", 0);
    const time = v.w.x;
    try testing.expectEqual(@as(u8, 1), (try v.add("fft(v(out))", 0)).ok().trace);
    try testing.expectEqual(@as(u8, 2), v.w.panes.len);
    try testing.expectEqual(@as(u8, 1), v.w.traces.pane[1]);
    try testing.expect(
        v.w.hasOwnAxis(1) and v.w.panes.props[1].ownX() and !v.w.panes.props[1].locked,
    );
    const f = v.w.xOf(1);
    const bins = v.w.xy(1).x;
    try testing.expectEqual(bins[0], f.lo);
    try testing.expectEqual(bins[bins.len - 1], f.hi);
    try testing.expect(v.w.x.eql(time));
    _ = try v.ok(.{ .zoom_x = .{ .pane = 1, .at = 0.5, .factor = 0.1 } });
    try testing.expect(v.w.x.eql(time));
    _ = try v.ok(.autoscale);
    try testing.expect(v.w.x.eql(time) and v.w.xOf(1).eql(f));
    const before = v.w.panes.props[1];
    const m = try v.apply(.{ .move_trace = .{ .trace = 1, .pane = 0 } });
    try testing.expect(m == .refused and m.refused == .own_axis);
    var locked = before;
    locked.locked = true;
    const s = try v.apply(.{ .set_pane = .{ .pane = 1, .props = locked } });
    try testing.expect(s == .refused and s.refused == .own_axis);
    try testing.expectEqual(@as(u8, 1), v.w.traces.pane[1]);
    try testing.expect(v.w.panes.props[1].eql(before));
    var w2: u.View = .init(try u.datasets("rc_tran.bin.raw", false));
    defer w2.deinit();
    _ = try w2.add("fft(v(in))", 0);
    try testing.expectEqual(@as(u8, 1), w2.w.panes.len);
    try testing.expect(!w2.w.panes.props[0].locked);
}

test "per-step results of a sweep are traces on the step axis" {
    var v: u.View = .init(try u.datasets("dc_step.bin.raw", true));
    defer v.deinit();
    const steps = v.w.datasets[0].steps.len;
    try testing.expect(steps > 1);
    try testing.expectEqual(@as(u8, 0), (try v.add("ymax(v(a))", 0)).ok().trace);
    try testing.expect(v.w.hasOwnAxis(0) and !v.w.panes.props[0].locked);
    const c = v.w.xy(0);
    try testing.expectEqual(steps, c.x.len);
    try testing.expectEqual(steps, c.y.len);
    try testing.expectEqual(@as(f64, @floatFromInt(steps - 1)), c.x[steps - 1]);
}

test "unlocked panes keep their own x" {
    var v: u.View = .init(try u.datasets("rc_tran.bin.raw", false));
    defer v.deinit();
    _ = try v.ok(.add_pane);
    _ = try v.add("v(in)", 0);
    _ = try v.add("v(out)", 1);
    var props = v.w.panes.props[1];
    props.locked = false;
    _ = try v.ok(.{ .set_pane = .{ .pane = 1, .props = props } });
    const shared = v.w.x;
    try testing.expect(v.w.xOf(1).eql(shared));
    _ = try v.ok(.{ .zoom_x = .{ .pane = 1, .at = 0, .factor = 0.5 } });
    try testing.expect(v.w.x.eql(shared));
    try testing.expect(@abs(v.w.xOf(1).hi - (shared.lo + 0.5 * (shared.hi - shared.lo))) < 1e-15);
    _ = try v.ok(.{ .pan_x = .{ .pane = 0, .by = 0.25 } });
    try testing.expect(!v.w.x.eql(shared));
    try testing.expect(v.w.xOf(1).hi < shared.hi);
    _ = try v.ok(.{ .set_x = .{ .pane = 1, .lo = 1e-6, .hi = 2e-6 } });
    try testing.expectEqual(@as(f64, 1e-6), v.w.xOf(1).lo);
    try testing.expectEqual(@as(f64, 2e-6), v.w.xOf(1).hi);
    for ([_][2]f64{ .{ 2, 1 }, .{ nan, 1 }, .{ 1, 1 } }) |lh| {
        const o = try v.apply(.{ .set_y = .{ .pane = 0, .lo = lh[0], .hi = lh[1] } });
        try testing.expect(o == .refused and o.refused == .range);
    }
    props.locked = true;
    _ = try v.ok(.{ .set_pane = .{ .pane = 1, .props = props } });
    try testing.expect(v.w.xOf(1).eql(v.w.x));
}

test "histogram counts every sample and fits its axes" {
    var x: [100]f64 = undefined;
    var y: [100]f64 = undefined;
    for (&x, &y, 0..) |*a, *b, k| {
        a.* = @floatFromInt(k);
        b.* = @floatFromInt(k % 10);
    }
    var v: u.View = .init(try u.one(try u.dataset(&x, &.{.{ "v(y)", &y }})));
    defer v.deinit();
    _ = try v.add("v(y)", 0);
    var props = v.w.panes.props[0];
    props.mode = .histogram;
    props.bins = 10;
    _ = try v.ok(.{ .set_pane = .{ .pane = 0, .props = props } });
    try testing.expect(v.w.xOf(0).eql(.{ .lo = 0, .hi = 9, .scale = .linear }));
    var buf: [wave.max_bins]u32 = undefined;
    const counts = v.w.histogram(0, &buf);
    try testing.expectEqualSlices(u32, &(@as([10]u32, @splat(10))), counts);
    try testing.expectEqual(@as(f64, 0), v.w.panes.y[0].lo);
    try testing.expectEqual(10.0 * 1.05, v.w.panes.y[0].hi);
    const before = v.w.panes.props[0];
    for ([_]wave.PaneProps{
        .{ .mode = .histogram, .bins = 1 },
        .{ .mode = .histogram, .bins = wave.max_bins + 1 },
        .{ .mode = .histogram, .bins = 10, .threshold = std.math.inf(f64) },
    }) |bad| {
        const o = try v.apply(.{ .set_pane = .{ .pane = 0, .props = bad } });
        try testing.expect(o == .refused and o.refused == .props);
    }
    try testing.expect(v.w.panes.props[0].eql(before));
}

test "tracking picks the step under the pointer" {
    var x: [20]f64 = undefined;
    var y: [20]f64 = undefined;
    for (0..4) |s| for (0..5) |k| {
        x[s * 5 + k] = @floatFromInt(k);
        y[s * 5 + k] = 10.0 * @as(f64, @floatFromInt(s)) + @as(f64, @floatFromInt(k));
    };
    var v: u.View = .init(try u.one(try u.dataset(&x, &.{.{ "v(y)", &y }})));
    defer v.deinit();
    _ = try v.add("v(y)", 0);
    try testing.expectEqual(@as(usize, 4), v.w.steps(0).len);
    try testing.expectEqual(@as(?u32, 2), v.w.closestStep(0, 2.5, 21));
    try testing.expectEqual(@as(?u32, 0), v.w.closestStep(0, 2.5, -100));
    try testing.expectEqual(@as(?u32, null), v.w.closestStep(0, 9, 21));
    try testing.expectEqual(@as(?u32, null), v.w.closestStep(5, 2.5, 21));
    var props = v.w.panes.props[0];
    props.step = 2;
    _ = try v.ok(.{ .set_pane = .{ .pane = 0, .props = props } });
    try testing.expectEqual(@as(?f64, 21), v.w.valueAt(0, 1));
    props.step = 7;
    _ = try v.ok(.{ .set_pane = .{ .pane = 0, .props = props } });
    try testing.expectEqual(wave.StepRange{ .start = 4, .end = 4 }, v.w.shownSteps(0));
    try testing.expectEqual(@as(?f64, null), v.w.valueAt(0, 1));
}

test "horizontal cursors, colours and their refusals" {
    var v: u.View = .init(try u.datasets("rc_tran.bin.raw", false));
    defer v.deinit();
    _ = try v.add("v(in)", 0);
    _ = try v.ok(.{ .hcursor = .{ .pane = 0, .which = .a, .at = 0.25 } });
    _ = try v.ok(.{ .hcursor = .{ .pane = 0, .which = .b, .at = nan } });
    try testing.expectEqual(@as(f64, 0.25), v.w.panes.hcursors[0][0]);
    try testing.expect(std.math.isNan(v.w.panes.hcursors[0][1]));
    _ = try v.ok(.{ .hcursor = .{ .pane = 0, .which = .a, .at = nan } });
    try testing.expect(std.math.isNan(v.w.panes.hcursors[0][0]));
    const bad = try v.apply(.{ .hcursor = .{ .pane = 3, .which = .a, .at = 1 } });
    try testing.expectEqualStrings("no pane 3", try v.text(bad));
    _ = try v.ok(.{ .set_color = .{ .trace = 0, .color = 0x1234_56ff } });
    try testing.expectEqual(@as(u32, 0x1234_56ff), v.w.traces.color[0]);
    const nt = try v.apply(.{ .set_color = .{ .trace = 4, .color = 0 } });
    try testing.expectEqualStrings("no trace 4", try v.text(nt));
    _ = try v.ok(.add_pane);
    _ = try v.ok(.{ .hcursor = .{ .pane = 1, .which = .b, .at = 3 } });
    _ = try v.ok(.{ .remove_pane = 0 });
    try testing.expect(std.math.isNan(v.w.panes.hcursors[0][0]));
    try testing.expectEqual(@as(f64, 3), v.w.panes.hcursors[0][1]);
}

test "reload keeps traces that still evaluate" {
    var v: u.View = .init(try u.datasets("rc_tran.bin.raw", false));
    defer v.deinit();
    _ = try v.add("v(out)", 0);
    _ = try v.add("2 * v(out)", 0);
    _ = try v.add("{v(in), v(out)}", 0);
    var before: [3][]f64 = undefined;
    for (&before, 0..) |*b, i| b.* = try v.arena.allocator().dupe(f64, v.w.xy(i).y);
    const x = v.w.x;
    const a = v.arena.allocator();
    try testing.expectEqual(
        @as(usize, 0),
        (try v.w.reload(gpa, a, try u.datasets("rc_tran.bin.raw", false))).len,
    );
    try testing.expect(v.w.x.eql(x));
    for (before, 0..) |b, i| try testing.expectEqualSlices(f64, b, v.w.xy(i).y);
    const dropped = try v.w.reload(
        gpa,
        a,
        try u.one(try u.dataset(&.{ 0, 1 }, &.{.{ "v(in)", &.{ 0, 1 } }})),
    );
    try testing.expectEqual(@as(usize, 3), dropped.len);
    try testing.expect(std.mem.startsWith(u8, dropped[0], "v(out): "));
    try testing.expectEqual(@as(u8, 0), v.w.traces.len);
}
