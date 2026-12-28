//! One `optimize` record read against the plan: goals name outputs, vary vars have constant bounds,
//! configs and corners exist. Everything lives in the run arena; failure is the record's
//! `PlanError`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const text = @import("../text/text.zig");
const limits = @import("limits.zig");
const plan_mod = @import("plan.zig");
const num = @import("num.zig");

const Plan = plan_mod.Plan;
const Optimize = plan_mod.Optimize;
const GoalRow = plan_mod.GoalRow;
const Goal = plan_mod.Goal;
const PlanError = plan_mod.PlanError;
const Fail = plan_mod.Fail;
const Reader = plan_mod.Reader;

const shape = "goal: expected `<output> min|max|target <expr> [weight <w>]`";

/// The record's attribute lines, gathered in file order.
const Lines = struct {
    goals: std.ArrayList(GoalRow) = .empty,
    weights: std.ArrayList(f64) = .empty,
    vary: std.ArrayList([]const u8) = .empty,
    configs: std.ArrayList([]const u8) = .empty,
    corners: std.ArrayList([]const u8) = .empty,
    algo: ?[]const u8 = null,
    budget: ?[]const u8 = null,
    seed: ?[]const u8 = null,
    yield_v: ?[]const []const u8 = null,
};

/// Who is being read: the arena, the plan so far, the record name and its error slot.
const Ctx = struct { a: Allocator, plan: *const Plan, name: []const u8, err: *PlanError };

/// Reads optimize record `name` whose attribute lines are `span` of `r`'s document.
/// Asserts each line has the arity the format schema gives its key.
pub fn readOptimize(
    a: Allocator,
    plan: *const Plan,
    r: Reader,
    name: []const u8,
    span: doc.Span,
    err: *PlanError,
) Fail!Optimize {
    assert(span.end() <= r.d.pool.attr_key.items.len);
    assert(name.len > 0);
    const c: Ctx = .{ .a = a, .plan = plan, .name = name, .err = err };
    var l: Lines = .{};
    for (span.start..span.end()) |i| try collect(c, &l, r.key(@intCast(i)), try r.texts(
        a,
        r.lineValues(@intCast(i)),
    ));
    return check(c, &l);
}

fn collect(c: Ctx, l: *Lines, key: []const u8, v: []const []const u8) Fail!void {
    assert(key.len > 0);
    const a = c.a;
    if (eq(key, "goal")) return readGoal(c, l, v);
    if (eq(key, "vary") or eq(key, "config") or eq(key, "corner")) {
        if (v.len != 1) std.debug.panic(
            "the format schema gives every `{s}` line one value",
            .{key},
        );
        const list = if (eq(key, "vary"))
            &l.vary
        else if (eq(key, "config")) &l.configs else &l.corners;
        return list.append(a, v[0]);
    }
    const first: ?[]const u8 = if (v.len > 0) v[0] else null;
    if (eq(key, "algo") and l.algo == null) l.algo = first;
    if (eq(key, "budget") and l.budget == null) l.budget = first;
    if (eq(key, "seed") and l.seed == null) l.seed = first;
    if (eq(key, "yield") and l.yield_v == null) l.yield_v = v;
    assert(l.goals.items.len == l.weights.items.len);
}

fn check(c: Ctx, l: *const Lines) Fail!Optimize {
    const a = c.a;
    const algo = l.algo orelse "nelder-mead";
    if (l.goals.items.len == 0 and !eq(algo, "maximin")) return bad(c, "has no `goal`");
    if (l.vary.items.len == 0) return bad(c, "has no `vary`");
    for (l.vary.items) |v| switch (try plan_mod.varBounds(a, c.plan, v)) {
        .ok => {},
        .err => |e| return bad(c, try std.fmt.allocPrint(a, "vary {s}: {s}", .{ v, e })),
    };
    for (l.configs.items) |x| if (!c.plan.hasConfig(x))
        return bad(c, try std.fmt.allocPrint(a, "names no config `{s}`", .{x}));
    for (l.corners.items) |x| if (c.plan.corner(x) == null)
        return bad(c, try std.fmt.allocPrint(a, "names no corner `{s}`", .{x}));
    var o: Optimize = .{
        .name = c.name,
        .algo = algo,
        .goals = l.goals.items,
        .weights = l.weights.items,
        .vary = l.vary.items,
        .configs = l.configs.items,
        .corners = l.corners.items,
        .budget = 100,
        .seed = 1,
        .yield_min = null,
    };
    if (l.yield_v) |y| o.yield_min = switch (try readYield(a, y)) {
        .ok => |m| m,
        .err => |e| return bad(c, try std.fmt.allocPrint(a, "yield: {s}", .{e})),
    };
    if (l.budget) |b| o.budget = switch (try num.parseCount(a, b, limits.BUDGET_MAX)) {
        .ok => |n| n,
        .err => |e| return bad(c, try std.fmt.allocPrint(a, "budget: {s}", .{e})),
    };
    if (l.seed) |s| o.seed = text.int.parse(u64, s, 10) catch return bad(c, "seed: not a u64");
    assert(o.goals.len == o.weights.len);
    assert(o.budget >= 1);
    assert(o.budget <= limits.BUDGET_MAX);
    return o;
}

fn eq(x: []const u8, y: []const u8) bool {
    assert(x.len < 1 << 32);
    assert(y.len < 1 << 32);
    return std.mem.eql(u8, x, y);
}

fn bad(c: Ctx, why: []const u8) Fail {
    assert(why.len > 0);
    assert(c.name.len > 0);
    return plan_mod.planErr(c.a, c.err, "optimize", c.name, why);
}

fn readGoal(c: Ctx, l: *Lines, g: []const []const u8) Fail!void {
    assert(c.name.len > 0);
    const a = c.a;
    if (g.len < 2) std.debug.panic(
        "the format schema gives every `goal` line an output and a goal",
        .{},
    );
    const output = c.plan.output(g[0]) orelse
        return bad(c, try std.fmt.allocPrint(a, "goal names no output `{s}`", .{g[0]}));
    var goal: Goal = undefined;
    var rest: []const []const u8 = undefined;
    if (eq(g[1], "min")) {
        goal = .min;
        rest = g[2..];
    } else if (eq(g[1], "max")) {
        goal = .max;
        rest = g[2..];
    } else if (eq(g[1], "target") and g.len > 2) {
        goal = .{ .target = switch (try num.constValue(a, g[2])) {
            .ok => |x| x,
            .err => |e| return bad(c, try std.fmt.allocPrint(a, "target: {s}", .{e})),
        } };
        rest = g[3..];
    } else return bad(c, shape);
    const weight: f64 = if (rest.len == 0)
        1
    else if (rest.len == 2 and eq(rest[0], "weight")) switch (try num.constValue(a, rest[1])) {
        .ok => |x| x,
        .err => |e| return bad(c, try std.fmt.allocPrint(a, "weight: {s}", .{e})),
    } else return bad(c, shape);
    if (!(std.math.isFinite(weight) and weight > 0)) {
        var buf: [text.float.display_max]u8 = undefined;
        const w = text.float.formatDisplay(&buf, weight);
        return bad(c, try std.fmt.allocPrint(a, "weight {s} is not a positive number", .{w}));
    }
    try l.goals.append(a, .{ .output = output, .goal = goal });
    try l.weights.append(a, weight);
    assert(l.goals.items.len == l.weights.items.len);
}

/// `yield <min> [<confidence>]`: two constants in (0, 1), the confidence 0.95 when absent.
fn readYield(a: Allocator, v: []const []const u8) Allocator.Error!num.Res([2]f64) {
    if (v.len == 0) std.debug.panic("the format schema gives `yield` a value", .{});
    var out: [2]f64 = .{ 0, 0.95 };
    for (v[0..@min(v.len, 2)], 0..) |t, k| {
        const x = switch (try num.constValue(a, t)) {
            .ok => |x| x,
            .err => |e| return .{ .err = e },
        };
        if (!(x > 0 and x < 1)) {
            var buf: [text.float.display_max]u8 = undefined;
            const s = text.float.formatDisplay(&buf, x);
            return .{ .err = try std.fmt.allocPrint(a, "{s} is not in (0, 1)", .{s}) };
        }
        out[k] = x;
    }
    assert(out[0] > 0);
    assert(out[1] < 1);
    return .{ .ok = out };
}
