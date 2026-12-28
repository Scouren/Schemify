//! Requests against a model of what they mean (zoom/pan inverses, box zoom containment, autoscale
//! covering the data, readouts equal to interpolation), refusals leaving the tables unchanged,
//! borrowing, and capacities.

const std = @import("std");
const wave = @import("../wave.zig");
const u = @import("util.zig");

const testing = std.testing;
const gpa = u.gpa;
const Axis = wave.Axis;

fn rc() !u.View {
    return .init(try u.datasets("rc_tran.bin.raw", false));
}

fn expectTrace(o: wave.Outcome, row: u8) !void {
    try testing.expect(o == .applied and o.applied == .trace);
    try testing.expectEqual(row, o.applied.trace);
}

fn expectValue(o: wave.Outcome, want: []const u8) !void {
    try testing.expect(o == .applied and o.applied == .value);
    try testing.expectEqualStrings(want, o.applied.value);
}

test "plain signals borrow the dataset" {
    var v = try rc();
    defer v.deinit();
    try expectTrace(try v.add("v(out)", 0), 0);
    const d = &v.w.datasets[0];
    const c = v.w.xy(0);
    try testing.expectEqual(d.scale().ptr, c.x.ptr);
    try testing.expectEqual(d.col(d.findVar("v(out)").?).ptr, c.y.ptr);
    _ = try v.add("v(out) * 2", 0);
    try testing.expect(v.w.xy(1).y.ptr != d.col(2).ptr);
    try testing.expectEqual(2.0 * v.w.xy(0).y[100], v.w.xy(1).y[100]);
}

test "first trace autoscales and measurements report values" {
    var v = try rc();
    defer v.deinit();
    _ = try v.add("v(in)", 0);
    const t = v.w.datasets[0].scale();
    try testing.expect(v.w.x.eql(.{ .lo = 0, .hi = t[t.len - 1], .scale = .linear }));
    const y = v.w.panes.y[0];
    try testing.expect(y.lo < 0 and y.hi > 1 and y.hi < 1.1);
    try expectValue(try v.add("ymax(v(in))", 0), "ymax(v(in)) = 1");
    try expectValue(try v.add("1 + 2", 0), "1 + 2 = 3");
    try expectValue(try v.add("cplx(1, -2)", 0), "cplx(1, -2) = 1 - 2j");
    try testing.expectEqual(@as(u8, 1), v.w.traces.len);
}

test "complex traces show magnitude on log axes" {
    var v: u.View = .init(try u.datasets("rlc_ac.bin.raw", false));
    defer v.deinit();
    _ = try v.add("v(out)", 0);
    try testing.expect(v.w.traces.eval[0].complex);
    _ = try v.ok(.{ .log_x = .{ .pane = 0, .on = true } });
    _ = try v.ok(.{ .log_y = .{ .pane = 0, .on = true } });
    const f = v.w.datasets[0].scale();
    try testing.expect(v.w.x.eql(.{ .lo = f[0], .hi = f[f.len - 1], .scale = .log }));
    const y = v.w.panes.y[0];
    try testing.expect(y.scale == .log and y.lo > 0 and y.lo < 2.5e-6 and y.hi > 1.155);
    try testing.expect(@abs(v.w.valueAt(0, 1e3).? - 1.0) < 1e-3);
}

test "refusals change nothing" {
    var v = try rc();
    defer v.deinit();
    _ = try v.add("v(out)", 0);
    _ = try v.ok(.add_pane);
    _ = try v.add("-1 - v(in)", 1);
    const x = v.w.x;
    const panes = v.w.panes;
    const n = v.w.traces.len;
    const cases = [_]struct { wave.Request, []const u8 }{
        .{ .{ .add_trace = .{ .src = "v(nope)", .dataset = 0, .pane = 0 } }, "X004" },
        .{ .{ .add_trace = .{ .src = "v(out", .dataset = 0, .pane = 0 } }, "X009" },
        .{ .{ .add_trace = .{ .src = "v(out)", .dataset = 3, .pane = 0 } }, "dataset" },
        .{ .{ .add_trace = .{ .src = "v(out)", .dataset = 0, .pane = 9 } }, "pane" },
        .{ .{ .remove_trace = 5 }, "trace" },
        .{ .{ .zoom_y = .{ .pane = 2, .at = 0.5, .factor = 0.5 } }, "pane" },
        .{ .{ .log_y = .{ .pane = 1, .on = true } }, "positive" },
    };
    for (cases) |c| {
        const o = try v.apply(c[0]);
        try testing.expect(o == .refused);
        try testing.expect(std.mem.indexOf(u8, try v.text(o), c[1]) != null);
        try testing.expect(v.w.x.eql(x));
        try testing.expectEqual(n, v.w.traces.len);
        for (0..panes.len) |p| try testing.expect(v.w.panes.y[p].eql(panes.y[p]));
    }
}

test "panes renumber when one is removed" {
    var v = try rc();
    defer v.deinit();
    _ = try v.ok(.add_pane);
    _ = try v.ok(.add_pane);
    _ = try v.add("v(in)", 0);
    _ = try v.add("v(out)", 1);
    _ = try v.add("i(v1)", 2);
    _ = try v.ok(.{ .remove_pane = 1 });
    try testing.expectEqual(@as(u8, 2), v.w.panes.len);
    try testing.expectEqual(@as(u8, 2), v.w.traces.len);
    try testing.expectEqualStrings("i(v1)", v.w.traces.src[1]);
    try testing.expectEqual(@as(u8, 1), v.w.traces.pane[1]);
    _ = try v.ok(.{ .remove_pane = 0 });
    _ = try v.ok(.{ .remove_pane = 0 }); // the last pane stays
    try testing.expectEqual(@as(u8, 1), v.w.panes.len);
    for (1..wave.max_panes) |_| _ = try v.ok(.add_pane);
    const o = try v.apply(.add_pane);
    try testing.expect(o == .refused and o.refused == .full);
    try testing.expectEqualStrings("too many panes", try v.text(o));
}

test "cursors read interpolated values" {
    var v: u.View = .init(try u.datasets("dc_step.bin.raw", true));
    defer v.deinit();
    _ = try v.add("v(a)", 0);
    _ = try v.ok(.{ .cursor = .{ .which = .a, .at = 1.025 } });
    _ = try v.ok(.{ .cursor = .{ .which = .b, .at = 0.5 } });
    _ = try v.ok(.swap_cursors);
    try testing.expectEqual([2]f64{ 0.5, 1.025 }, v.w.cursors);
    const c = v.w.xy(0);
    const k = for (c.x, 0..) |x, i| {
        if (@abs(x - 1.0) < 1e-12) break i;
    } else unreachable;
    const mid = (c.y[k] + c.y[k + 1]) / 2.0;
    try testing.expect(@abs(v.w.valueAt(0, 1.025).? - mid) < 1e-12);
    try testing.expectEqual(@as(?f64, null), v.w.valueAt(0, 7.0));
}

fn ramp() !u.View {
    const n = 1001;
    const x = try gpa.alloc(f64, n);
    defer gpa.free(x);
    const y = try gpa.alloc(f64, n);
    defer gpa.free(y);
    for (x, y, 0..) |*a, *b, i| {
        a.* = @as(f64, @floatFromInt(i)) * 1e-3;
        b.* = @import("../../expr/expr.zig").libm.sin(@floatFromInt(i));
    }
    var v: u.View = .init(try u.one(try u.dataset(x, &.{.{ "v(r)", y }})));
    _ = try v.add("v(r)", 0);
    return v;
}

fn near(a: Axis, b: Axis) bool {
    const tol = 1e-9 * @max(@abs(b.hi - b.lo), 1e-300);
    return a.scale == b.scale and @abs(a.lo - b.lo) <= tol and @abs(a.hi - b.hi) <= tol;
}

test "zoom then unzoom restores the view (256 cases)" {
    var r: u.Rng = .{ .s = 0x5eed_0001 };
    for (0..256) |_| {
        var v = try ramp();
        defer v.deinit();
        const at = r.float(0, 1);
        const f = r.float(0.01, 100);
        if (r.coin()) _ = try v.ok(.{ .log_x = .{ .pane = 0, .on = true } });
        const before = v.w.x;
        _ = try v.ok(.{ .zoom_x = .{ .pane = 0, .at = at, .factor = f } });
        _ = try v.ok(.{ .zoom_x = .{ .pane = 0, .at = at, .factor = 1 / f } });
        try testing.expect(near(v.w.x, before));
    }
}

test "pan is undone by the opposite pan (256 cases)" {
    var r: u.Rng = .{ .s = 0x5eed_0002 };
    for (0..256) |_| {
        var v = try ramp();
        defer v.deinit();
        const by = r.float(-3, 3);
        const x = v.w.x;
        const y = v.w.panes.y[0];
        if (r.coin()) {
            _ = try v.ok(.{ .pan_y = .{ .pane = 0, .by = by } });
            _ = try v.ok(.{ .pan_y = .{ .pane = 0, .by = -by } });
        } else {
            _ = try v.ok(.{ .pan_x = .{ .pane = 0, .by = by } });
            _ = try v.ok(.{ .pan_x = .{ .pane = 0, .by = -by } });
        }
        try testing.expect(near(v.w.x, x) and near(v.w.panes.y[0], y));
    }
}

test "box zoom lands inside the old view (256 cases)" {
    var r: u.Rng = .{ .s = 0x5eed_0003 };
    for (0..256) |_| {
        var v = try ramp();
        defer v.deinit();
        const a = r.float(0, 1);
        const b = if (r.below(16) == 0) a else r.float(0, 1);
        const old = v.w.x;
        _ = try v.ok(.{ .box_x = .{ .pane = 0, .from = a, .to = b } });
        if (@abs(a - b) > 1e-6) {
            try testing.expect(@abs(v.w.x.lo - old.at(@min(a, b))) < 1e-12);
            try testing.expect(@abs(v.w.x.hi - old.at(@max(a, b))) < 1e-12);
        } else try testing.expect(v.w.x.eql(old));
    }
}

test "autoscale covers every visible sample (256 cases)" {
    var r: u.Rng = .{ .s = 0x5eed_0004 };
    for (0..256) |_| {
        var v = try ramp();
        defer v.deinit();
        _ = try v.ok(
            .{ .zoom_x = .{ .pane = 0, .at = r.float(0, 1), .factor = r.float(0.05, 0.9) } },
        );
        _ = try v.ok(.{ .autoscale_y = 0 });
        const c = v.w.xy(0);
        const vx = v.w.x;
        const vy = v.w.panes.y[0];
        for (c.x, c.y) |x, y| {
            if (x >= vx.lo and x <= vx.hi) try testing.expect(y >= vy.lo and y <= vy.hi);
        }
        _ = try v.ok(.autoscale);
        try testing.expectEqual(@as(f64, 0), v.w.x.lo);
        try testing.expectEqual(@as(f64, 1), v.w.x.hi);
    }
}

test "an empty or blank source is refused, never a panic" {
    var v = try rc();
    defer v.deinit();
    for ([_][]const u8{ "", " ", "{", "}", "{ }", "v(" }) |src| {
        try testing.expect((try v.add(src, 0)) == .refused);
    }
    try testing.expectEqual(@as(u8, 0), v.w.traces.len);
}
