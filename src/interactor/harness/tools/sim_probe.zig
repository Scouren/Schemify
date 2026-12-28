//! `sim.stability` and `sim.sensitivity` (harness plan T6, T7): a bench run a few times with its
//! vars changed, at every corner unless the call names one, and one table made of the answers.
//! Every job is one of a fixed list pushed before the first starts, so the number of runs is said
//! up front. A probe's jobs are not the
//! bench's: they run in a directory of their own, marked as a staged run's, and no results file
//! is written, so no read and no gate takes them for a run of the bench.
//!
//! Loop gain is Tian's double injection, exact for a loop that loads itself and the same whichever
//! way round the probe sits. A bench declares a loop in its own text, transparent while its vars
//! are 0: the vars `LGV_<loop>` and `LGI_<loop>`, a source `VLG_<loop> x y dc 0 ac {LGV_<loop>}`
//! where the wire was cut, `ILG_<loop> 0 x dc 0 ac {LGI_<loop>}`, and an `.ac`.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, once a run, in its arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Complex = std.math.Complex(f64);
const expr = @import("../../../entity/expr/expr.zig");
const json = @import("../../../entity/json/json.zig");
const run_entity = @import("../../../entity/run/run.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const wave = @import("../../../entity/wave/wave.zig");
const call_mod = @import("call.zig");
const jobs = @import("jobs.zig");
const recompute = @import("recompute/recompute.zig");
const reply = @import("reply.zig");
const run_record = @import("run_record.zig");
const runs = @import("recompute/runs.zig");
const spec_rows = @import("spec_rows.zig");
const waves_probe = @import("waves_probe.zig");
const Harness = call_mod.Harness;
const Args = toolcenter.Args;
const Out = std.ArrayList(u8);
const Assignment = run_entity.plan.Assignment;

/// Simulations one call starts at most.
pub const RUNS_MAX = 64;
/// The step of a finite difference, a part of the value.
const STEP = 0.02;

/// What a probe asks (texts in the job's arena).
pub const Probe = union(enum) {
    sensitivity: struct {
        output: u16,
        /// Each has a nominal job and two a group, in this order.
        corners: []const ?[]const u8,
        step: f64,
        groups: []const []const []const u8,
    },
    stability: struct { loops: []const Loop, corners: []const ?[]const u8 },
    waves: waves_probe.Ask,
};

/// One declared loop: its name and the two ends of the wire its source cuts.
const Loop = struct { name: []const u8, x: []const u8 };

/// Whether tool `name` is a probe.
pub fn is(name: []const u8) bool {
    return std.mem.eql(u8, name, "sim.stability") or std.mem.eql(u8, name, "sim.sensitivity");
}

/// Binds tool `name` to started run `s` and pushes its jobs; why not, or null.
pub fn bind(
    h: *Harness,
    ja: Allocator,
    s: *jobs.Sim,
    name: []const u8,
    args: Args,
) Allocator.Error!?[]const u8 {
    assert(is(name));
    assert(s.run.jobs.len() == 0);
    const loops = std.mem.eql(u8, name, "sim.stability");
    var perr: run_entity.PlanError = .{};
    const why = (if (loops)
        bindStability(h, ja, s, args, &perr)
    else
        bindSensitivity(h, ja, s, args, &perr)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Plan => return try std.fmt.allocPrint(ja, "{s}: {s}", .{ perr.record, perr.detail }),
    };
    if (why) |w| return w;
    const cfg = &s.run.runner.cfg;
    const kind = if (loops) "-stability" else "-sensitivity";
    cfg.dir = try std.mem.concat(ja, u8, &.{ cfg.dir, kind, run_record.STAGED });
    assert(s.run.jobs.len() <= RUNS_MAX);
    assert(s.probe != null);
    return null;
}

/// `{task, state, runs}`: how many simulations the started task is.
pub fn started(a: Allocator, done: []const u8, n: u32) Allocator.Error![]const u8 {
    assert(done[done.len - 1] == '}');
    return std.fmt.allocPrint(a, "{s},\"runs\":{d}}}", .{ done[0 .. done.len - 1], n });
}

fn tooMany(ja: Allocator, n: usize, how: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(ja, "that is {d} simulations, at most {d}: {s}", .{
        n, RUNS_MAX, how,
    });
}

// ---- loop gain ----

fn bindStability(
    h: *Harness,
    ja: Allocator,
    s: *jobs.Sim,
    args: Args,
    err: *run_entity.PlanError,
) !?[]const u8 {
    const plan = &s.run.plan;
    const text = try s.opened.project.doc(s.opened.top).?.canonical(ja);
    const all = try loopsOf(ja, plan, text);
    const wanted = args.list("loops");
    var loops: std.ArrayList(Loop) = .empty;
    for (all) |l| if (wanted.len == 0 or named(args, "loops", l.name)) {
        try loops.append(ja, l);
    };
    if (loops.items.len < wanted.len or loops.items.len == 0) {
        var out: Out = .empty;
        try out.appendSlice(ja, "the bench declares ");
        if (all.len == 0) try out.appendSlice(ja, "no loop");
        for (all, 0..) |l, k| try out.print(ja, "{s}{s}", .{ if (k > 0) ", " else "", l.name });
        try out.appendSlice(ja, ". A loop `fb` is the vars `LGV_fb 0` and `LGI_fb 0` and, in " ++
            "code, `VLG_fb x y dc 0 ac {LGV_fb}` where the wire x-y was cut, `ILG_fb 0 x dc 0 " ++
            "ac {LGI_fb}` and an `.ac`");
        return out.items;
    }
    var corners: std.ArrayList(?[]const u8) = .empty;
    const picked = args.list("corners");
    for (plan.corners) |c| {
        if (picked.len > 0 and !named(args, "corners", c.name)) continue;
        try corners.append(ja, c.name);
    }
    if (corners.items.len < picked.len) return "`corners`: the bench has not every one of them";
    if (corners.items.len == 0) try corners.append(ja, null);
    const n = 2 * loops.items.len * corners.items.len;
    if (n > RUNS_MAX) return try tooMany(ja, n, "name fewer loops or corners");
    for (corners.items) |c| for (loops.items) |l| for (0..2) |k| {
        const assigns = try ja.alloc(Assignment, 2 * loops.items.len);
        // Only the probe measured is on; the other loops stay closed.
        for (loops.items, 0..) |other, i| for (0..2) |part| {
            const on = part == k and std.mem.eql(u8, other.name, l.name);
            assigns[2 * i + part] = .{
                .name = (try varsOf(ja, plan, other.name)).?[part],
                .value = if (on) "1" else "0",
            };
        };
        _ = try s.run.jobs.push(h.gpa, .{ .corner = c, .assigns = assigns }, err);
    };
    s.probe = .{ .stability = .{ .loops = loops.items, .corners = corners.items } };
    return null;
}

/// Whether list argument `field` names `x`.
fn named(args: Args, field: []const u8, x: []const u8) bool {
    for (args.list(field)) |n| if (std.ascii.eqlIgnoreCase(args.tree.asStr(n).?, x)) return true;
    return false;
}

/// The `LGV_<loop>` and `LGI_<loop>` vars as the bench spells them; null without both.
fn varsOf(
    a: Allocator,
    plan: *const run_entity.Plan,
    loop: []const u8,
) Allocator.Error!?[2][]const u8 {
    var out: [2]?[]const u8 = .{ null, null };
    for ([_][]const u8{ "LGV_", "LGI_" }, &out) |head, *o| {
        const want = try std.mem.concat(a, u8, &.{ head, loop });
        for (plan.vars) |v| if (std.ascii.eqlIgnoreCase(v.name, want)) {
            o.* = v.name;
        };
    }
    return if (out[0] != null and out[1] != null) .{ out[0].?, out[1].? } else null;
}

/// The loops bench text `text` declares: both vars, and a `VLG_<loop>` source in its code.
fn loopsOf(
    a: Allocator,
    plan: *const run_entity.Plan,
    text: []const u8,
) Allocator.Error![]const Loop {
    var out: std.ArrayList(Loop) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len == 0 or l[0] != '|') continue;
        var words = std.mem.tokenizeAny(u8, l[1..], " \t");
        const dev = words.next() orelse continue;
        if (!std.ascii.startsWithIgnoreCase(dev, "VLG_") or dev.len == 4) continue;
        const x = words.next() orelse continue;
        if (try varsOf(a, plan, dev[4..]) == null) continue;
        try out.append(a, .{ .name = dev[4..], .x = x });
    }
    return out.items;
}

/// The loop gain from the two injections at one frequency: `va`, `ia` with 1 V in series, `vb`,
/// `ib` with 1 A into the node (`v` the node's voltage, `i` the current from it into the source).
pub fn loopGain(va: Complex, ia: Complex, vb: Complex, ib: Complex) Complex {
    const d = ia.mul(vb).sub(va.mul(ib));
    const den = d.add(d).add(va).add(ib);
    // T = -1 / (1 - 1 / den) = den / (1 - den)
    return den.div(Complex.init(1, 0).sub(den));
}

/// One loop at one corner.
const Row = struct {
    loop: []const u8,
    corner: ?[]const u8,
    pm: ?f64 = null,
    gm: ?f64 = null,
    ugf: ?f64 = null,
    dc_db: ?f64 = null,
    why: []const u8 = "",

    /// What cannot be judged first, then the smallest phase margin.
    fn less(_: void, x: Row, y: Row) bool {
        const inf = std.math.inf(f64);
        return (x.pm orelse -inf) < (y.pm orelse -inf);
    }
};

fn stability(h: *Harness, a: Allocator, s: *jobs.Sim, out: *Out) !void {
    const p = s.probe.?.stability;
    const rc = recompute.ofBench(h, a, s.rel);
    var rows: std.ArrayList(Row) = .empty;
    for (p.corners, 0..) |corner, c| for (p.loops, 0..) |l, k| {
        const at: u32 = @intCast(2 * (c * p.loops.len + k));
        var row: Row = .{ .loop = l.name, .corner = corner };
        try measureLoop(&rc, a, s, l, at, &row);
        try rows.append(a, row);
    };
    std.mem.sort(Row, rows.items, {}, Row.less);
    try out.appendSlice(a, ",\"loops\":[");
    for (rows.items, 0..) |*r, i| {
        try out.appendSlice(a, if (i > 0) ",{\"loop\":" else "{\"loop\":");
        try json.writeStr(r.loop, a, out);
        try out.appendSlice(a, ",\"corner\":");
        if (r.corner) |c| try json.writeStr(c, a, out) else try out.appendSlice(a, "null");
        try spec_rows.number(a, out, "pm_deg", r.pm);
        try spec_rows.number(a, out, "gm_db", r.gm);
        try spec_rows.number(a, out, "ugf_hz", r.ugf);
        try spec_rows.number(a, out, "dc_db", r.dc_db);
        if (r.why.len > 0) try reply.field(a, out, "why", r.why);
        try out.append(a, '}');
    }
    try out.append(a, ']');
}

/// Fills `row` from jobs `at` (voltage injected) and `at + 1` (current).
fn measureLoop(
    rc: *const recompute.Rc,
    a: Allocator,
    s: *jobs.Sim,
    l: Loop,
    at: u32,
    row: *Row,
) !void {
    var plots: [2]*const wave.RawPlot = undefined;
    var cols: [2][2]usize = undefined;
    for (0..2) |k| {
        const j: u32 = at + @as(u32, @intCast(k));
        if (s.run.jobs.state.items[j] != .done) {
            row.why = try whyJob(a, s, j);
            return;
        }
        const all = try runs.rawOf(rc, dirOf(rc, s), j) orelse {
            row.why = "its raw file is gone";
            return;
        };
        plots[k] = for (all) |*x| {
            if (x.complex and x.len() >= 2) break x;
        } else {
            row.why = "the bench has no `.ac`";
            return;
        };
        const dev = try std.fmt.allocPrint(a, "VLG_{s}", .{l.name});
        const v = plots[k].findSignal(.v, l.x);
        const i = plots[k].findSignal(.i, dev);
        if (v == null or i == null) {
            const f = "the run did not save v({s}) and i({s}): save both, or all";
            row.why = try std.fmt.allocPrint(a, f, .{ l.x, dev });
            return;
        }
        cols[k] = .{ v.?, i.? };
    }
    const n = plots[0].len();
    if (plots[1].len() != n) {
        row.why = "the two injections have different frequencies";
        return;
    }
    const re = try a.alloc(f64, n);
    const im = try a.alloc(f64, n);
    for (0..n) |k| {
        var q: [4]Complex = undefined;
        for (0..2) |inj| for (0..2) |part| {
            const col = cols[inj][part];
            q[2 * inj + part] = .init(plots[inj].col(col)[k], plots[inj].colIm(col)[k]);
        };
        const g = loopGain(q[0], q[1], q[2], q[3]);
        re[k], im[k] = .{ g.re, g.im };
    }
    try judge(a, plots[0].scale(), re, im, row);
}

/// PM, GM and UGF of loop gain `re + j im` over frequencies `x`, positive at DC for a loop of
/// negative feedback.
fn judge(a: Allocator, x: []const f64, re: []const f64, im: []const f64, row: *Row) !void {
    assert(x.len == re.len);
    assert(x.len >= 2);
    const w = expr.waveform;
    for (re, im) |p, q| if (!std.math.isFinite(p) or !std.math.isFinite(q)) {
        row.why = "the loop gain is not finite: is the probe in the loop?";
        return;
    };
    row.dc_db = 20 * std.math.log10(std.math.hypot(re[0], im[0]));
    const phase = try a.alloc(f64, x.len);
    row.pm = finite(w.margin(.phase, re, im, phase));
    row.gm = finite(w.margin(.gain, re, im, phase));
    row.ugf = finite(w.fallsBelow(.unity, x, re, im));
    var crossings: usize = 0;
    for (re[0 .. re.len - 1], im[0 .. im.len - 1], re[1..], im[1..]) |r0, q0, r1, q1| {
        const above = std.math.hypot(r0, q0) >= 1;
        crossings += @intFromBool(above != (std.math.hypot(r1, q1) >= 1));
    }
    const cut = re[0] < 0 and @abs(im[0]) < -re[0];
    if (cut) {
        row.pm, row.gm = .{ null, null };
        row.why = "positive feedback at the lowest frequency: the loop's sign is wrong";
    } else if (crossings == 0) {
        const dc = row.dc_db.?;
        row.why = if (dc < 0) "the loop gain is below 1 at every frequency simulated" else "the " ++
            "loop gain never falls below 1: raise the `.ac` stop frequency";
    } else if (crossings > 1) {
        row.why = try std.fmt.allocPrint(a, "the loop gain crosses 1 {d} times: the margin is " ++
            "at the first fall only", .{crossings});
    }
}

fn finite(v: f64) ?f64 {
    return if (std.math.isFinite(v)) v else null;
}

// ---- sensitivity ----

fn bindSensitivity(
    h: *Harness,
    ja: Allocator,
    s: *jobs.Sim,
    args: Args,
    err: *run_entity.PlanError,
) !?[]const u8 {
    const plan = &s.run.plan;
    const spec = args.str("spec");
    const output = plan.output(spec) orelse
        return try std.fmt.allocPrint(ja, "the bench has no output `{s}`", .{spec});
    var corners: std.ArrayList(?[]const u8) = .empty;
    if (args.optStr("corner")) |c| {
        if (plan.corner(c) == null) {
            return try std.fmt.allocPrint(ja, "the bench has no corner `{s}`", .{c});
        }
        try corners.append(ja, try ja.dupe(u8, c));
    } else for (plan.corners) |c| try corners.append(ja, c.name);
    if (corners.items.len == 0) try corners.append(ja, plan.default_corner);
    const step = args.optNum("step") orelse STEP;
    if (!(step >= 1e-6 and step <= 0.5)) return "`step`: a part of the value, 1e-6 to 0.5 (0.02)";
    var groups: std.ArrayList([]const []const u8) = .empty;
    for (args.list("params")) |n| {
        var group: std.ArrayList([]const u8) = .empty;
        var names = std.mem.tokenizeAny(u8, args.tree.asStr(n).?, "+ ");
        while (names.next()) |x| try group.append(ja, try ja.dupe(u8, x));
        if (group.items.len > 0) try groups.append(ja, group.items);
    }
    if (s.sizes) |x| for (x.over.names) |n| try groups.append(ja, try ja.dupe([]const u8, &.{n}));
    if (groups.items.len == 0) for (plan.vars) |v| {
        // Every var with a number of its own, but the loop probes'.
        if (std.ascii.startsWithIgnoreCase(v.name, "LGV_")) continue;
        if (std.ascii.startsWithIgnoreCase(v.name, "LGI_")) continue;
        const x = switch (try valueOf(ja, plan, corners.items[0], v.name)) {
            .ok => |x| x,
            .err => continue,
        };
        if (x != 0) try groups.append(ja, try ja.dupe([]const u8, &.{v.name}));
    };
    if (groups.items.len == 0) return "the bench has no var with a number to move";
    const n = corners.items.len * (1 + 2 * groups.items.len);
    if (n > RUNS_MAX) return try tooMany(ja, n, "name fewer `params`, or one `corner`");
    for (corners.items) |corner| for (groups.items) |g| for (g) |name| {
        const why = switch (try valueOf(ja, plan, corner, name)) {
            .err => |e| e,
            .ok => |x| if (x == 0) "is 0: a relative step does not move it" else continue,
        };
        const at = corner orelse return try std.fmt.allocPrint(ja, "`{s}` {s}", .{ name, why });
        return try std.fmt.allocPrint(ja, "`{s}` {s} (corner {s})", .{ name, why, at });
    };
    for (corners.items) |corner| {
        _ = try s.run.jobs.push(h.gpa, .{ .corner = corner }, err);
        for (groups.items) |g| for ([_]f64{ 1 - step, 1 + step }) |f| {
            const assigns = try ja.alloc(Assignment, g.len);
            for (assigns, g) |*as, name| {
                const x = (try valueOf(ja, plan, corner, name)).ok;
                as.* = .{ .name = name, .value = try run_entity.num.numText(ja, x * f) };
            }
            _ = try s.run.jobs.push(h.gpa, .{ .corner = corner, .assigns = assigns }, err);
        };
    }
    s.probe = .{ .sensitivity = .{
        .output = output,
        .corners = corners.items,
        .step = step,
        .groups = groups.items,
    } };
    assert(s.run.jobs.len() == n);
    return null;
}

/// The number var `name` has at `corner`, or why it has none.
fn valueOf(
    a: Allocator,
    plan: *const run_entity.Plan,
    corner: ?[]const u8,
    name: []const u8,
) Allocator.Error!run_entity.num.Res(f64) {
    if (name.len == 0) return .{ .err = "is no name" };
    const v = plan.variable(name) orelse return .{ .err = "is no var of the bench" };
    var text = v.expr;
    if (corner) |c| if (plan.corner(c)) |row| for (row.sets) |x| {
        if (std.mem.eql(u8, x.name, name)) text = x.value;
    };
    return switch (try run_entity.num.constValue(a, text)) {
        .ok => |x| .{ .ok = x },
        .err => .{ .err = "is an expression: move what it depends on" },
    };
}

/// One group's answer: the output below, above, and its normalized slope (d out / out over
/// d p / p); null with the reason in `why`.
const Slope = struct {
    group: []const []const u8,
    corner: ?[]const u8 = null,
    minus: ?f64 = null,
    plus: ?f64 = null,
    norm: ?f64 = null,
    per_pct: ?f64 = null,
    bent: bool = false,
    why: []const u8 = "",

    /// The strongest first; what has no slope last.
    fn less(_: void, x: Slope, y: Slope) bool {
        const rx = x.norm orelse x.per_pct;
        const ry = y.norm orelse y.per_pct;
        return @abs(rx orelse return false) > @abs(ry orelse return true);
    }
};

fn sensitivity(a: Allocator, s: *jobs.Sim, out: *Out) !void {
    const p = s.probe.?.sensitivity;
    const r = &s.run.results;
    const o = p.output;
    const each = 1 + 2 * p.groups.len;
    const many = p.corners.len > 1;
    const rows = try a.alloc(Slope, p.groups.len * p.corners.len);
    for (rows, 0..) |*row, i| {
        const c, const k = .{ i / p.groups.len, i % p.groups.len };
        const home = r.valueOf(@intCast(c * each), o);
        const at: u32 = @intCast(c * each + 1 + 2 * k);
        row.* = .{ .group = p.groups[k], .minus = r.valueOf(at, o), .plus = r.valueOf(at + 1, o) };
        if (many) row.corner = p.corners[c];
        for ([_]?f64{ row.minus, row.plus }, 0..) |x, side| if (x == null and row.why.len == 0) {
            row.why = try whyValue(a, s, at + @as(u32, @intCast(side)), o);
        };
        const lo = row.minus orelse continue;
        const hi = row.plus orelse continue;
        row.per_pct = (hi - lo) / (2 * p.step) / 100;
        const y0 = home orelse continue;
        row.bent = (lo - y0) * (hi - y0) > 0;
        if (y0 != 0) row.norm = (hi - lo) / (2 * p.step) / @abs(y0);
    }
    std.mem.sort(Slope, rows, {}, Slope.less);
    try reply.field(a, out, "spec", s.run.plan.outputs[o].name);
    const in: run_entity.spec_table.In = .{
        .plan = &s.run.plan,
        .jobs = &s.run.jobs,
        .results = r,
    };
    try out.appendSlice(a, ",\"unit\":");
    const unit = try run_entity.spec_table.unitOf(a, in, o);
    if (unit) |u| try json.writeStr(u, a, out) else try out.appendSlice(a, "null");
    if (!many) if (p.corners[0]) |c| try reply.field(a, out, "corner", c);
    if (many) try out.appendSlice(a, ",\"nominal\":[");
    for (p.corners, 0..) |corner, c| {
        const j: u32 = @intCast(c * each);
        if (many) {
            try out.appendSlice(a, if (c > 0) ",{\"corner\":" else "{\"corner\":");
            try json.writeStr(corner.?, a, out);
        }
        const home = r.valueOf(j, o);
        try spec_rows.number(a, out, if (many) "value" else "nominal", home);
        if (home == null) try reply.field(a, out, "why", try whyValue(a, s, j, o));
        if (many) try out.append(a, '}');
    }
    if (many) try out.append(a, ']');
    try spec_rows.number(a, out, "step_pct", 100 * p.step);
    try out.appendSlice(a, ",\"ranked\":[");
    for (rows, 0..) |*row, i| {
        try out.appendSlice(a, if (i > 0) ",{\"params\":" else "{\"params\":");
        const name = try std.mem.join(a, "+", row.group);
        try json.writeStr(if (s.sizes) |x| x.label(name) else name, a, out);
        if (row.corner) |c| try reply.field(a, out, "corner", c);
        try spec_rows.number(a, out, "sensitivity", row.norm);
        try spec_rows.number(a, out, "per_pct", row.per_pct);
        try spec_rows.number(a, out, "minus", row.minus);
        try spec_rows.number(a, out, "plus", row.plus);
        if (row.bent) try out.appendSlice(a, ",\"not_monotonic\":true");
        if (row.why.len > 0) try reply.field(a, out, "why", row.why);
        try out.append(a, '}');
    }
    try out.append(a, ']');
}

// ---- both ----

/// The settled task's answer.
pub fn result(h: *Harness, a: Allocator, s: *jobs.Sim) Allocator.Error!call_mod.Reply {
    if (s.probe.? == .waves) return waves_probe.result(h, a, s);
    var out: Out = .empty;
    try out.appendSlice(a, "{\"bench\":");
    try json.writeStr(s.rel, a, &out);
    try reply.field(a, &out, "view", @tagName(s.request.view));
    try reply.field(a, &out, "digest", &s.request.digest);
    try out.print(a, ",\"runs\":{d}", .{s.run.jobs.len()});
    switch (s.probe.?) {
        .stability => try stability(h, a, s, &out),
        .sensitivity => try sensitivity(a, s, &out),
        .waves => unreachable, // answered above
    }
    try out.append(a, '}');
    return .{ .done = out.items };
}

/// The probe's run directory, project-relative.
fn dirOf(rc: *const recompute.Rc, s: *const jobs.Sim) []const u8 {
    return std.mem.trimStart(u8, s.run.runner.cfg.dir[rc.h.ports.root.len..], "/");
}

/// Why job `j` has no waves.
fn whyJob(a: Allocator, s: *const jobs.Sim, j: u32) Allocator.Error![]const u8 {
    return whyValue(a, s, j, run_entity.limits.JOB_LEVEL);
}

/// Why job `j` has no value of output `o`: its own error, else the job's.
fn whyValue(a: Allocator, s: *const jobs.Sim, j: u32, o: u16) Allocator.Error![]const u8 {
    const r = &s.run.results;
    for ([_]u16{ o, run_entity.limits.JOB_LEVEL }) |want| {
        for (r.error_job.items, r.error_output.items, r.error_message.items) |ej, eo, m| {
            if (ej == j and eo == want) return a.dupe(u8, m[0..@min(m.len, 400)]);
        }
    }
    return s.run.jobs.state.items[j].asStr();
}

test "loop gain from two injections: a two-pole loop, the probe either way round" {
    const t = std.testing;
    // A loop of gain T with a stiff driver and no load: in series, v(x) = T / (1 + T) of the
    // injected volt with x on the driving side, and a current into x is sunk whole.
    const T: Complex = .init(30, -40);
    const one: Complex = .init(1, 0);
    const v1 = T.div(one.add(T));
    const got = loopGain(v1, .init(0, 0), .init(0, 0), .init(0, 0));
    try t.expectApproxEqRel(T.re, got.re, 1e-9);
    try t.expectApproxEqRel(T.im, got.im, 1e-9);
}

test "the margins of a known loop gain, and what cannot be judged says why" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = 401;
    const x = try a.alloc(f64, n);
    const re = try a.alloc(f64, n);
    const im = try a.alloc(f64, n);
    // 1000 / (1 + jf/1k) (1 + jf/1meg): crosses 1 at 786 kHz with a margin of 51.8 degrees.
    for (x, re, im, 0..) |*f, *r, *i, k| {
        f.* = std.math.pow(f64, 10, 1 + @as(f64, @floatFromInt(k)) / 50);
        const d = Complex.init(1, f.* / 1e3).mul(.init(1, f.* / 1e6));
        const g = Complex.init(1000, 0).div(d);
        r.*, i.* = .{ g.re, g.im };
    }
    var row: Row = .{ .loop = "fb", .corner = null };
    try judge(a, x, re, im, &row);
    try t.expectApproxEqAbs(@as(f64, 51.8), row.pm.?, 0.2);
    try t.expectApproxEqRel(@as(f64, 786e3), row.ugf.?, 0.01);
    try t.expectApproxEqAbs(@as(f64, 60), row.dc_db.?, 0.01);
    try t.expectEqualStrings("", row.why);
    for (re, im) |*r, *i| r.*, i.* = .{ -r.*, -i.* };
    row = .{ .loop = "fb", .corner = null };
    try judge(a, x, re, im, &row);
    try t.expectEqual(@as(?f64, null), row.pm);
    try t.expect(std.mem.indexOf(u8, row.why, "positive feedback") != null);
    row = .{ .loop = "fb", .corner = null };
    try judge(a, x[0..100], re[300..400], im[300..400], &row);
    try t.expect(std.mem.indexOf(u8, row.why, "below 1 at every") != null or row.pm == null);
}
