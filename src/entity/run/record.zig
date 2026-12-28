//! Recording one job's raw file: raw bytes → `entity/wave` plots → each output's calculator value
//! (op() signals from the job's device vectors) → each spec's verdict → the job done. Expected
//! failures are error rows, never panics. Scratch lives in an arena freed before return.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const expr = @import("../expr/expr.zig");
const wave = @import("../wave/wave.zig");
const plan_mod = @import("plan.zig");
const jobs_mod = @import("jobs.zig");
const results_mod = @import("results.zig");
const num = @import("num.zig");

const Plan = plan_mod.Plan;
const Jobs = jobs_mod.Jobs;
const Results = results_mod.Results;
const RawPlot = wave.RawPlot;

/// The job's numeric vars, as a `Program.bind` context.
const Lookup = struct {
    names: []const []const u8,
    values: []const f64,

    pub fn lookup(l: Lookup, n: []const u8) ?expr.Value {
        assert(n.len > 0);
        assert(l.names.len == l.values.len);
        for (l.names, l.values) |k, x| if (std.mem.eql(u8, k, n)) return .{ .num = x };
        return null;
    }
};

/// Records job `j` from its raw file bytes: values, verdicts, error rows; the job ends done
/// (or failed when the raw file does not read).
pub fn record(
    r: *Results,
    gpa: Allocator,
    plan: *const Plan,
    jobs: *Jobs,
    j: u32,
    raw: []const u8,
) !void {
    return recordIn(r, gpa, gpa, plan, jobs, j, raw);
}

/// As `record`, the parsed raw file in `tmp` (`r` and `jobs` grow in `gpa`): what a caller
/// whose tables live in an arena frees after each job.
// tidy: allow(too-many-parameters) `record` and where its scratch goes
pub fn recordIn(
    r: *Results,
    gpa: Allocator,
    tmp: Allocator,
    plan: *const Plan,
    jobs: *Jobs,
    j: u32,
    raw: []const u8,
) !void {
    assert(j < jobs.len());
    assert(plan.outputs.len == r.outputs.len);
    assert(plan.specs.len == r.specs.len);
    var arena: std.heap.ArenaAllocator = .init(tmp);
    defer arena.deinit();
    const a = arena.allocator();
    var wd = wave.Diag.init(a);
    var plots = wave.parseRaw(tmp, raw, &wd) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |re| {
            var aw: std.Io.Writer.Allocating = .init(a);
            wd.write(re, &aw.writer) catch return error.OutOfMemory;
            const msg = try std.fmt.allocPrint(a, "raw file: {s}", .{aw.written()});
            return r.fail(gpa, jobs, j, msg);
        },
    };
    defer wave.freePlots(tmp, &plots);
    if (plots.items.len == 0) return r.fail(gpa, jobs, j, "raw file holds no data");
    try wave.groupDatasets(tmp, &plots);
    try r.ensure(gpa, j);
    const look = try varsOf(r, a, j);
    var scratch = expr.Scratch.init(tmp);
    defer scratch.deinit();
    for (plan.outputs, 0..) |*o, k| {
        const c: Ctx = .{
            .r = r,
            .a = a,
            .j = j,
            .plots = plots.items,
            .look = look,
            .s = &scratch,
        };
        if (r.units[k].kind == .unknown) r.units[k] = unitOn(&o.prog, plots.items, o.plot);
        const x = try outputOf(c, o);
        switch (x) {
            .ok => |v| r.setValue(j, k, v),
            .err => |e| try r.addError(gpa, j, @intCast(k), e),
        }
    }
    for (plan.specs, 0..) |*s, k| r.setPass(j, k, try verdict(r, gpa, a, j, s, look));
    try jobs.setState(gpa, j, .done);
    assert(jobs.state.items[j] == .done);
}

/// The numeric vars of job `j`, in `a`.
fn varsOf(r: *const Results, a: Allocator, j: u32) Allocator.Error!Lookup {
    assert(j < r.rows);
    var names: std.ArrayList([]const u8) = try .initCapacity(a, r.vars.len);
    var vals: std.ArrayList(f64) = try .initCapacity(a, r.vars.len);
    for (r.vars, 0..) |n, v| if (r.varValue(j, @intCast(v))) |x| {
        names.appendAssumeCapacity(n);
        vals.appendAssumeCapacity(x);
    };
    assert(names.items.len == vals.items.len);
    return .{ .names = names.items, .values = vals.items };
}

/// One measurement of a job outside its bench's outputs: its value (or why it has none) and
/// its unit.
pub const Measured = struct { value: num.Res(f64), unit: expr.unit.Unit };

/// `prog` on `plots` with job `j`'s vars and op() vectors, as a bench output is measured.
pub fn evaluate(
    r: *const Results,
    a: Allocator,
    j: u32,
    prog: *const expr.Program,
    plots: []const RawPlot,
) !Measured {
    assert(plots.len > 0);
    var scratch = expr.Scratch.init(a);
    defer scratch.deinit();
    const look = try varsOf(r, a, j);
    const c: Ctx = .{ .r = r, .a = a, .j = j, .plots = plots, .look = look, .s = &scratch };
    return .{ .value = try outputValue(c, prog, null), .unit = unitOn(prog, plots, null) };
}

/// The unit of `prog` on the plot it reads of `plots`.
fn unitOn(
    prog: *const expr.Program,
    plots: []const RawPlot,
    want: ?[]const u8,
) expr.unit.Unit {
    const p = pick(prog, plots, want).plot orelse &plots[plots.len - 1];
    assert(p.vars.len > 0);
    return expr.unit.of(prog, switch (p.vars[0].kind) {
        .time => .second,
        .frequency => .hertz,
        .voltage => .volt,
        .current => .amp,
        .other => .unknown,
    });
}

/// One job's evaluation inputs.
const Ctx = struct {
    r: *const Results,
    a: Allocator,
    j: u32,
    plots: []const RawPlot,
    look: Lookup,
    s: *expr.Scratch,
};

/// Bench output `o`'s value: an error when the bench does not say which of several analyses its
/// waves are from.
fn outputOf(c: Ctx, o: *const plan_mod.Output) !num.Res(f64) {
    const got = pick(&o.prog, c.plots, o.plot);
    if (o.plot) |w| if (got.plot == null and readsWave(&o.prog)) return .{
        .err = try std.fmt.allocPrint(c.a, "no plot `{s}` has {s}: the run has {s}", .{
            w, try waveOf(c.a, &o.prog), try namesOf(c.a, c.plots, null, null),
        }),
    };
    if (got.count < 2) return outputValue(c, &o.prog, o.plot);
    const form = "{s} is in {d} plots ({s}): say which in the bench's code, `*@ plot {s} " ++
        "<name or number>`";
    const in = try namesOf(c.a, c.plots, &o.prog, o.plot);
    const wave_name = try waveOf(c.a, &o.prog);
    return .{ .err = try std.fmt.allocPrint(c.a, form, .{ wave_name, got.count, in, o.name }) };
}

fn outputValue(c: Ctx, prog: *const expr.Program, want: ?[]const u8) !num.Res(f64) {
    assert(prog.mode == .calc);
    assert(c.plots.len > 0);
    const ops = switch (try opValues(c.r, c.a, c.j, prog, c.plots)) {
        .ok => |o| o,
        .err => |e| return .{ .err = e },
    };
    const plot = pick(prog, c.plots, want).plot orelse &c.plots[c.plots.len - 1];
    return evalOutput(c.a, prog, plot, ops, c.look, c.s);
}

fn verdict(
    r: *Results,
    gpa: Allocator,
    a: Allocator,
    j: u32,
    s: *const plan_mod.Spec,
    look: Lookup,
) !results_mod.Pass {
    assert(j < r.rows);
    const x = r.valueOf(j, s.output) orelse return .unknown;
    var ok = true;
    for ([_]?expr.Program{ s.min, s.max }, 0..) |bound, side| {
        const p = bound orelse continue;
        switch (try num.evalScalar(a, &p, look, null)) {
            .ok => |b| ok = ok and (if (side == 0) x >= b else x <= b),
            .err => |e| {
                try r.addError(
                    gpa,
                    j,
                    s.output,
                    try std.fmt.allocPrint(a, "spec bound: {s}", .{e}),
                );
                return .unknown;
            },
        }
    }
    assert(s.output < r.outputs.len);
    return if (ok) .pass else .fail;
}

/// One value per `op(…)` signal of `prog`, in signal order, or the first missing one's
/// expr error text.
fn opValues(
    r: *const Results,
    a: Allocator,
    j: u32,
    prog: *const expr.Program,
    plots: []const RawPlot,
) !num.Res([]const f64) {
    assert(j < r.rows);
    const n = r.ops.len;
    const op_plot = wave.calc.opDataset(plots);
    var out: std.ArrayList(f64) = .empty;
    for (0..prog.signalCount()) |k| {
        const sig = prog.signal(k);
        if (sig.kind != .op) continue;
        const at = prog.signalSpan(k);
        // The tables of a run read back from its file may know no op() signal.
        const slot = results_mod.Results.find(r.ops, sig.name) orelse return .{
            .err = try exprErr(a, .X004, at, no_vector, .{sig.name}),
        };
        const got: f64 = switch (r.op_vector.items[j * n + slot]) {
            .missing => |m| return .{ .err = try exprErr(a, m.code, at, "{s}", .{m.why}) },
            .vector => |vec| blk: {
                const p = op_plot orelse return .{ .err = try exprErr(a, .X010, at, no_op, .{}) };
                break :blk opVector(p, vec) orelse return .{ .err = try exprErr(
                    a,
                    .X004,
                    at,
                    "no vector `{s}` in the operating point (op({s}))",
                    .{ vec, sig.name },
                ) };
            },
        };
        try out.append(a, got);
    }
    assert(out.items.len <= prog.signalCount());
    return .{ .ok = out.items };
}

/// The operating-point value of device vector `vec` (`@mm1[gm]`): the vector named exactly
/// that, or ngspice's current form `i(@mm1[id])` (case ignored). ngspice writes a parameter
/// the device does not have as the voltage `v(@mm1[foo])` (value 0): absent, unlike wave's
/// `calc.opValue`, which also reads `v(@…)`.
fn opVector(p: *const RawPlot, vec: []const u8) ?f64 {
    assert(vec.len > 0);
    assert(vec[0] == '@');
    const v = p.findVar(vec) orelse p.findWrapped("i(", vec, ")") orelse return null;
    return p.col(v)[0];
}

const no_op = "op() reads the operating point: the job has none (add `.op` to the bench)";

const no_vector = "op({s}) has no device vector in this run: run it again";

/// expr's error text `{code} at {s}..{e}: {msg}`.
fn exprErr(
    a: Allocator,
    code: expr.Code,
    at: expr.Span,
    comptime fmt: []const u8,
    args: anytype,
) Allocator.Error![]const u8 {
    assert(at.start <= at.end);
    var d = expr.Diag.init(a);
    switch (d.fail(code, at, fmt, args)) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Expr => {},
    }
    assert(d.msg.len > 0);
    return std.fmt.allocPrint(a, "{f}", .{d});
}

/// The plot of `plots` that `prog` reads (null: none has its waves), and how many it could be
/// read from.
pub const Pick = struct { plot: ?*const RawPlot, count: usize };

/// The plot `want` names, else the analysis with every wave of `prog`: an operating point only
/// when nothing else has them. `count` > 1 is a question for whoever asks, never a guess; a
/// program that reads no wave is on the last plot.
pub fn pick(prog: *const expr.Program, plots: []const RawPlot, want: ?[]const u8) Pick {
    assert(plots.len > 0);
    if (!readsWave(prog)) return .{ .plot = &plots[plots.len - 1], .count = 1 };
    const op = wave.calc.opDataset(plots);
    var out: Pick = .{ .plot = null, .count = 0 };
    for (plots, 0..) |*p, k| {
        if (want) |w| if (!isPlot(plots, k, w)) continue;
        if ((want == null and p == op) or !hasAll(prog, p)) continue;
        if (out.plot == null) out.plot = p;
        out.count += 1;
    }
    if (out.plot == null and want == null) if (op) |p| {
        if (hasAll(prog, p)) return .{ .plot = p, .count = 1 };
    };
    assert((out.plot == null) == (out.count == 0));
    return out;
}

/// Whether plot `k` is the one called `want`: its name or the start of it, any case (`ac`, `tran`,
/// `op`), or its place in waves.list.
pub fn isPlot(plots: []const RawPlot, k: usize, want: []const u8) bool {
    assert(k < plots.len);
    if (want.len > 0 and std.ascii.startsWithIgnoreCase(plots[k].name, want)) return true;
    return (std.fmt.parseInt(usize, want, 10) catch return false) == k;
}

/// `0 AC Analysis, 1 Transient Analysis`: the plots `prog` could be read from (every one when
/// null).
pub fn namesOf(
    a: Allocator,
    plots: []const RawPlot,
    prog: ?*const expr.Program,
    want: ?[]const u8,
) Allocator.Error![]const u8 {
    const op = wave.calc.opDataset(plots);
    var out: std.ArrayList(u8) = .empty;
    for (plots, 0..) |*p, k| {
        if (want) |w| if (!isPlot(plots, k, w)) continue;
        if (prog) |x| if ((want == null and p == op) or !hasAll(x, p)) continue;
        try out.print(a, "{s}{d} {s}", .{ if (out.items.len > 0) ", " else "", k, p.name });
    }
    return out.items;
}

/// Whether `prog` reads a wave or its axis (an op() value is none).
pub fn readsWave(prog: *const expr.Program) bool {
    for (0..prog.signalCount()) |k| if (prog.signal(k).kind != .op) return true;
    for (prog.ops) |o| if (o.kind == .axis) return true;
    return false;
}

/// The first wave `prog` reads, `v(out)`.
pub fn waveOf(a: Allocator, prog: *const expr.Program) Allocator.Error![]const u8 {
    for (0..prog.signalCount()) |k| {
        const s = prog.signal(k);
        if (s.kind != .op) return std.fmt.allocPrint(a, "{t}({s})", .{ s.kind, s.name });
    }
    return "x()";
}

/// Whether `p` has every wave `prog` reads.
pub fn hasAll(prog: *const expr.Program, p: *const RawPlot) bool {
    assert(prog.mode == .calc);
    assert(p.vars.len > 0);
    for (0..prog.signalCount()) |k| {
        const s = prog.signal(k);
        if (s.kind != .op and p.findSignal(s.kind, s.name) == null) return false;
    }
    return true;
}

const column_msg = "is a column of {d} points; reduce it to one number (at, avg, ymax, cross, …)";

fn evalOutput(
    a: Allocator,
    prog: *const expr.Program,
    plot: *const RawPlot,
    ops: []const f64,
    look: Lookup,
    s: *expr.Scratch,
) !num.Res(f64) {
    assert(plot.vars.len > 0);
    var d = expr.Diag.init(a);
    const res = wave.calc.eval(prog, plot, ops, look, s, &d) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Expr => return .{ .err = try std.fmt.allocPrint(a, "{f}", .{d}) },
    };
    const x: f64 = switch (res) {
        .scalar => |v| switch (v) {
            .num => |x| x,
            .int => |n| @floatFromInt(n),
            else => return .{ .err = try std.fmt.allocPrint(
                a,
                "is not a number: {s}",
                .{try num.valueDebug(a, v)},
            ) },
        },
        .column => |c| if (c.re.len == 1 and c.im.len == 0) c.re[0] else return .{
            .err = try std.fmt.allocPrint(a, column_msg, .{c.re.len}),
        },
    };
    assert(std.math.isFinite(x));
    return .{ .ok = x };
}

test "op vectors count only under their exact name, never as ngspice's v(@…)" {
    const gpa = std.testing.allocator;
    // What ngspice 45 writes for `.save all` + `.save @mm1[gm] @mm1[id] @mm1[foo]` (`foo`
    // unknown to the device).
    const raw = "Title: t\nPlotname: Operating Point\nFlags: real\nNo. Variables: 4\n" ++
        "No. Points: 1\nVariables:\n 0 v(out) voltage\n 1 @mm1[gm] notype\n" ++
        " 2 i(@mm1[id]) current\n 3 v(@mm1[foo]) voltage\nValues:\n0 1.8\n 8e-05\n" ++
        " 1.6e-05\n 0\n";
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var d = wave.Diag.init(arena.allocator());
    var plots = try wave.parseRaw(gpa, raw, &d);
    defer wave.freePlots(gpa, &plots);
    const p = &plots.items[0];
    try std.testing.expectEqual(@as(?f64, 8e-05), opVector(p, "@mm1[gm]"));
    try std.testing.expectEqual(@as(?f64, 8e-05), opVector(p, "@MM1[GM]"));
    try std.testing.expectEqual(@as(?f64, 1.6e-05), opVector(p, "@mm1[id]"));
    try std.testing.expectEqual(@as(?f64, null), opVector(p, "@mm1[foo]"));
    try std.testing.expectEqual(@as(?f64, null), opVector(p, "@mm1[vth]"));
    // wave's lookup reads the voltage form: the case this guards.
    try std.testing.expectEqual(@as(?f64, 0), wave.calc.opValue(p, "@mm1[foo]"));
}
