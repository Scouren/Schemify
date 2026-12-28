//! `sim.optimize`: the search of a bench's `optimize` record over the job table (`jobs.zig` steps
//! it a frame at a time), and its answer. A device in triode is a constraint of every search whose
//! bench asks for an operating point, with the bench's declared exceptions (`op_region.zig`); a
//! point is staged only when it is feasible: every spec met and the region checked. The answer says
//! which spec binds, which bounds were hit, when the search last got better and what each var did
//! to the score (`run_entity.opt_report`).
//!
//! With `vary` the vars are sizes of a cell (`sizes.zig`): the record is one the app wrote into the
//! private copy, other benches and the area count too, and the best sizes are staged on the cell.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per candidate, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const run_entity = @import("../../../entity/run/run.zig");
const call_mod = @import("call.zig");
const jobs = @import("jobs.zig");
const gate_state = @import("gate_state.zig");
const op_region = @import("op_region.zig");
const ports = @import("ports.zig");
const recompute = @import("recompute/recompute.zig");
const reply = @import("reply.zig");
const sizes = @import("sizes.zig");
const spec_rows = @import("spec_rows.zig");
const waves = @import("waves.zig");
const run_mod = @import("../../run/run.zig");
const Harness = call_mod.Harness;
const Out = std.ArrayList(u8);
const report = run_entity.opt_report;
const Region = run_entity.opt_run.Region;
const NO_SPEC = run_entity.opt_run.NO_SPEC;

/// Binds the bench's optimize record `named` (its first when null), or the one of its sizes, to
/// the run and starts what else is run; why not, or null.
pub fn bind(
    h: *Harness,
    ja: Allocator,
    s: *jobs.Sim,
    named: ?[]const u8,
    sim: ports.Sim,
) Allocator.Error!?[]const u8 {
    const plan = &s.run.plan;
    assert(s.opt == null);
    if (s.sizes) |x| {
        if (try openSizes(h, ja, s, x)) |why| return why;
        const why = try x.start(h, ja, s, sim) orelse return null;
        x.deinit(h.gpa);
        s.opt.?.deinit(h.gpa);
        s.opt = null;
        return why;
    }
    if (plan.optimizes.len == 0) return "the bench has no optimize record (add one with " ++
        "edit.stage: `insert optimize <name>` with algo, goal, vary and budget)";
    const name = try ja.dupe(u8, named orelse plan.optimizes[0].name);
    var perr: run_entity.PlanError = .{};
    s.opt = run_entity.OptRun.init(h.gpa, ja, plan, name, .{}, &perr) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Plan => return try std.fmt.allocPrint(ja, "{s}: {s}", .{ perr.record, perr.detail }),
    };
    s.opt_name = name;
    return null;
}

/// The search over sizes `x` of started run `s`; why not, or null.
fn openSizes(
    h: *Harness,
    ja: Allocator,
    s: *jobs.Sim,
    x: *const sizes.Sizes,
) Allocator.Error!?[]const u8 {
    assert(x.over.record.len > 0);
    const how: run_entity.opt_run.Options = .{ .sizes = true, .enough = x.margin };
    const name = x.over.record;
    var perr: run_entity.PlanError = .{};
    s.opt = run_entity.OptRun.init(h.gpa, ja, &s.run.plan, name, how, &perr) catch |e|
        switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Plan => return perr.detail,
        };
    s.opt_name = "sizes";
    return null;
}

/// The optimizer's part of a frame: checks and tells the finished candidate and submits the next
/// one's jobs. Why the search failed, or null.
pub fn step(h: *Harness, job: *jobs.Job) Allocator.Error!?[]const u8 {
    assert(job.work == .sim);
    const s = &job.work.sim;
    const o = &(s.opt orelse return null);
    var arena: std.heap.ArenaAllocator = .init(h.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var perr: run_entity.PlanError = .{};
    const r = &s.run;
    if (o.finished(&r.jobs)) |p| {
        if (s.sizes) |x| {
            if (!x.finished()) return null;
            if (try beside(h, a, job, x, p)) |why| return why;
        } else o.region = try regionOf(h, a, job, whereOf(s), try firsts(a, o, p));
    }
    const pushed = o.step(.{
        .gpa = h.gpa,
        .a = a,
        .plan = &r.plan,
        .jobs = &r.jobs,
        .err = &perr,
    }, &r.results) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Plan => return try std.fmt.allocPrint(job.arena.allocator(), "optimize: {s}: {s}", .{
            perr.record, perr.detail,
        }),
    };
    const c = pushed orelse return null;
    if (s.sizes) |x| x.push(h.gpa, r, c[0], &perr) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try std.fmt.allocPrint(job.arena.allocator(), "optimize: {t} {s}", .{
            e, perr.detail,
        }),
    };
    _ = r.submitNext(h.gpa, s.design, c[1] - c[0]) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return @errorName(e),
    };
    return null;
}

/// What the candidate of jobs `p` is in the other benches and the area: its region and its least
/// slack there. Why the search cannot go on, or null.
fn beside(
    h: *Harness,
    a: Allocator,
    job: *jobs.Job,
    x: *const sizes.Sizes,
    p: [2]u32,
) Allocator.Error!?[]const u8 {
    const s = &job.work.sim;
    const o = &s.opt.?;
    const k = o.opt.evaluationCount();
    assert(x.finished());
    const um2 = if (x.area_max == null) null else try sizes.area(h, a, s, p[0]) orelse
        return "`area_max`: the cells have no gate whose W and L are known";
    o.outside = try x.outside(a, job.arena.allocator(), k, um2);
    o.region = try regionOf(h, a, job, whereOf(s), try firsts(a, o, p));
    for (x.sides.items) |*i| {
        const each: u32 = @intCast(i.over.corners.len);
        const which = try a.alloc(u32, @min(each, op_region.JOBS_MAX));
        for (which, 0..) |*w, n| w.* = k * each + @as(u32, @intCast(n));
        const at: Where = .{ .rel = i.rel, .run = &i.run, .design = i.design };
        const got = try regionOf(h, a, job, at, which);
        if (graver(got, o.region)) o.region = got;
    }
    return null;
}

/// Whether `x` weighs more than `y`: triode, the deeper first, then unmeasured, then ok.
fn graver(x: Region, y: Region) bool {
    const rank = struct {
        fn of(r: Region) u8 {
            return switch (r.state) {
                .unchecked => 0,
                .ok => 1,
                .unmeasured => 2,
                .triode => 3,
            };
        }
    }.of;
    if (rank(x) != rank(y)) return rank(x) > rank(y);
    return x.depth > y.depth;
}

/// A bench whose operating region is asked.
const Where = struct {
    rel: []const u8,
    run: *const run_mod.Run,
    design: run_mod.prepare.Design,
};

fn whereOf(s: *const jobs.Sim) Where {
    return .{ .rel = s.rel, .run = &s.run, .design = s.design };
}

/// One job of each config and corner of the candidate of jobs `p`.
fn firsts(a: Allocator, o: *const run_entity.OptRun, p: [2]u32) Allocator.Error![]const u32 {
    assert(p[1] - p[0] == o.jobsPerCandidate());
    const each = o.jobsPerCandidate() / @as(u32, @intCast(o.points.len));
    const which = try a.alloc(u32, @min(o.points.len, op_region.JOBS_MAX));
    for (which, 0..) |*w, k| w.* = p[0] + @as(u32, @intCast(k)) * each;
    return which;
}

/// The operating region of the design of jobs `which` of bench `at`; `why` is in the job's arena.
/// Not checked when the bench asks for no operating point or the simulator saves no device.
fn regionOf(
    h: *Harness,
    a: Allocator,
    job: *jobs.Job,
    at: Where,
    which: []const u32,
) Allocator.Error!Region {
    const s = &job.work.sim;
    const p = at.design.project;
    const text = try p.doc(at.design.top).?.canonical(a);
    const cfg = &at.run.runner.cfg;
    assert(cfg.dir.len > h.ports.root.len);
    if (!op_region.asked(text) or !run_mod.op_save.supports(cfg.sim)) return .{};
    const rc = recompute.ofBench(h, a, at.rel);
    const from: op_region.From = .{
        .rel = at.rel,
        .jobs = &at.run.jobs,
        .dir = std.mem.trimStart(u8, cfg.dir[h.ports.root.len..], "/"),
        .design = at.design,
    };
    const points = try op_region.collect(&rc, from, which);
    const excepted = try op_region.exceptions(a, text);
    const got = try op_region.of(a, points, null, excepted) orelse return .{};
    const ja = job.arena.allocator();
    return switch (got.row.verdict) {
        .pass => .{ .state = .ok },
        .fail => .{ .state = .triode, .depth = @max(-(got.row.worst orelse 0), 0) },
        .unmeasured => blk: {
            if (s.opt_region.len == 0) s.opt_region = try ja.dupe(u8, got.row.why);
            break :blk .{ .state = .unmeasured, .why = s.opt_region };
        },
    };
}

/// The task's answer, and the best feasible point as one staged edit of the bench (`set_field var`
/// per varied var), or of each cell whose sizes were varied. Without a feasible one it says so,
/// gives the closest, and stages nothing.
pub fn result(h: *Harness, a: Allocator, s: *const jobs.Sim) Allocator.Error![]const u8 {
    const o = &s.opt.?;
    const n = o.opt.evaluationCount();
    assert(n == o.checks.items.len);
    var out: Out = .empty;
    try out.append(a, '{');
    if (s.sizes) |x| {
        try x.what(a, s, &out);
        try jobs.notSimulated(h, a, &out);
    } else {
        try jobs.what(h, a, s, &out);
        try reply.field(a, &out, "record", s.opt_name);
    }
    try out.print(a, ",\"evaluations\":{d},\"best\":", .{n});
    const top = o.bestFeasible() orelse closest(o) orelse {
        try out.appendSlice(a, "null,\"feasible\":false,\"staged\":false,\"note\":\"no " ++
            "candidate measured");
        if (s.sizes) |x| {
            try out.appendSlice(a, ": specs is the first one's\"");
            if (n > 0) try x.measured(a, s, 0, null, &out);
            try out.append(a, '}');
        } else try out.appendSlice(a, ": sim.log and results.read say why\"}");
        return out.items;
    };
    const e = o.opt.eval(top).?;
    const c = o.checks.items[top];
    var ops: Out = .empty;
    try out.appendSlice(a, "{\"score\":");
    try waves.num(a, &out, e.score);
    try out.appendSlice(a, ",\"vars\":{");
    const at = try a.alloc([]const u8, e.params.len);
    for (o.opt.params, e.params, at, 0..) |p, v, *text, i| {
        text.* = try sizes.written(a, p, p.value(v));
        if (s.sizes == null) try ops.print(a, "set_field var {s} 1 {s}\n", .{ p.name, text.* });
        if (i > 0) try out.append(a, ',');
        try json.writeStr(nameOf(s, p.name), a, &out);
        try out.append(a, ':');
        try json.writeStr(text.*, a, &out);
    }
    try out.print(a, "}}}},\"feasible\":{}", .{c.feasible});
    if (s.sizes) |x| {
        const um2 = if (x.area_max != null) try sizes.area(h, a, s, o.evalJob(top)) else null;
        try x.measured(a, s, top, um2, &out);
    }
    try bounds(a, s, e.params, &out);
    try binding(a, s, c, &out);
    try out.print(a, ",\"improved_at\":{d}", .{(report.improvedAt(&o.opt) orelse top) + 1});
    try impact(a, s, &out);
    try regions(a, s, &out);
    if (c.feasible) try stage(h, a, s, e.params, at, ops.items, &out) else {
        try reply.field(a, &out, "note", try infeasible(a, s, c, n));
        try out.appendSlice(a, ",\"staged\":false");
    }
    try out.append(a, '}');
    return out.items;
}

/// `,"staged"`: the feasible point `params`, written as `at`, becomes an edit: `ops` of the bench,
/// or the cells' sizes when they were varied.
// tidy: allow(too-many-parameters) the point three ways, and where the answer goes
fn stage(
    h: *Harness,
    a: Allocator,
    s: *const jobs.Sim,
    params: []const f64,
    at: []const []const u8,
    ops: []const u8,
    out: *Out,
) Allocator.Error!void {
    assert(params.len == at.len);
    const o = &s.opt.?;
    if (s.sizes) |x| {
        if (x.unchanged(o, params)) {
            try reply.field(a, out, "note", "the sizes as they are meet every limit");
            return out.appendSlice(a, ",\"staged\":false");
        }
        const spare = o.checks.items[o.bestFeasible().?].slack;
        if (spare < x.margin) {
            const pct = .{ waves.short(100 * spare, 3), waves.short(100 * x.margin, 3) };
            try reply.field(a, out, "note", try std.fmt.allocPrint(a, "every limit is met with " ++
                "{d} % to spare, not the {d} % asked: more budget, or other sizes", pct));
        }
    }
    const said = "optimize {s}: best of {d} evaluations";
    const what = try std.fmt.allocPrint(a, said, .{ s.opt_name, o.opt.evaluationCount() });
    const why: ?[]const u8 = if (s.sizes) |x|
        try x.stage(h, a, at, what)
    else if (h.ports.stage) |port|
        try port.run(port.ctx, s.rel, ops, try gate_state.label(h, a, s.rel, what))
    else
        "no editor to stage into";
    try out.print(a, ",\"staged\":{}", .{why == null});
    if (s.sizes != null and why == null) try reply.field(a, out, "next", "sim.run each bench: " ++
        "a search is no run of it");
    if (why) |w| try reply.field(a, out, "why", w);
}

/// The measured candidate nearest to feasible: out of triode before in it, then the largest slack.
fn closest(o: *const run_entity.OptRun) ?u32 {
    const none = report.improvedAt(&o.opt) orelse return null;
    var top = none;
    for (o.checks.items, 0..) |c, k| {
        const was = o.checks.items[top];
        if (o.opt.eval(@intCast(k)).?.score >= run_entity.optimizer.UNEVALUATED) continue;
        const dry = c.region != .triode;
        if (dry == (was.region != .triode)) {
            if (!dry or c.slack <= was.slack) continue; // in triode: the search's own best
        } else if (!dry) continue;
        top = @intCast(k);
    }
    return top;
}

/// `,"bound_hits"`: the vars of the point that sit on a bound, and which.
fn bounds(
    a: Allocator,
    s: *const jobs.Sim,
    at: []const f64,
    out: *Out,
) Allocator.Error!void {
    const o = &s.opt.?;
    try out.appendSlice(a, ",\"bound_hits\":{");
    var n: usize = 0;
    for (o.opt.params, at) |p, v| {
        const side = report.sideOf(p, v);
        if (side == .none) continue;
        if (n > 0) try out.append(a, ',');
        n += 1;
        try json.writeStr(nameOf(s, p.name), a, out);
        try out.print(a, ":\"{t}\"", .{side});
    }
    try out.append(a, '}');
}

/// `,"binding"`: the spec with the least normalized slack at the point, null without a spec.
fn binding(
    a: Allocator,
    s: *const jobs.Sim,
    c: run_entity.opt_run.Check,
    out: *Out,
) Allocator.Error!void {
    const name = specOf(s, c) orelse return out.appendSlice(a, ",\"binding\":null");
    try out.appendSlice(a, ",\"binding\":{\"spec\":");
    try json.writeStr(name, a, out);
    try spec_rows.number(a, out, "slack", c.slack);
    try out.append(a, '}');
}

/// What the least slack of `c` belongs to; null without a spec.
fn specOf(s: *const jobs.Sim, c: run_entity.opt_run.Check) ?[]const u8 {
    if (c.outside.len > 0) return c.outside;
    if (c.spec == NO_SPEC) return null;
    const plan = &s.run.plan;
    assert(c.spec < plan.specs.len);
    return plan.outputs[plan.specs[c.spec].output].name;
}

/// Var `name` as the answer says it: a size by its cell and devices.
fn nameOf(s: *const jobs.Sim, name: []const u8) []const u8 {
    return if (s.sizes) |x| x.label(name) else name;
}

/// `,"impact"`: each var's rank correlation with the score, the strongest first.
fn impact(a: Allocator, s: *const jobs.Sim, out: *Out) Allocator.Error!void {
    const o = &s.opt.?;
    const got = try report.impact(a, &o.opt);
    assert(got.len == o.opt.params.len);
    const order = try a.alloc(u32, got.len);
    for (order, 0..) |*x, k| x.* = @intCast(k);
    std.mem.sort(u32, order, got, struct {
        fn less(v: []const ?f64, i: u32, j: u32) bool {
            return @abs(v[i] orelse 0) > @abs(v[j] orelse 0);
        }
    }.less);
    try out.appendSlice(a, ",\"impact\":[");
    for (order, 0..) |k, i| {
        try out.appendSlice(a, if (i > 0) ",{\"var\":" else "{\"var\":");
        try json.writeStr(nameOf(s, o.opt.params[k].name), a, out);
        try spec_rows.number(a, out, "score_rank_corr", got[k]);
        try out.append(a, '}');
    }
    try out.append(a, ']');
}

/// `,"region"`: how many candidates had a device in triode or unmeasured, or that none was checked.
fn regions(a: Allocator, s: *const jobs.Sim, out: *Out) Allocator.Error!void {
    const o = &s.opt.?;
    var counts: [std.enums.values(Region.State).len]u32 = @splat(0);
    for (o.checks.items) |c| counts[@backingInt(c.region)] += 1;
    const n = o.checks.items.len;
    const none = "not checked: the bench has no `.op` (or no MOS device, or the simulator " ++
        "saves none)";
    if (counts[@backingInt(Region.State.unchecked)] == n) {
        return reply.field(a, out, "region", none);
    }
    try out.print(a, ",\"region\":{{\"triode\":{d},\"unmeasured\":{d},\"ok\":{d}", .{
        counts[@backingInt(Region.State.triode)],
        counts[@backingInt(Region.State.unmeasured)],
        counts[@backingInt(Region.State.ok)],
    });
    if (s.opt_region.len > 0) try reply.field(a, out, "why", s.opt_region);
    try out.append(a, '}');
}

/// Why no candidate is feasible, the closest one's reason.
fn infeasible(
    a: Allocator,
    s: *const jobs.Sim,
    c: run_entity.opt_run.Check,
    n: u32,
) Allocator.Error![]const u8 {
    assert(!c.feasible);
    var out: Out = .empty;
    try out.print(a, "infeasible: none of {d} candidates met every constraint, so nothing is " ++
        "staged; at the closest", .{n});
    switch (c.region) {
        .triode => try out.appendSlice(a, " a device is in triode (declare one meant to be " ++
            "with `*@ triode <inst>` in the bench)"),
        .unmeasured => try out.print(a, " the region of a device is not known: {s}", .{
            s.opt_region,
        }),
        .ok, .unchecked => if (specOf(s, c)) |name| {
            if (std.math.isFinite(c.slack)) {
                const pct = waves.short(-100 * c.slack, 3);
                try out.print(a, " spec {s} misses by {d} %", .{ name, pct });
            } else try out.print(a, " spec {s} has no measurement", .{name});
            try out.appendSlice(a, if (s.sizes != null)
                ". That is no proof: vary more sizes, widen a range at its bound, raise `budget`"
            else
                ". If no size meets it, gate.infeasible asks the person");
        } else try out.appendSlice(a, " nothing was measured"),
    }
    return out.items;
}
