//! `waves.measure`: expressions over one job's waves, each evaluated as a bench output would be
//! (`run_entity.record`), a value with its unit or a typed error. One call reads the raw file once.
//! A wave that more than one analysis has is never guessed at: without `plot` it is an error that
//! names the plots.
//!
//! Error kinds: `bad_args` (the expression does not compile), `not_found` (a signal or name the
//! run has not), `ambiguous` (the wave is in several plots), `no_value` (nothing to answer: no
//! crossing, a column where one number is wanted).
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in the call's arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const expr = @import("../../../entity/expr/expr.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const run_entity = @import("../../../entity/run/run.zig");
const wave = @import("../../../entity/wave/wave.zig");
const call_mod = @import("call.zig");
const netlist = @import("netlist.zig");
const recompute = @import("recompute/recompute.zig");
const runs = @import("recompute/runs.zig");
const nearest = @import("nearest.zig");
const waves = @import("waves.zig");
const Reply = call_mod.Reply;
const Args = toolcenter.Args;
const Program = expr.Program;
const Out = std.ArrayList(u8);

/// Expressions one call measures.
pub const EXPRS_MAX = 16;

/// Why an expression has no value.
const Kind = enum { bad_args, not_found, ambiguous, no_value };
const Failed = struct { kind: Kind, why: []const u8 };

/// One expression's answer.
const Answer = union(enum) { value: struct { x: f64, unit: ?[]const u8 }, failed: Failed };

/// One expression asked for, and its program when it compiles.
const Asked = struct { src: []const u8, prog: union(enum) { ok: Program, failed: Failed } };

/// What `waves.measure`'s doc names as a function: `cross` and `(y,level,edge?,n?)`.
pub const Signature = struct { name: []const u8, args: []const u8 };

/// Every function of `waves.measure`'s doc (`avg|rms(y)` is two), in its order: the doc is the
/// one list, and a test keeps it equal to the evaluator's table.
pub fn signatures(a: Allocator) Allocator.Error![]const Signature {
    const doc = toolcenter.table.lookup("waves.measure").?.doc;
    var out: std.ArrayList(Signature) = .empty;
    var words = std.mem.tokenizeAny(u8, doc[std.mem.indexOf(u8, doc, "Functions").?..], " \n");
    while (words.next()) |raw| {
        const w = std.mem.trimEnd(u8, raw, ".,;");
        const open = std.mem.indexOfScalar(u8, w, '(') orelse continue;
        if (w[w.len - 1] != ')' or open == 0) continue;
        var names = std.mem.splitScalar(u8, w[0..open], '|');
        while (names.next()) |n| try out.append(a, .{ .name = n, .args = w[open..] });
    }
    assert(out.items.len > 0);
    return out.items;
}

/// Compile error `e`; an unknown function's with the nearest ones and every
/// signature.
fn explain(a: Allocator, e: []const u8) Allocator.Error![]const u8 {
    assert(e.len > 0);
    var out: Out = .empty;
    try out.appendSlice(a, e);
    const head = "unknown function `";
    const at = (std.mem.indexOf(u8, e, head) orelse return out.items) + head.len;
    const end = std.mem.indexOfScalarPos(u8, e, at, '`') orelse return out.items;
    const all = try signatures(a);
    const texts = try a.alloc([]const u8, all.len);
    const names = try a.alloc([]const u8, all.len);
    for (all, texts, names) |s, *x, *n| {
        n.* = s.name;
        x.* = try std.fmt.allocPrint(a, "{s}{s}", .{ s.name, s.args });
    }
    var buf: [nearest.SHOWN]usize = undefined;
    for (nearest.find(e[at..end], names, &buf), 0..) |k, i| {
        try out.print(a, "{s}{s}", .{ if (i == 0) "; nearest: " else ", ", texts[k] });
    }
    try out.print(a, ". Functions: {s}", .{try std.mem.join(a, " ", texts)});
    return out.items;
}

/// `waves.measure` on job `j` of saved run `r`: `exprs`, or the one `expr`.
pub fn run(
    rc: *const recompute.Rc,
    a: Allocator,
    bench: []const u8,
    r: *const runs.Saved,
    j: u32,
    args: Args,
) !Reply {
    assert(j < r.jobs.len());
    const many = try netlist.strs(a, args, "exprs");
    const one = args.optStr("expr");
    if ((one == null) == (many.len == 0) or many.len > EXPRS_MAX) {
        return .{ .err = try std.fmt.allocPrint(a, "waves.measure: give `exprs` (1 to {d}) or " ++
            "one `expr`", .{EXPRS_MAX}) };
    }
    const asked = try compile(a, if (one) |x| try a.dupe([]const u8, &.{x}) else many);
    if (r.jobs.state.items[j] != .done) return .{ .err = try std.fmt.allocPrint(a, "waves." ++
        "measure: job {d} is {s}", .{ j, r.jobs.state.items[j].asStr() }) };
    const plots = try runs.rawOf(rc, r.dir, j) orelse return .{ .err = try std.fmt.allocPrint(
        a,
        "waves.measure: job {d} has no readable raw file",
        .{j},
    ) };
    const want = args.optStr("plot");
    if (want) |w| if (try noPlot(a, plots, w)) |why| return .{ .err = why };
    const res = try tables(rc, a, bench, r, j, asked);
    const answers = try a.alloc(Answer, asked.len);
    for (asked, answers) |*x, *o| o.* = switch (x.prog) {
        .failed => |f| .{ .failed = f },
        .ok => |*p| try answer(a, &res, j, p, plots, want),
    };
    if (one) |src| return single(a, src, j, answers[0]);
    var out: Out = .empty;
    try out.appendSlice(a, "{\"bench\":");
    try json.writeStr(bench, a, &out);
    try out.appendSlice(a, ",\"run\":");
    try json.writeStr(try runs.idOf(rc, r.dir), a, &out);
    try out.print(a, ",\"job\":{d}", .{j});
    if (want) |w| for (plots, 0..) |*p, k| {
        if (!waves.isPlot(plots, k, w)) continue;
        try out.appendSlice(a, ",\"plot\":");
        try json.writeStr(p.name, a, &out);
        break;
    };
    try out.appendSlice(a, ",\"values\":[");
    for (asked, answers, 0..) |*x, got, i| {
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"expr\":");
        try json.writeStr(x.src, a, &out);
        switch (got) {
            .value => |v| try value(a, &out, v.x, v.unit),
            .failed => |f| {
                try out.print(a, ",\"error\":{{\"kind\":\"{t}\",\"message\":", .{f.kind});
                try json.writeStr(f.why, a, &out);
                try out.append(a, '}');
            },
        }
        try out.append(a, '}');
    }
    try out.appendSlice(a, "]}");
    return .{ .done = out.items };
}

fn value(a: Allocator, out: *Out, x: f64, unit: ?[]const u8) Allocator.Error!void {
    try out.appendSlice(a, ",\"value\":");
    try waves.num(a, out, x);
    try out.appendSlice(a, ",\"unit\":");
    if (unit) |u| try json.writeStr(u, a, out) else try out.appendSlice(a, "null");
}

/// The one-expression form: its value, or the tool's error.
fn single(a: Allocator, src: []const u8, j: u32, got: Answer) Allocator.Error!Reply {
    assert(src.len > 0);
    if (got == .failed) return .{ .err = try std.fmt.allocPrint(a, "waves.measure: {s}", .{
        got.failed.why,
    }) };
    var out: Out = .empty;
    try out.appendSlice(a, "{\"expr\":");
    try json.writeStr(src, a, &out);
    try out.print(a, ",\"job\":{d}", .{j});
    try value(a, &out, got.value.x, got.value.unit);
    try out.append(a, '}');
    return .{ .done = out.items };
}

fn compile(a: Allocator, srcs: []const []const u8) Allocator.Error![]const Asked {
    assert(srcs.len > 0);
    const out = try a.alloc(Asked, srcs.len);
    for (srcs, out) |src, *o| o.* = .{
        .src = src,
        .prog = switch (try run_entity.plan.compile(a, src, .calc)) {
            .ok => |p| .{ .ok = p },
            .err => |e| .{ .failed = .{ .kind = .bad_args, .why = try explain(a, e) } },
        },
    };
    return out;
}

/// The tables the expressions are evaluated with: job `j`'s vars and the device vector of each
/// op() they read.
fn tables(
    rc: *const recompute.Rc,
    a: Allocator,
    bench: []const u8,
    r: *const runs.Saved,
    j: u32,
    asked: []const Asked,
) !run_entity.Results {
    var outputs: std.ArrayList(run_entity.plan.Output) = .empty;
    for (asked) |x| if (x.prog == .ok) {
        try outputs.append(a, .{ .name = "measure", .src = x.src, .prog = x.prog.ok });
    };
    var plan = r.plan;
    plan.outputs = outputs.items;
    plan.specs = &.{};
    var res = try run_entity.Results.init(a, &plan, r.now.design);
    try res.ensure(a, j);
    for (res.vars, 0..) |n, k| {
        const at = run_entity.Results.find(r.now.vars, n) orelse continue;
        if (r.now.varValue(j, @intCast(at))) |x| res.setVar(j, k, x);
    }
    var js = r.jobs;
    if (res.ops.len > 0) try runs.resolveOps(rc, bench, r.dir, &js, &res, j);
    return res;
}

/// `prog` on `plots`, or on the one called `want`.
fn answer(
    a: Allocator,
    res: *const run_entity.Results,
    j: u32,
    prog: *const Program,
    plots: []const wave.RawPlot,
    want: ?[]const u8,
) !Answer {
    const use = switch (try plotsFor(a, prog, plots, want)) {
        .ok => |x| x,
        .failed => |f| return .{ .failed = f },
    };
    const got = try run_entity.record.evaluate(res, a, j, prog, use);
    switch (got.value) {
        .ok => |x| {
            var buf: [expr.unit.text_max]u8 = undefined;
            const unit = got.unit.text(&buf);
            return .{ .value = .{ .x = x, .unit = if (unit) |u| try a.dupe(u8, u) else null } };
        },
        .err => |e| {
            const missing = std.mem.startsWith(u8, e, "X004") or std.mem.startsWith(u8, e, "X006");
            return .{ .failed = .{ .kind = if (missing) .not_found else .no_value, .why = e } };
        },
    }
}

/// The plots `prog` is evaluated on: the operating point its op() values come from, and the one
/// analysis with its waves.
fn plotsFor(
    a: Allocator,
    prog: *const Program,
    plots: []const wave.RawPlot,
    want: ?[]const u8,
) Allocator.Error!union(enum) { ok: []const wave.RawPlot, failed: Failed } {
    assert(plots.len > 0);
    const record = run_entity.record;
    if (!record.readsWave(prog)) return .{ .ok = plots };
    const got = record.pick(prog, plots, want);
    if (got.count > 1) return .{ .failed = .{
        .kind = .ambiguous,
        .why = try std.fmt.allocPrint(a, "{s} is in {d} plots: name one in `plot`, by name or " ++
            "number: {s}", .{
            try record.waveOf(a, prog), got.count, try record.namesOf(a, plots, prog, want),
        }),
    } };
    const plot = got.plot orelse {
        if (want == null) return .{ .ok = plots }; // none has it: the evaluator says which
        return .{ .failed = .{
            .kind = .not_found,
            .why = try std.fmt.allocPrint(a, "plot `{s}` has not every wave of it ({s}): " ++
                "waves.list lists them", .{ want.?, try record.waveOf(a, prog) }),
        } };
    };
    const at = wave.calc.opDataset(plots) orelse plot;
    if (at == plot) return .{ .ok = plot[0..1] };
    return .{ .ok = try a.dupe(wave.RawPlot, &.{ at.*, plot.* }) };
}

/// Why no plot is called `want`, with those there are; null when one is.
fn noPlot(a: Allocator, plots: []const wave.RawPlot, want: []const u8) Allocator.Error!?[]const u8 {
    assert(plots.len > 0);
    var out: Out = .empty;
    try out.print(a, "waves.measure: no plot `{s}`: it has", .{want});
    for (plots, 0..) |p, k| {
        if (waves.isPlot(plots, k, want)) return null;
        try out.print(a, "{s} {d} {s}", .{ if (k > 0) "," else "", k, p.name });
    }
    return out.items;
}
