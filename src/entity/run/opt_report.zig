//! What a finished search says of itself, over its history (`OptRun.opt`, `OptRun.checks`): how
//! much each var mattered, which bound a point sits on, and when the search last got better.
//! Pure; the words are the caller's.
//!
//! Contents: Side, sideOf, improvedAt, impact.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const centering = @import("centering.zig");
const optimizer = @import("optimizer.zig");
const Optimizer = optimizer.Optimizer;

/// Fewest usable evaluations a rank correlation is told of.
const IMPACT_MIN = 5;
/// The part of a var's range that is its bound.
const EDGE = 1e-6;

/// The bound a value sits on; `fixed`: the range is one value.
pub const Side = enum { none, min, max, fixed };

/// Which bound of `p` value `v` sits on.
pub fn sideOf(p: optimizer.Param, v: f64) Side {
    assert(p.min <= p.max);
    const edge = (p.max - p.min) * EDGE;
    if (edge == 0) return .fixed;
    if (v - p.min <= edge) return .min;
    return if (p.max - v <= edge) .max else .none;
}

/// The last evaluation that beat every one before it; null before one was measured.
pub fn improvedAt(o: *const Optimizer) ?u32 {
    return if (o.best()) |b| if (b.score < optimizer.UNEVALUATED) b.index else null else null;
}

/// Per var, the rank correlation (Spearman, -1 to 1) of its value with the score over the
/// measured evaluations no constraint cut off: positive, a larger value scored worse. Null with
/// too few of them, or a var that never moved. In `a`.
// ponytail: a search's points are not a design of experiments (a simplex moves vars together);
// sim.sensitivity measures one var at a time.
pub fn impact(a: Allocator, o: *const Optimizer) Allocator.Error![]const ?f64 {
    assert(o.params.len > 0);
    const out = try a.alloc(?f64, o.params.len);
    var used: std.ArrayList(u32) = .empty;
    for (0..o.evaluationCount()) |k| {
        const i: u32 = @intCast(k);
        if (o.eval(i).?.score < centering.INFEASIBLE) try used.append(a, i);
    }
    @memset(out, null);
    if (used.items.len < IMPACT_MIN) return out;
    const xs = try a.alloc(f64, used.items.len);
    const ys = try a.alloc(f64, used.items.len);
    for (ys, used.items) |*y, i| y.* = o.eval(i).?.score;
    const ry = try ranks(a, ys);
    for (out, 0..) |*r, v| {
        for (xs, used.items) |*x, i| x.* = o.eval(i).?.params[v];
        r.* = correlation(try ranks(a, xs), ry);
    }
    return out;
}

/// The rank of each of `xs`, ties sharing their mean.
fn ranks(a: Allocator, xs: []const f64) Allocator.Error![]const f64 {
    const order = try a.alloc(u32, xs.len);
    for (order, 0..) |*o, k| o.* = @intCast(k);
    std.mem.sort(u32, order, xs, struct {
        fn less(v: []const f64, i: u32, j: u32) bool {
            return v[i] < v[j];
        }
    }.less);
    const out = try a.alloc(f64, xs.len);
    var k: usize = 0;
    // Bounded by `xs`: each pass takes the run of equal values at `k`.
    while (k < order.len) {
        var end = k + 1;
        while (end < order.len and xs[order[end]] == xs[order[k]]) end += 1;
        const mean = @as(f64, @floatFromInt(k + end - 1)) / 2;
        for (order[k..end]) |i| out[i] = mean;
        k = end;
    }
    assert(out.len == xs.len);
    return out;
}

/// Pearson's r of two columns of ranks; null when one is constant.
fn correlation(x: []const f64, y: []const f64) ?f64 {
    assert(x.len == y.len);
    assert(x.len > 0);
    const mean = @as(f64, @floatFromInt(x.len - 1)) / 2; // of any ranks: exact, so ties are 0
    var xy: f64 = 0;
    var xx: f64 = 0;
    var yy: f64 = 0;
    for (x, y) |p, q| {
        xy += (p - mean) * (q - mean);
        xx += (p - mean) * (p - mean);
        yy += (q - mean) * (q - mean);
    }
    if (xx == 0 or yy == 0) return null;
    return xy / @sqrt(xx * yy);
}

test "the report: a var that decides the score, one that does not, a bound hit, the last step up" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const params = [_]optimizer.Param{
        .{ .name = "W", .min = 1, .max = 4, .init = 2 },
        .{ .name = "K", .min = 1, .max = 1, .init = 1 },
    };
    const goals = [_]optimizer.Objective{.{ .name = "g", .goal = .min, .weight = 1 }};
    var o = try Optimizer.init(t.allocator, &params, &goals, .random, 3, 12);
    defer o.deinit(t.allocator);
    try t.expectEqual(@as(?u32, null), improvedAt(&o));
    var low = std.math.inf(f64);
    var at: u32 = 0;
    for (0..12) |k| {
        const w = o.ask().?[0];
        if (k == 4) {
            _ = try o.tellScored(&.{w}, centering.INFEASIBLE * 2.1);
            continue;
        }
        if (-w < low) low, at = .{ -w, @intCast(k) };
        _ = try o.tell(&.{-w});
    }
    const got = try impact(a, &o);
    try t.expectApproxEqAbs(@as(f64, -1), got[0].?, 1e-12);
    try t.expectEqual(@as(?f64, null), got[1]);
    try t.expectEqual(at, improvedAt(&o).?);
    try t.expectEqual(Side.max, sideOf(params[0], 4));
    try t.expectEqual(Side.min, sideOf(params[0], 1));
    try t.expectEqual(Side.none, sideOf(params[0], 2));
    try t.expectEqual(Side.fixed, sideOf(params[1], 1));
}
