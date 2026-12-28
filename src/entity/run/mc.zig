//! Monte Carlo draws, bit exact: splitmix64 streams keyed by (seed, sample, var name), Box–Muller
//! with expr's libm `log`/`cos`, the varied value texts, and the simulator seed. Pure; texts in the
//! arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const expr = @import("../expr/expr.zig");
const format = @import("../format/format.zig");
const limits = @import("limits.zig");
const plan_mod = @import("plan.zig");
const num = @import("num.zig");

const Plan = plan_mod.Plan;
const Assignment = plan_mod.Assignment;
const MonteCarlo = plan_mod.MonteCarlo;
const DistKind = plan_mod.DistKind;

/// Appends one draw per `plan.dists` var (sorted by var) for sample `s` of `m`:
/// `({base})+({spread})*({z})`, or `({base})*(1+({spread})*({z}))` when `rel`. `base` is
/// the var's last assignment so far, else the corner's last `set`, else its expression.
pub fn sample(
    a: Allocator,
    plan: *const Plan,
    corner: ?[]const u8,
    m: *const MonteCarlo,
    s: u32,
    assigns: *std.ArrayList(Assignment),
) Allocator.Error!void {
    assert(s < m.samples);
    assert(s != limits.NO_SAMPLE);
    const before = assigns.items.len;
    for (plan.dists) |d| {
        const z = draw(d.kind, m.seed, s, d.var_name);
        const base = baseExpr(plan, corner, d.var_name, assigns.items) orelse "0";
        var zb: [expr.num_text.num_text_max]u8 = undefined;
        const zt = expr.num_text.formatNum(&zb, z);
        const t = if (d.rel)
            try std.fmt.allocPrint(a, "({s})*(1+({s})*({s}))", .{ base, d.spread, zt })
        else
            try std.fmt.allocPrint(a, "({s})+({s})*({s})", .{ base, d.spread, zt });
        try assigns.append(a, .{ .name = d.var_name, .value = t });
    }
    assert(assigns.items.len == before + plan.dists.len);
}

/// The simulator seed of sample `sample`, in `1..=2^30`.
pub fn simSeed(seed: u64, s: u32) u32 {
    var state = stream(seed, s, "");
    const out: u32 = @as(u32, @intCast(splitmix64(&state) >> 34)) + 1;
    assert(out >= 1);
    assert(out <= 1 << 30);
    return out;
}

fn baseExpr(
    plan: *const Plan,
    corner: ?[]const u8,
    v: []const u8,
    assigns: []const Assignment,
) ?[]const u8 {
    assert(plan.dists.len <= limits.TABLE_MAX);
    assert(v.len > 0);
    var k = assigns.len;
    while (k > 0) {
        k -= 1;
        if (std.mem.eql(u8, assigns[k].name, v)) return assigns[k].value;
    }
    if (corner) |cn| if (plan.corner(cn)) |c| {
        var i = c.sets.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, c.sets[i].name, v)) return c.sets[i].value;
        }
    };
    return if (plan.variable(v)) |x| x.expr else null;
}

/// One draw of `kind` for (seed, sample, var).
pub fn draw(kind: DistKind, seed: u64, s: u32, v: []const u8) f64 {
    var state = stream(seed, s, v);
    const two53: f64 = @floatFromInt(@as(u64, 1) << 53);
    const u_1 = @as(f64, @floatFromInt((splitmix64(&state) >> 11) + 1)) / two53;
    const u_2 = @as(f64, @floatFromInt(splitmix64(&state) >> 11)) / two53;
    assert(u_1 > 0);
    assert(u_1 <= 1);
    assert(u_2 >= 0);
    assert(u_2 < 1);
    return switch (kind) {
        .uniform => 2.0 * u_2 - 1.0,
        .gauss => @sqrt(-2.0 * expr.libm.log(u_1)) * expr.libm.cos(2.0 * std.math.pi * u_2),
    };
}

fn stream(seed: u64, s: u32, v: []const u8) u64 {
    assert(v.len < std.math.maxInt(u32));
    assert(s != limits.NO_SAMPLE);
    const h = format.fnv1a64(format.FNV_OFFSET, v);
    var st = seed ^ std.math.rotl(u64, h, 29);
    const a = splitmix64(&st);
    return a ^ (@as(u64, s) *% 0xd1b5_4a32_d192_ed03);
}

fn splitmix64(x: *u64) u64 {
    comptime assert(@sizeOf(u64) == 8);
    assert(@intFromPtr(x) != 0);
    x.* +%= 0x9e37_79b9_7f4a_7c15;
    var z = x.*;
    z = (z ^ (z >> 30)) *% 0xbf58_476d_1ce4_e5b9;
    z = (z ^ (z >> 27)) *% 0x94d0_49bb_1331_11eb;
    return z ^ (z >> 31);
}

fn moments(xs: []const f64) [2]f64 {
    assert(xs.len > 1);
    assert(xs.len < 1 << 32);
    const n: f64 = @floatFromInt(xs.len);
    var sum: f64 = 0;
    for (xs) |x| sum += x;
    const mean = sum / n;
    var v: f64 = 0;
    for (xs) |x| v += (x - mean) * (x - mean);
    return .{ mean, v / (n - 1) };
}

test "draws match their distributions" {
    const n = 20_000;
    var g: [n]f64 = undefined;
    for (&g, 0..) |*x, s| x.* = draw(.gauss, 7, @intCast(s), "R");
    const mg = moments(&g);
    try std.testing.expect(@abs(mg[0]) < 5.0 * @sqrt(1.0 / @as(f64, n)));
    try std.testing.expect(@abs(mg[1] - 1) < 5.0 * @sqrt(2.0 / @as(f64, n - 1)));
    for (&g, 0..) |*x, s| x.* = draw(.uniform, 7, @intCast(s), "R");
    for (g) |x| try std.testing.expect(x >= -1 and x < 1);
    const mu = moments(&g);
    try std.testing.expect(@abs(mu[0]) < 5.0 * @sqrt(1.0 / 3.0 / @as(f64, n)));
    try std.testing.expect(@abs(mu[1] - 1.0 / 3.0) < 5.0 * @sqrt((1.0 / 5.0 - 1.0 / 9.0) / @as(
        f64,
        n,
    )));
}

test "gauss draws equal the expression language bit for bit" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = (try num.compile(a, "sqrt(-2 * ln(u1)) * cos(2 * pi * u2)", .scalar)).ok;
    var scratch = expr.Scratch.init(std.testing.allocator);
    defer scratch.deinit();
    var d = expr.Diag.init(a);
    const two53: f64 = @floatFromInt(@as(u64, 1) << 53);
    for (0..2000) |s| for ([_][]const u8{ "R", "C", "W_long_name" }) |v| {
        var st = stream(9, @intCast(s), v);
        const u_1 = @as(f64, @floatFromInt((splitmix64(&st) >> 11) + 1)) / two53;
        const u_2 = @as(f64, @floatFromInt(splitmix64(&st) >> 11)) / two53;
        const want = (try p.eval(&.{ .{ .num = u_1 }, .{ .num = u_2 } }, &scratch, &d)).num;
        const got = draw(.gauss, 9, @intCast(s), v);
        try std.testing.expectEqual(@as(u64, @bitCast(want)), @as(u64, @bitCast(got)));
    };
}

test "streams are keyed by seed sample and name" {
    const a = draw(.gauss, 1, 0, "R");
    try std.testing.expectEqual(a, draw(.gauss, 1, 0, "R"));
    try std.testing.expect(a != draw(.gauss, 2, 0, "R"));
    try std.testing.expect(a != draw(.gauss, 1, 1, "R"));
    try std.testing.expect(a != draw(.gauss, 1, 0, "C"));
    var cov: f64 = 0;
    for (0..10_000) |s| cov += draw(
        .gauss,
        3,
        @intCast(s),
        "R",
    ) * draw(.gauss, 3, @intCast(s), "C");
    try std.testing.expect(@abs(cov / 10_000) < 5.0 / 100.0);
}

test "sim seeds are pure distinct and in range" {
    try std.testing.expectEqual(simSeed(11, 3), simSeed(11, 3));
    var seen: [1000]u32 = undefined;
    for (&seen, 0..) |*x, s| x.* = simSeed(11, @intCast(s));
    for (seen) |x| try std.testing.expect(x >= 1 and x <= 1 << 30);
    std.sort.pdq(u32, &seen, {}, std.sort.asc(u32));
    var distinct: usize = 1;
    for (1..seen.len) |k| distinct += @intFromBool(seen[k] != seen[k - 1]);
    try std.testing.expect(distinct > 995);
    try std.testing.expect(simSeed(11, 0) != simSeed(12, 0));
}
