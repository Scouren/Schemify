//! Bench tables as a run reads them: one bench `Document` in, one checked `Plan` out (vars with
//! bounds and Monte Carlo distributions, corners, configs, sweeps, Monte Carlo and optimize
//! records, outputs and specs). Every table holds at most `TABLE_MAX` rows, read by name, so these
//! are small AoS rows. Everything lives in the caller's per-run arena; the plan is read once, then
//! shared read-only by expansion, results and the optimizer. Failure: the first record that cannot
//! run as written, as a `PlanError` in the arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const expr = @import("../expr/expr.zig");
const text = @import("../text/text.zig");
const limits = @import("limits.zig");
const sweep = @import("sweep.zig");
const num = @import("num.zig");
const read_opt = @import("plan_optimize.zig");

const Document = doc.Document;
const Sym = doc.Sym;
const Span = doc.Span;
const Program = expr.Program;
const TABLE_MAX = limits.TABLE_MAX;

/// A record that cannot run as written, or a selection naming what the bench lacks;
/// `record` is `<kind> <name>` (`sweep rsw`, `select jobs`). Displayed `record: detail`.
pub const PlanError = struct {
    record: []const u8 = "",
    detail: []const u8 = "",

    /// `record: detail`, as a person reads it.
    pub fn format(e: PlanError, w: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(e.detail.len > 0);
        try w.print("{s}: {s}", .{ e.record, e.detail });
    }
};

/// `error.Plan`: the `PlanError` passed in says which record.
pub const Fail = error{ Plan, OutOfMemory };

/// One `<name> = <value>` assignment (doc's row, borrowed text).
pub const Assignment = doc.Assignment;

/// One bench var (`var <name> <expr>`), document order.
pub const Var = struct { name: []const u8, expr: []const u8, min: ?[]const u8, max: ?[]const u8 };

/// One `corner`: its `set <var> <expr>` lines in file order.
pub const Corner = struct { name: []const u8, sets: []const Assignment };

/// One `sweep` with its points as value texts (`values` verbatim, `lin`/`log` canonical).
pub const Sweep = struct { name: []const u8, var_name: []const u8, values: []const []const u8 };

/// One `montecarlo` record; `samples` in `1..=SAMPLES_MAX`, `seed` 0 when absent.
pub const MonteCarlo = struct { name: []const u8, samples: u32, seed: u64 };

/// Shape of a Monte Carlo variation.
pub const DistKind = enum(u8) { gauss, uniform };

/// A var's `dist gauss|uniform <spread> [rel]`; `spread` never names `var_name`.
pub const Dist = struct { var_name: []const u8, kind: DistKind, spread: []const u8, rel: bool };

/// What an optimize `goal` asks of its output.
pub const Goal = union(enum) {
    min,
    max,
    target: f64,

    /// The error of `value` under this goal, lower is better.
    pub fn err(g: Goal, value: f64) f64 {
        const out = switch (g) {
            .min => value,
            .max => -value,
            .target => |t| blk: {
                assert(std.math.isFinite(t));
                break :blk @abs(value - t);
            },
        };
        assert(std.math.isNan(value) or !std.math.isNan(out));
        return out;
    }
};

/// One `goal` line: the output index and its goal.
pub const GoalRow = struct { output: u16, goal: Goal };

/// One `optimize` record, checked against the plan.
pub const Optimize = struct {
    name: []const u8,
    algo: []const u8,
    goals: []const GoalRow,
    /// Parallel to `goals`; finite, > 0.
    weights: []const f64,
    vary: []const []const u8,
    configs: []const []const u8,
    corners: []const []const u8,
    budget: u32,
    seed: u64,
    /// `(min, confidence)`, both in (0, 1).
    yield_min: ?[2]f64,
};

/// One `output <name> <expr>`, compiled in calc mode, with the `unit` it declares and the analysis
/// the bench's code says it is read from (`*@ plot <output> <plot>`, `record.isPlot`).
pub const Output = struct {
    name: []const u8,
    src: []const u8,
    prog: Program,
    unit: ?[]const u8 = null,
    plot: ?[]const u8 = null,
};

/// One `spec <output>` with its optional scalar bounds.
pub const Spec = struct { output: u16, min: ?Program, max: ?Program };

/// Everything a run needs from one bench. Named tables sorted by name (stable, bytewise),
/// specs by output; vars keep document order.
pub const Plan = struct {
    vars: []const Var = &.{},
    corners: []const Corner = &.{},
    configs: []const []const u8 = &.{},
    sweeps: []const Sweep = &.{},
    montecarlos: []const MonteCarlo = &.{},
    dists: []const Dist = &.{},
    optimizes: []const Optimize = &.{},
    outputs: []const Output = &.{},
    specs: []const Spec = &.{},
    default_corner: ?[]const u8 = null,

    /// The index of output `name` (binary search: outputs are sorted).
    pub fn output(p: *const Plan, name: []const u8) ?u16 {
        assert(p.outputs.len <= TABLE_MAX);
        var lo: usize = 0;
        var hi: usize = p.outputs.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.mem.order(u8, p.outputs[mid].name, name)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return @intCast(mid),
            }
        }
        assert(lo <= p.outputs.len);
        return null;
    }

    /// Bench var `name`; O(vars).
    pub fn variable(p: *const Plan, name: []const u8) ?*const Var {
        assert(name.len > 0);
        assert(p.vars.len <= TABLE_MAX);
        for (p.vars) |*v| if (std.mem.eql(u8, v.name, name)) return v;
        return null;
    }

    /// Corner `name`; O(corners) (a hand-built plan need not be sorted).
    pub fn corner(p: *const Plan, name: []const u8) ?*const Corner {
        assert(name.len > 0);
        assert(p.corners.len <= TABLE_MAX);
        for (p.corners) |*c| if (std.mem.eql(u8, c.name, name)) return c;
        return null;
    }

    /// True when `name` is one of the configs.
    pub fn hasConfig(p: *const Plan, name: []const u8) bool {
        assert(name.len > 0);
        assert(p.configs.len <= TABLE_MAX);
        for (p.configs) |c| if (std.mem.eql(u8, c, name)) return true;
        return false;
    }
};

/// Sets `err` to `<kind> <name>: <detail>` and returns `error.Plan`.
pub fn planErr(
    a: Allocator,
    err: *PlanError,
    kind: []const u8,
    name: []const u8,
    detail: []const u8,
) Fail {
    assert(kind.len > 0);
    assert(detail.len > 0);
    err.* = .{
        .record = try std.fmt.allocPrint(a, "{s} {s}", .{ kind, name }),
        .detail = try a.dupe(u8, detail),
    };
    return error.Plan;
}

/// Reads the bench tables of `d` and checks them. `a` is the run arena: every row and compiled
/// program of the plan lives in it.
pub fn read(a: Allocator, d: *const Document, err: *PlanError) Fail!Plan {
    assert(d.outputs.len <= TABLE_MAX);
    var plan: Plan = .{ .default_corner = d.headerValue("corner") };
    const r: Reader = .{ .d = d };
    try readVars(a, r, &plan, err);
    try readCorners(a, r, &plan);
    try readSweeps(a, r, &plan, err);
    try readMonteCarlos(a, r, &plan, err);
    try readOutputs(a, r, &plan, err);
    try readSpecs(a, r, &plan, err);
    var opts: std.ArrayList(Optimize) = .empty;
    const t = d.optimizes.slice();
    for (t.items(.fields), t.items(.attrs)) |f, span| {
        try opts.append(a, try read_opt.readOptimize(a, &plan, r, r.get(f[0]), span, err));
    }
    sortByName(Optimize, opts.items);
    plan.optimizes = opts.items;
    assert(plan.vars.len <= TABLE_MAX);
    for (1..@max(plan.specs.len, 1)) |k| assert(plan.specs[k - 1].output <= plan.specs[k].output);
    return plan;
}

/// Read access to one document's strings and attribute pool.
pub const Reader = struct {
    d: *const Document,

    /// The text of `s`.
    pub fn get(r: Reader, s: Sym) []const u8 {
        assert(s.index() < r.d.strings.ends.items.len);
        assert(r.d.strings.ends.items.len > 0);
        return r.d.strings.get(s);
    }

    /// The values of the first `key` line of `span`, as texts in `a`.
    pub fn values(r: Reader, a: Allocator, span: Span, k: []const u8) !?[]const []const u8 {
        assert(k.len > 0);
        assert(span.end() <= r.d.pool.attr_key.items.len);
        const syms = r.d.pool.findAttr(&r.d.strings, span, k) orelse return null;
        return try r.texts(a, syms);
    }

    /// The first value of the first `key` line of `span`.
    pub fn word(r: Reader, span: Span, k: []const u8) ?[]const u8 {
        assert(k.len > 0);
        assert(span.end() <= r.d.pool.attr_key.items.len);
        const syms = r.d.pool.findAttr(&r.d.strings, span, k) orelse return null;
        if (syms.len == 0) return null;
        return r.get(syms[0]);
    }

    /// `syms` as texts in `a`.
    pub fn texts(r: Reader, a: Allocator, syms: []const Sym) ![]const []const u8 {
        assert(syms.len < 1 << 20);
        const out = try a.alloc([]const u8, syms.len);
        for (syms, out) |s, *o| o.* = r.get(s);
        assert(out.len == syms.len);
        return out;
    }

    /// Key of attribute line `i`.
    pub fn key(r: Reader, i: u32) []const u8 {
        assert(r.d.pool.attr_key.items.len == r.d.pool.attr_vals.items.len);
        assert(i < r.d.pool.attr_key.items.len);
        return r.get(r.d.pool.attr_key.items[i]);
    }

    /// Values of attribute line `i`.
    pub fn lineValues(r: Reader, i: u32) []const Sym {
        assert(r.d.pool.attr_key.items.len == r.d.pool.attr_vals.items.len);
        assert(i < r.d.pool.attr_vals.items.len);
        return r.d.pool.values(i);
    }
};

fn readVars(a: Allocator, r: Reader, plan: *Plan, err: *PlanError) Fail!void {
    const t = r.d.doc_blocks.slice();
    var vars: std.ArrayList(Var) = .empty;
    var dists: std.ArrayList(Dist) = .empty;
    for (t.items(.kind), t.items(.fields), t.items(.attrs)) |kind, f, span| {
        if (kind != .@"var") continue;
        const name = r.get(f[0]);
        if (try r.values(a, span, "dist")) |dv| try dists.append(a, try readDist(a, name, dv, err));
        try vars.append(a, .{
            .name = name,
            .expr = r.get(f[1]),
            .min = r.word(span, "min"),
            .max = r.word(span, "max"),
        });
    }
    sortByName(Dist, dists.items);
    plan.vars = vars.items;
    plan.dists = dists.items;
    assert(plan.vars.len <= TABLE_MAX);
    assert(plan.dists.len <= plan.vars.len);
}

fn readCorners(a: Allocator, r: Reader, plan: *Plan) Allocator.Error!void {
    const t = r.d.corners.slice();
    var corners: std.ArrayList(Corner) = .empty;
    for (t.items(.fields), t.items(.attrs)) |f, span| {
        var sets: std.ArrayList(Assignment) = .empty;
        for (span.start..span.end()) |i| {
            const vals = r.lineValues(@intCast(i));
            if (!std.mem.eql(u8, r.key(@intCast(i)), "set") or vals.len != 2) continue;
            try sets.append(a, .{ .name = r.get(vals[0]), .value = r.get(vals[1]) });
        }
        try corners.append(a, .{ .name = r.get(f[0]), .sets = sets.items });
    }
    sortByName(Corner, corners.items);
    plan.corners = corners.items;
    const c = r.d.configs.slice();
    const configs = try a.alloc([]const u8, c.len);
    for (c.items(.fields), configs) |f, *o| o.* = r.get(f[0]);
    std.sort.block([]const u8, configs, {}, lessText);
    plan.configs = configs;
    assert(plan.corners.len <= TABLE_MAX);
    assert(plan.configs.len <= TABLE_MAX);
}

fn readSweeps(a: Allocator, r: Reader, plan: *Plan, err: *PlanError) Fail!void {
    const t = r.d.sweeps.slice();
    var out: std.ArrayList(Sweep) = .empty;
    for (t.items(.fields), t.items(.attrs)) |f, span| {
        const name = r.get(f[0]);
        const var_name = r.word(span, "var") orelse
            return planErr(a, err, "sweep", name, "has no `var`");
        const shapes: [3]?[]const []const u8 = .{
            try r.values(a, span, "values"),
            try r.values(a, span, "lin"),
            try r.values(a, span, "log"),
        };
        const vals = switch (try sweep.points(a, shapes)) {
            .ok => |v| v,
            .err => |e| return planErr(a, err, "sweep", name, e),
        };
        try out.append(a, .{ .name = name, .var_name = var_name, .values = vals });
    }
    sortByName(Sweep, out.items);
    plan.sweeps = out.items;
    for (plan.sweeps) |s| assert(s.values.len > 0);
    assert(plan.sweeps.len <= TABLE_MAX);
}

fn readMonteCarlos(a: Allocator, r: Reader, plan: *Plan, err: *PlanError) Fail!void {
    const t = r.d.montecarlos.slice();
    var out: std.ArrayList(MonteCarlo) = .empty;
    for (t.items(.fields), t.items(.attrs)) |f, span| {
        const name = r.get(f[0]);
        const st = r.word(span, "samples") orelse
            return planErr(a, err, "montecarlo", name, "has no `samples`");
        const samples = switch (try parseCount(a, st, limits.SAMPLES_MAX)) {
            .ok => |n| n,
            .err => |e| return planErr(
                a,
                err,
                "montecarlo",
                name,
                try std.fmt.allocPrint(a, "samples: {s}", .{e}),
            ),
        };
        const seed: u64 = if (r.word(span, "seed")) |s|
            text.int.parse(u64, s, 10) catch
                return planErr(a, err, "montecarlo", name, "seed is not a u64")
        else
            0;
        try out.append(a, .{ .name = name, .samples = samples, .seed = seed });
    }
    sortByName(MonteCarlo, out.items);
    plan.montecarlos = out.items;
    for (plan.montecarlos) |m| {
        assert(m.samples >= 1);
        assert(m.samples <= limits.SAMPLES_MAX);
    }
    assert(plan.montecarlos.len <= TABLE_MAX);
}

fn readOutputs(a: Allocator, r: Reader, plan: *Plan, err: *PlanError) Fail!void {
    const t = r.d.outputs.slice();
    var out: std.ArrayList(Output) = .empty;
    for (t.items(.fields), t.items(.attrs)) |f, span| {
        const name = r.get(f[0]);
        const src = r.get(f[1]);
        const prog = switch (try compile(a, src, .calc)) {
            .ok => |p| p,
            .err => |e| return planErr(a, err, "output", name, e),
        };
        const unit = r.word(span, "unit");
        try out.append(a, .{ .name = name, .src = src, .prog = prog, .unit = unit });
    }
    sortByName(Output, out.items);
    plan.outputs = out.items;
    try readPlots(a, r, out.items, err);
    assert(plan.outputs.len <= TABLE_MAX);
    assert(plan.specs.len == 0);
}

/// The `*@ plot <output> <plot>` lines of the bench's code, a comment to every simulator (as
/// `*@ triode`): the choice is frozen and reviewed with the bench.
fn readPlots(a: Allocator, r: Reader, outputs: []Output, err: *PlanError) Fail!void {
    for (0..r.d.tableLen(.codes)) |k| {
        const rec = try r.d.record(a, .at(.codes, @intCast(k)));
        for (rec.verbatim) |raw| {
            var words = std.mem.tokenizeAny(u8, std.mem.trim(u8, raw, " \t"), " \t\r");
            if (!std.mem.eql(u8, words.next() orelse continue, "*@")) continue;
            if (!std.mem.eql(u8, words.next() orelse continue, "plot")) continue;
            const name = words.next() orelse
                return planErr(a, err, "plot", "", "write `*@ plot <output> <plot>`");
            const o = for (outputs) |*x| {
                if (std.mem.eql(u8, x.name, name)) break x;
            } else return planErr(a, err, "plot", name, "names no output");
            o.plot = words.next() orelse
                return planErr(a, err, "plot", name, "write `*@ plot <output> <plot>`");
        }
    }
}

fn readSpecs(a: Allocator, r: Reader, plan: *Plan, err: *PlanError) Fail!void {
    const t = r.d.specs.slice();
    var out: std.ArrayList(Spec) = .empty;
    for (t.items(.fields), t.items(.attrs)) |f, span| {
        const name = r.get(f[0]);
        const o = plan.output(name) orelse return planErr(a, err, "spec", name, "names no output");
        var bounds: [2]?Program = .{ null, null };
        for ([_][]const u8{ "min", "max" }, &bounds) |k, *b| {
            const src = r.word(span, k) orelse continue;
            b.* = switch (try compile(a, src, .scalar)) {
                .ok => |p| p,
                .err => |e| return planErr(
                    a,
                    err,
                    "spec",
                    name,
                    try std.fmt.allocPrint(a, "{s}: {s}", .{ k, e }),
                ),
            };
        }
        try out.append(a, .{ .output = o, .min = bounds[0], .max = bounds[1] });
    }
    std.sort.block(Spec, out.items, {}, lessSpec);
    plan.specs = out.items;
    assert(plan.specs.len <= TABLE_MAX);
    for (plan.specs) |s| assert(s.output < plan.outputs.len);
}

fn lessSpec(_: void, x: Spec, y: Spec) bool {
    assert(x.output < limits.DEFAULT);
    assert(y.output < limits.DEFAULT);
    return x.output < y.output;
}

/// Bytewise `<` over texts: the order of every sorted name list.
pub fn lessText(_: void, x: []const u8, y: []const u8) bool {
    assert(x.len < std.math.maxInt(u32));
    assert(y.len < std.math.maxInt(u32));
    return std.mem.order(u8, x, y) == .lt;
}

fn readDist(a: Allocator, name: []const u8, d: []const []const u8, err: *PlanError) Fail!Dist {
    assert(name.len > 0);
    const shape = "expected `dist gauss|uniform <spread> [rel]`";
    const kind: DistKind = if (d.len > 0 and std.mem.eql(u8, d[0], "gauss"))
        .gauss
    else if (d.len > 0 and std.mem.eql(u8, d[0], "uniform"))
        .uniform
    else
        return distErr(a, err, name, shape);
    const rel = if (d.len <= 2)
        false
    else if (d.len == 3 and std.mem.eql(u8, d[2], "rel"))
        true
    else
        return distErr(a, err, name, shape);
    if (d.len < 2) return distErr(a, err, name, "missing spread");
    const prog = switch (try compile(a, d[1], .scalar)) {
        .ok => |p| p,
        .err => |e| return distErr(a, err, name, e),
    };
    for (0..prog.identCount()) |k| {
        if (std.mem.eql(u8, prog.identName(k), name))
            return distErr(a, err, name, "the spread cannot reference the var it varies");
    }
    assert(d.len == 2 or rel);
    return .{ .var_name = name, .kind = kind, .spread = d[1], .rel = rel };
}

fn distErr(a: Allocator, err: *PlanError, name: []const u8, why: []const u8) Fail {
    assert(why.len > 0);
    assert(name.len > 0);
    return planErr(a, err, "var", name, try std.fmt.allocPrint(a, "dist: {s}", .{why}));
}

/// See `num.Res`.
pub const Res = num.Res;
/// See `num.compile`.
pub const compile = num.compile;
/// See `num.constValue`.
pub const constValue = num.constValue;
/// See `num.parseCount`.
pub const parseCount = num.parseCount;

/// A varied var's constant bounds and start: `min ≤ init ≤ max`.
pub const Bounds = struct { min: f64, max: f64, init: f64 };

/// The optimizer bounds of bench var `name`: constant `min ≤ max`; `init` the var's own
/// constant value, else the midpoint, clamped.
pub fn varBounds(a: Allocator, plan: *const Plan, name: []const u8) Allocator.Error!Res(Bounds) {
    const v = plan.variable(name) orelse return .{ .err = "is not a bench var" };
    const lo_t = v.min orelse return .{ .err = need_bounds };
    const hi_t = v.max orelse return .{ .err = need_bounds };
    const lo = switch (try constValue(a, lo_t)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    const hi = switch (try constValue(a, hi_t)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    if (lo > hi) {
        var b1: [text.float.display_max]u8 = undefined;
        var b2: [text.float.display_max]u8 = undefined;
        return .{ .err = try std.fmt.allocPrint(a, "min {s} > max {s}", .{
            text.float.formatDisplay(&b1, lo),
            text.float.formatDisplay(&b2, hi),
        }) };
    }
    const own = switch (try constValue(a, v.expr)) {
        .ok => |x| x,
        .err => 0.5 * (lo + hi),
    };
    const init = std.math.clamp(own, lo, hi);
    assert(lo <= init);
    assert(init <= hi);
    return .{ .ok = .{ .min = lo, .max = hi, .init = init } };
}

const need_bounds = "needs `min` and `max` bounds: the optimizer clamps to them";

/// Sorts rows stably by their `name` (or `var_name`) bytes.
pub fn sortByName(comptime T: type, items: []T) void {
    assert(items.len <= std.math.maxInt(u32));
    const S = struct {
        fn key(x: T) []const u8 {
            return if (@hasField(T, "name")) x.name else x.var_name;
        }
        fn less(_: void, x: T, y: T) bool {
            return std.mem.order(u8, key(x), key(y)) == .lt;
        }
    };
    std.sort.block(T, items, {}, S.less);
    for (1..@max(items.len, 1)) |k| assert(std.mem.order(
        u8,
        S.key(items[k - 1]),
        S.key(items[k]),
    ) != .gt);
}
