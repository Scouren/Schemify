//! A call that moves sizes of a cell (`vary`; `knobs.zig` makes them vars of the bench): in, the
//! arguments of `sim.sensitivity`, `sim.sweep` or `sim.optimize`; out, the view its run opens and
//! the names its sizes have there. A search also runs the other `benches` beside its own, one
//! candidate at a time, holds the gate area to `area_max`, and stages its best point on the cell
//! (`stage`): `sim_opt.zig` is the search, and asks this file for what its bench does not know.
//!
//! Invariants: no bench is edited, and nothing is saved of a search: its runs are in a staged
//! run's directory without a results file, the other benches' inside it. The sizes that are staged
//! are the numbers that were simulated.
//!
//! Contents: Sizes, points, begin, area, written.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call and candidate, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const elab = @import("../../../entity/elab/elab.zig");
const flat = @import("flat.zig");
const expr = @import("../../../entity/expr/expr.zig");
const json = @import("../../../entity/json/json.zig");
const platform = @import("../../platform/platform.zig");
const run_entity = @import("../../../entity/run/run.zig");
const run_mod = @import("../../run/run.zig");
const spines = @import("../../spines/spines.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const gate_state = @import("gate_state.zig");
const jobs = @import("jobs.zig");
const knobs_mod = @import("knobs.zig");
const ports = @import("ports.zig");
const reads = @import("reads.zig");
const reply = @import("reply.zig");
const run_record = @import("run_record.zig");
const spec_rows = @import("spec_rows.zig");
const view = @import("view.zig");
const waves = @import("waves.zig");
const Harness = call_mod.Harness;
const Knob = knobs_mod.Knob;
const Outside = run_entity.opt_run.Outside;
const Out = std.ArrayList(u8);
const Res = platform.Res;
const Extra = spines.load.Extra;
const inf = std.math.inf(f64);

/// Simulations a search takes at most when the call says nothing, and benches beside its own.
const BUDGET = 400;
const SIDES_MAX = 7;
/// Points of a sweep its answer lists.
const POINTS_SHOWN = 32;

/// Another bench of a search, run as it is for each candidate.
const Side = struct {
    rel: []const u8,
    over: knobs_mod.Over,
    opened: spines.open.Opened,
    design: run_mod.prepare.Design,
    run: run_mod.Run,

    /// The jobs of evaluation `k`.
    fn jobsOf(x: *const Side, k: u32) [2]u32 {
        const each: u32 = @intCast(x.over.corners.len);
        return .{ k * each, (k + 1) * each };
    }
};

/// A call's sizes, in its job's arena.
pub const Sizes = struct {
    knobs: []Knob,
    /// The bench's own view and names.
    over: knobs_mod.Over,
    /// A search: what it is held to besides its bench's specs.
    margin: f64 = 0,
    area_max: ?f64 = null,
    others: []const []const u8 = &.{},
    overs: []const knobs_mod.Over = &.{},
    sides: std.ArrayList(Side) = .empty,

    /// What a person reads for var `name`; `name` for one that is no size.
    pub fn label(x: *const Sizes, name: []const u8) []const u8 {
        assert(x.knobs.len == x.over.names.len);
        for (x.over.names, x.knobs) |n, *k| if (std.mem.eql(u8, n, name)) return k.label;
        return name;
    }

    /// Starts the other benches of search `s`, whose own run is started; why one does not.
    pub fn start(
        x: *Sizes,
        h: *Harness,
        ja: Allocator,
        s: *jobs.Sim,
        sim: ports.Sim,
    ) Allocator.Error!?[]const u8 {
        assert(x.sides.items.len == 0);
        const cfg = &s.run.runner.cfg;
        cfg.dir = try std.mem.concat(ja, u8, &.{ cfg.dir, "-sizes", run_record.STAGED });
        try x.sides.ensureTotalCapacityPrecise(ja, x.others.len);
        for (x.others, x.overs, 1..) |rel, over, n| {
            const ctx = h.ports.ctx.?;
            const root = h.ports.root;
            const abs = switch (try reads.resolve(h, ja, rel)) {
                .ok => |p| p,
                .err => |e| return e,
            };
            var o = switch (try spines.open.openFileOver(ctx, ja, root, abs, 0, over.files)) {
                .ok => |v| v,
                .io, .design => |e| return try said(ja, rel, e),
            };
            if (try startSide(h, ja, &o, sim, rel, abs, over, x)) |why| {
                o.deinit();
                return try said(ja, rel, why);
            }
            x.sides.items[n - 1].run.runner.cfg.dir =
                try std.fmt.allocPrint(ja, "{s}/bench{d}", .{ cfg.dir, n });
        }
        return null;
    }

    /// Frees the other benches' runs; their children are killed.
    pub fn deinit(x: *Sizes, gpa: Allocator) void {
        for (x.sides.items) |*i| {
            i.run.deinit(gpa);
            i.opened.deinit();
        }
        x.sides.clearRetainingCapacity();
    }

    /// Starts the other benches' jobs of the candidate that job `j` of `own` is of.
    pub fn push(
        x: *Sizes,
        gpa: Allocator,
        own: *const run_mod.Run,
        j: u32,
        err: *run_entity.PlanError,
    ) !void {
        const r = own.jobs.assignRange(j);
        assert(r[1] - r[0] == x.knobs.len);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        for (x.sides.items) |*i| {
            const assigns = try arena.allocator().alloc(run_entity.plan.Assignment, x.knobs.len);
            for (assigns, i.over.names, x.over.names) |*a, name, mine| {
                const value = for (r[0]..r[1]) |k| {
                    const got = own.jobs.assignment(@intCast(k));
                    if (std.mem.eql(u8, got.name, mine)) break got.value;
                } else unreachable; // every size is varied
                a.* = .{ .name = name, .value = value };
            }
            for (i.over.corners) |c| {
                _ = try i.run.jobs.push(gpa, .{ .corner = c, .assigns = assigns }, err);
            }
            _ = try i.run.submitNext(gpa, i.design, @intCast(i.over.corners.len));
        }
    }

    /// One frame of the other benches.
    pub fn poll(x: *Sizes) !void {
        for (x.sides.items) |*i| {
            try i.run.poll();
            i.run.finished.clearRetainingCapacity();
        }
    }

    /// Whether every job of the other benches ended.
    pub fn finished(x: *const Sizes) bool {
        for (x.sides.items) |*i| for (i.run.jobs.state.items) |state| {
            if (!state.finished()) return false;
        };
        return true;
    }

    /// Jobs the other benches have, and those that ended and failed.
    pub fn counts(x: *const Sizes) [3]usize {
        var out: [3]usize = @splat(0);
        for (x.sides.items) |*i| for (i.run.jobs.state.items) |state| {
            out[0] += 1;
            out[1] += @intFromBool(state.finished());
            out[2] += @intFromBool(state == .failed);
        };
        return out;
    }

    /// The least slack of evaluation `k` in the other benches and in the area (`um2` of it).
    pub fn outside(
        x: *const Sizes,
        a: Allocator,
        ja: Allocator,
        k: u32,
        um2: ?f64,
    ) !Outside {
        var out: Outside = .{};
        assert(x.finished());
        if (x.area_max) |most| {
            const slack = (most - um2.?) / most;
            out = .{ .slack = slack, .name = "area" };
        }
        for (x.sides.items) |*i| {
            const r = i.jobsOf(k);
            for (r[0]..r[1]) |j| for (i.run.plan.specs, 0..) |spec, n| {
                const done = i.run.jobs.state.items[j] == .done;
                const at: u32 = @intCast(j);
                const got = if (done) try run_entity.centering.slack(
                    a,
                    &i.run.plan,
                    &i.run.results,
                    at,
                    @intCast(n),
                ) else null;
                const slack = got orelse -inf;
                if (slack >= out.slack) continue;
                const name = i.run.plan.outputs[spec.output].name;
                out = .{
                    .slack = slack,
                    .name = try std.fmt.allocPrint(ja, "{s} ({s})", .{ name, i.rel }),
                };
            };
        }
        return out;
    }

    /// Whether `at` is the sizes the cells have.
    pub fn unchanged(x: *const Sizes, o: *const run_entity.OptRun, at: []const f64) bool {
        assert(at.len == x.knobs.len);
        for (o.opt.params, at, x.knobs) |p, v, *k| if (p.value(v) != k.value) return false;
        return true;
    }

    /// Stages size `at[i]` of each knob on its cell, one change a cell; why not, or null.
    pub fn stage(
        x: *const Sizes,
        h: *Harness,
        a: Allocator,
        at: []const []const u8,
        said_as: []const u8,
    ) Allocator.Error!?[]const u8 {
        assert(at.len == x.knobs.len);
        const port = h.ports.stage orelse return "no editor to stage into";
        for (x.knobs, 0..) |*k, i| {
            for (x.knobs[0..i]) |*o| {
                if (std.mem.eql(u8, o.abs, k.abs)) break;
            } else {
                var ops: Out = .empty;
                for (x.knobs, at) |*o, text| {
                    if (!std.mem.eql(u8, o.abs, k.abs)) continue;
                    for (o.set) |op| try ops.print(a, "{s} {s}\n", .{ op, text });
                }
                const name = try gate_state.label(h, a, k.cell, said_as);
                if (try port.run(port.ctx, k.cell, ops.items, name)) |why| return why;
            }
        }
        return null;
    }

    /// `"benches":[…],"simulations":n` of a search.
    pub fn what(x: *const Sizes, a: Allocator, s: *const jobs.Sim, out: *Out) !void {
        const list = try a.alloc([]const u8, x.sides.items.len + 1);
        list[0] = s.rel;
        for (list[1..], x.others) |*l, rel| l.* = rel;
        try out.appendSlice(a, "\"benches\":");
        try reply.writeStrs(a, out, list);
        try out.print(a, ",\"simulations\":{d}", .{s.run.jobs.len() + x.counts()[0]});
    }

    /// `,"specs":[…]` of evaluation `k`, each bench's rows as `sim.run` gives them, and the area.
    pub fn measured(
        x: *const Sizes,
        a: Allocator,
        s: *const jobs.Sim,
        k: u32,
        um2: ?f64,
        out: *Out,
    ) !void {
        const first = s.opt.?.evalJob(k);
        const own = [2]u32{ first, first + s.opt.?.jobsPerCandidate() };
        try out.appendSlice(a, ",\"specs\":[");
        try rowsOf(a, s.rel, &s.run, own, out);
        for (x.sides.items) |*i| {
            try out.append(a, ',');
            try rowsOf(a, i.rel, &i.run, i.jobsOf(k), out);
        }
        try out.append(a, ']');
        if (um2) |v| try spec_rows.number(a, out, "area_um2", v);
    }
};

/// `,"sizes":[…],"points":[…]` of settled sweep `s`: what each job was and measured, the first
/// `POINTS_SHOWN`; `results.read` has every job.
pub fn points(a: Allocator, s: *const jobs.Sim, out: *Out) !void {
    const x = s.sizes.?;
    const r = &s.run;
    assert(s.opt == null);
    const labels = try a.alloc([]const u8, x.knobs.len);
    for (labels, x.knobs) |*l, *k| l.* = k.label;
    try out.appendSlice(a, ",\"sizes\":");
    try reply.writeStrs(a, out, labels);
    try out.appendSlice(a, ",\"points\":[");
    for (0..@min(r.jobs.len(), POINTS_SHOWN)) |k| {
        const j: u32 = @intCast(k);
        try out.print(a, "{s}{{\"job\":{d},\"corner\":", .{ if (k > 0) "," else "", j });
        const corner = r.jobs.cornerOf(j);
        if (corner) |c| try json.writeStr(c, a, out) else try out.appendSlice(a, "null");
        const at = try a.alloc([]const u8, x.knobs.len);
        for (at, x.over.names) |*text, name| {
            const v = for (r.plan.vars, 0..) |v, n| {
                if (std.mem.eql(u8, v.name, name)) break r.results.varValue(j, @intCast(n));
            } else null;
            text.* = if (v) |w| try eng(a, w) else "?"; // it was not netlisted
        }
        try out.appendSlice(a, ",\"at\":");
        try reply.writeStrs(a, out, at);
        try out.appendSlice(a, ",\"outputs\":{");
        for (r.plan.outputs, 0..) |o, n| {
            if (n > 0) try out.append(a, ',');
            try json.writeStr(o.name, a, out);
            try out.append(a, ':');
            const v = r.results.valueOf(j, @intCast(n));
            try waves.num(a, out, if (v) |w| waves.short(w, 6) else null);
        }
        try out.appendSlice(a, "}}");
    }
    try out.append(a, ']');
}

/// The spec rows of jobs `range` of `r`, each with its bench.
fn rowsOf(
    a: Allocator,
    rel: []const u8,
    r: *const run_mod.Run,
    range: [2]u32,
    out: *Out,
) !void {
    const rows = try run_entity.spec_table.rows(a, .{
        .plan = &r.plan,
        .jobs = &r.jobs,
        .results = &r.results,
        .range = range,
    });
    assert(rows.items.len > 0); // a bench without a spec is refused
    for (rows.items, 0..) |*row, i| {
        if (i > 0) try out.append(a, ',');
        try spec_rows.open(a, row, out);
        try reply.field(a, out, "bench", rel);
        try out.append(a, '}');
    }
}

fn said(a: Allocator, rel: []const u8, why: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{s}: {s}", .{ rel, why });
}

/// Starts bench `rel`, opened as `o`, and adds it to `x`; why not (`o` stays the caller's).
// tidy: allow(too-many-parameters) one bench, what it is run with and where it goes
fn startSide(
    h: *Harness,
    ja: Allocator,
    o: *spines.open.Opened,
    sim: ports.Sim,
    rel: []const u8,
    abs: []const u8,
    over: knobs_mod.Over,
    x: *Sizes,
) Allocator.Error!?[]const u8 {
    assert(x.sides.items.len < x.sides.capacity); // its design points into the row
    const funcs = h.ports.funcs orelse elab.no_funcs;
    const req: elab.Request = .{
        .env = sim.env,
        .dialect = run_mod.prepare.emitDialect(sim.desc),
    };
    switch (try spines.open.elaborateAll(h.gpa, o, o.top, req, funcs)) {
        .ok => |e| {
            var opened = e;
            opened.deinit(h.gpa);
        },
        .err => |why| return why,
    }
    x.sides.appendAssumeCapacity(.{
        .rel = rel,
        .over = over,
        .opened = o.*,
        .design = undefined,
        .run = undefined,
    });
    const i = &x.sides.items[x.sides.items.len - 1];
    i.design = .{
        .project = &i.opened.project,
        .top = i.opened.top,
        .env = sim.env,
        .funcs = funcs,
        .dirs = .ofBench(abs, h.ports.root),
    };
    const started = run_mod.Run.start(h.ports.ctx.?, ja, .{
        .design = i.design,
        .select = null, // the search pushes its jobs
        .cfg = jobs.configOf(sim),
        .root = h.ports.root,
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    switch (started) {
        .ok => |r| i.run = r,
        .err => |why| {
            _ = x.sides.pop();
            return why;
        },
    }
    return null;
}

/// The sizes call `tool` of bench `rel` (`abs`) moves, over view `extra` of it; null without
/// `vary`.
// tidy: allow(too-many-parameters) a call, its bench and the view of it
pub fn begin(
    h: *Harness,
    ja: Allocator,
    tool: []const u8,
    args: toolcenter.Args,
    abs: []const u8,
    extra: []const Extra,
    sim: ports.Sim,
) Allocator.Error!Res(?*Sizes) {
    for (args.tool.fields) |f| {
        if (std.mem.eql(u8, f.name, "vary")) break;
    } else return .{ .ok = null };
    const search = std.mem.eql(u8, tool, "sim.optimize");
    assert(abs.len > 0);
    if (args.list("vary").len == 0) {
        const own = [_][]const u8{ "benches", "corners", "area_max", "margin", "budget" };
        if (search) for (own) |f| {
            const n = args.tree.get(args.node, f) orelse continue;
            if (args.tree.tagOf(n) == .null) continue;
            if (args.tree.tagOf(n) == .arr and args.tree.items(n).len == 0) continue;
            return no(ja, "`{s}` goes with `vary`: a record has its own", .{f});
        };
        return .{ .ok = null };
    }
    const use: knobs_mod.Use = if (search) .search else if (std.mem.eql(u8, tool, "sim.sweep"))
        .sweep
    else
        .slope;
    if (use == .sweep and args.list("configs").len > 0) {
        return no(ja, "`vary` runs the bench's default config: leave `configs` out", .{});
    }
    const list = switch (try knobs_mod.parse(h, ja, args, use)) {
        .ok => |x| x,
        .err => |why| return .{ .err = why },
    };
    const x = try ja.create(Sizes);
    x.* = .{ .knobs = list, .over = undefined };
    const all = switch (try seen(h, ja, view.of(args), list, extra)) {
        .ok => |f| f,
        .err => |why| return .{ .err = why },
    };
    var how: knobs_mod.How = .{ .use = use };
    if (search) if (try readSearch(h, ja, args, abs, all, sim, x, &how)) |why| {
        return .{ .err = why };
    };
    x.over = switch (try knobs_mod.over(h, ja, sim, abs, all, list, how)) {
        .ok => |v| v,
        .err => |why| return .{ .err = why },
    };
    return .{ .ok = x };
}

/// `extra` and the texts of the cells sized: a stage port that knows one cell at a time was asked
/// for the bench alone.
fn seen(
    h: *Harness,
    ja: Allocator,
    v: view.View,
    list: []const Knob,
    extra: []const Extra,
) Allocator.Error!Res([]const Extra) {
    const port = h.ports.stage orelse return .{ .ok = extra };
    if (port.overlay != null) return .{ .ok = extra };
    var all: std.ArrayList(Extra) = .empty;
    try all.appendSlice(ja, extra);
    for (list) |*k| switch (try view.files(h, ja, v, k.cell)) {
        .err => |why| return .{ .err = why },
        .ok => |more| for (more) |m| {
            for (all.items) |x| {
                if (platform.paths.order(x.path, m.path) == .eq) break;
            } else try all.append(ja, m);
        },
    };
    return .{ .ok = all.items };
}

/// What a search is held to, and the views of its other benches.
// tidy: allow(too-many-parameters) a call, its view and where what it says goes
fn readSearch(
    h: *Harness,
    ja: Allocator,
    args: toolcenter.Args,
    abs: []const u8,
    extra: []const Extra,
    sim: ports.Sim,
    x: *Sizes,
    how: *knobs_mod.How,
) Allocator.Error!?[]const u8 {
    assert(x.knobs.len > 0);
    if (args.optStr("record") != null) return "`vary` is a search of its own: leave `record` out";
    x.margin = args.optNum("margin") orelse 0;
    if (!(x.margin >= 0 and x.margin < 1)) return "`margin`: a part of each limit, 0 to 1 (0.1)";
    x.area_max = args.optNum("area_max");
    if (x.area_max) |v| if (!(v > 0 and std.math.isFinite(v))) return "`area_max`: um2, above 0";
    const corners = try ja.alloc([]const u8, args.list("corners").len);
    for (corners, args.list("corners")) |*c, n| c.* = try ja.dupe(u8, args.tree.asStr(n).?);
    how.corners = corners;
    const list = args.list("benches");
    if (list.len > SIDES_MAX) return "`benches`: at most 7 beside `bench`";
    const rels = try ja.alloc([]const u8, list.len);
    const overs = try ja.alloc(knobs_mod.Over, list.len);
    var others: u32 = 0;
    for (list, rels, overs, 0..) |n, *rel, *over, i| {
        rel.* = try reads.tidy(ja, args.tree.asStr(n).?);
        if (!std.mem.endsWith(u8, rel.*, ".shbench")) {
            return try said(ja, rel.*, "not a bench (.shbench)");
        }
        const path = switch (try reads.resolve(h, ja, rel.*)) {
            .ok => |p| p,
            .err => |why| return why,
        };
        const twice = std.mem.eql(u8, path, abs) or for (rels[0..i]) |r| {
            if (std.mem.eql(u8, r, rel.*)) break true;
        } else false;
        if (twice) return try said(ja, rel.*, "named twice");
        const one: knobs_mod.How = .{ .use = .search, .corners = corners };
        over.* = switch (try knobs_mod.over(h, ja, sim, path, extra, x.knobs, one)) {
            .ok => |v| v,
            .err => |why| return why,
        };
        others += @intCast(over.corners.len);
    }
    how.others = others;
    x.others, x.overs = .{ rels, overs };
    how.budget = @intCast(args.int("budget", BUDGET));
    return null;
}

fn no(a: Allocator, comptime f: []const u8, args: anytype) Allocator.Error!Res(?*Sizes) {
    return .{ .err = try std.fmt.allocPrint(a, f, args) };
}

/// The gate area (um2) of the cells sized, each counted once, in the design job `j` of `s`
/// simulates; null when it has no gate there, or the design is too large to walk.
pub fn area(h: *Harness, a: Allocator, s: *const jobs.Sim, j: u32) !?f64 {
    const dialect = run_mod.prepare.emitDialect(s.run.runner.cfg.sim);
    const funcs = s.design.funcs;
    const x = s.sizes.?;
    assert(x.over.cells.len == x.knobs.len);
    var e = try run_mod.prepare.elaborateJob(h.gpa, a, s.design, &s.run.jobs, j, dialect, funcs);
    defer e.deinit(h.gpa);
    const f = try flat.of(a, &e, s.design.project);
    if (f.cut) return null;
    const counted = try a.alloc(bool, f.devs.len);
    @memset(counted, false);
    var sum: f64 = 0;
    for (x.over.cells, 0..) |cell, c| {
        for (x.over.cells[0..c]) |o| {
            if (std.mem.eql(u8, o, cell)) break;
        } else {
            // The first instance of the cell stands for all; what is under it counts too.
            const at = for (f.devs) |*d| {
                if (std.mem.eql(u8, d.cell, cell)) break d.path;
            } else continue;
            const head = at[0 .. (std.mem.lastIndexOfScalar(u8, at, '/') orelse continue) + 1];
            for (f.devs, counted) |*d, *done| {
                if (done.* or d.kind != .mos or !std.mem.startsWith(u8, d.path, head)) continue;
                done.* = true;
                sum += um(d.w) * um(d.l);
            }
        }
    }
    return if (sum > 0) sum else null; // NaN: a gate whose size is in its template
}

/// A width or length in um: a kit gives it in um, SPICE in metres, and no gate is 1 mm.
fn um(v: f64) f64 {
    return if (v < 1e-3) v * 1e6 else v;
}

/// Size `v` as it is written in a cell: `29.1u`.
pub fn written(a: Allocator, p: run_entity.optimizer.Param, v: f64) Allocator.Error![]const u8 {
    return if (p.log) eng(a, v) else run_entity.num.numText(a, v);
}

/// `v` to three digits: `29.1u`.
fn eng(a: Allocator, v: f64) Allocator.Error![]const u8 {
    var buf: [expr.num_text.eng_text_max]u8 = undefined;
    return a.dupe(u8, expr.num_text.formatEng(&buf, v, 3, &expr.num_text.spice_suffixes));
}
