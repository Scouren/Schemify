//! A saved run's wave data, read: the dispatch of the bench reads, `sim.log`, `waves.list` and
//! `waves.read` over a job's raw file, and the job choice of `waves.op` (`waves_op.zig`);
//! `waves.measure` is `waves_measure.zig`'s, `results.*` `results.zig`'s. Every one takes the
//! bench's newest saved run, or the one `run` names (`runs.pick`).
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in the call's arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const kit_text = @import("../../../entity/harness/harness.zig").kits;
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const run_entity = @import("../../../entity/run/run.zig");
const run_mod = @import("../../run/run.zig");
const wave = @import("../../../entity/wave/wave.zig");
const expr = @import("../../../entity/expr/expr.zig");
const call_mod = @import("call.zig");
const jobs = @import("jobs.zig");
const netlist = @import("netlist.zig");
const reads = @import("reads.zig");
const recompute = @import("recompute/recompute.zig");
const runs = @import("recompute/runs.zig");
const waves_op = @import("waves_op.zig");
const waves_measure = @import("waves_measure.zig");
const waves_noise = @import("waves_noise.zig");
const waves_probe = @import("waves_probe.zig");
const op_region = @import("op_region.zig");
const intents = @import("intents.zig");
const results = @import("results.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Args = toolcenter.Args;
const Out = std.ArrayList(u8);

/// Samples one `waves.read` returns, shared by its vectors: 512 of one vector fit one reply.
const SAMPLES_MAX: usize = 512;
/// Vectors one `waves.read` returns.
const VECTORS_MAX = 8;

/// `results.*`, `sim.log` and the `waves.*` reads over a saved run of the bench.
pub fn run(h: *Harness, a: Allocator, name: []const u8, args: Args) Allocator.Error!Reply {
    assert(name.len > 0);
    if (h.ports.ctx == null) {
        return .{ .err = try std.fmt.allocPrint(a, "{s}: needs a project", .{name}) };
    }
    const rel = args.str("bench");
    const rc = recompute.ofBench(h, a, rel);
    if (std.mem.eql(u8, name, "results.list")) return results.list(&rc, a, rel);
    const named = args.optStr("run");
    if (std.mem.eql(u8, name, "sim.log")) return switch (try runs.pick(&rc, rel, named)) {
        .dir => |d| simLog(&rc, a, rel, d, args),
        .none => .{ .err = try runs.noSavedRun(a, rel) },
        .err => |e| .{ .err = e },
    };
    const all = std.mem.eql(u8, name, "results.read");
    if (all) return switch (try runs.remeasured(&rc, rel, named)) {
        .ok => |r| results.read(&rc, a, rel, &r, args),
        .none => noRun(h, a, rel),
        .err => |e| .{ .err = e },
    };
    // One job's waves: no other raw file is read.
    const r = switch (try runs.unread(&rc, rel, named)) {
        .ok => |x| x,
        .none => return noRun(h, a, rel),
        .err => |e| return .{ .err = e },
    };
    const j: u32 = @intCast(args.int("job", 0));
    if (j >= r.jobs.len()) return .{ .err = try std.fmt.allocPrint(a, "{s}: no job {d} (the " ++
        "run has {d}: 0 to {d})", .{ rel, j, r.jobs.len(), r.jobs.len() -| 1 }) };
    if (std.mem.eql(u8, name, "waves.op")) return opPoints(h, &rc, a, rel, &r, args);
    if (std.mem.eql(u8, name, "waves.measure")) {
        return waves_measure.run(&rc, a, rel, &r, j, args);
    }
    if (std.mem.eql(u8, name, "waves.noise")) return waves_noise.run(h, &rc, a, rel, &r, j, args);
    const plots = try runs.rawOf(&rc, r.dir, j) orelse return .{ .err = try std.fmt.allocPrint(
        a,
        "{s}: job {d} has no readable raw file",
        .{ rel, j },
    ) };
    if (std.mem.eql(u8, name, "waves.list")) return list(a, plots);
    return read(a, plots, args);
}

/// `waves.op` over the job asked for, else a job of every corner asked for (all of them). A run
/// whose bench asked for no operating point gets one of its own (`waves_probe.zig`).
fn opPoints(
    h: *Harness,
    rc: *const recompute.Rc,
    a: Allocator,
    rel: []const u8,
    r: *const runs.Saved,
    args: Args,
) Allocator.Error!Reply {
    assert(rel.len > 0);
    const which = switch (try opJobs(a, rel, r, args)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    if (which.len == 0) return .{ .err = try std.fmt.allocPrint(a, "{s}: the run has no job", .{
        rel,
    }) };
    const from: op_region.From = .{ .rel = rel, .jobs = &r.jobs, .dir = r.dir };
    const points = try op_region.collect(rc, from, which);
    const wanted = try netlist.strs(a, args, "devices");
    const offset: usize = @intCast(args.int("offset", 0));
    const bare = for (points) |*p| {
        if (!std.mem.eql(u8, p.why, run_mod.op_point.NONE)) break false;
    } else true;
    if (bare) return waves_probe.start(h, a, rel, r, which, .{
        .what = .{ .op = .{ .wanted = wanted, .offset = offset } },
    });
    const in: run_entity.spec_table.In = .{ .plan = &r.plan, .jobs = &r.jobs, .results = &r.now };
    const text = switch (try runs.benchText(rc, rel, r.dir)) {
        .ok => |text| text,
        .err => "",
    };
    // A bench that asks for no operating point is not judged by the one its run added.
    const region = if (op_region.asked(text))
        try op_region.of(
            a,
            points,
            run_entity.spec_table.nominalJob(in),
            try op_region.exceptions(a, text),
        )
    else
        null;
    const declared = try intents.Intents.read(rc, rel);
    const sim = rc.h.ports.sim;
    return waves_op.reply(a, points, .{
        .wanted = wanted,
        .offset = offset,
        .intents = &declared,
        .region = if (region) |*x| x else null,
        .sim = if (sim) |x| x.desc.name else "",
        .saves = if (sim) |x| run_mod.op_save.supports(x.desc) else false,
    });
}

/// The jobs `waves.op` reads: the one `job` names, else one of every config at each corner of
/// `corners` (null or `all`: every corner of the run).
fn opJobs(
    a: Allocator,
    rel: []const u8,
    r: *const runs.Saved,
    args: Args,
) Allocator.Error!union(enum) { ok: []const u32, err: []const u8 } {
    const asked = try netlist.strs(a, args, "corners");
    if (args.optNum("job") != null and asked.len == 0) {
        return .{ .ok = try a.dupe(u32, &.{@intCast(args.int("job", 0))}) };
    }
    const all = try op_region.jobsOf(a, &r.jobs);
    for (asked) |c| if (std.ascii.eqlIgnoreCase(c, "all")) return .{ .ok = all };
    if (asked.len == 0) return .{ .ok = all };
    var out: std.ArrayList(u32) = .empty;
    for (asked) |c| {
        const before = out.items.len;
        for (all) |j| {
            if (std.mem.eql(u8, r.jobs.cornerOf(j) orelse continue, c)) try out.append(a, j);
        }
        if (out.items.len > before) continue;
        var why: Out = .empty;
        try why.print(a, "{s}: the run has no corner `{s}`: it has", .{ rel, c });
        for (all) |j| try why.print(a, " {s}", .{r.jobs.cornerOf(j) orelse "none"});
        return .{ .err = why.items };
    }
    return .{ .ok = out.items };
}

fn noRun(h: *const Harness, a: Allocator, rel: []const u8) Allocator.Error!Reply {
    const abs = switch (try reads.resolve(h, a, rel)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    if (jobs.running(h, abs)) return .{ .err = try std.fmt.allocPrint(a, "{s}: its run is still " ++
        "going: wait for it with task.status (task.list names it)", .{rel}) };
    return .{ .err = try runs.noSavedRun(a, rel) };
}

/// The files `sim.log` reads, per `file`: the simulator's output, or the deck step's and the
/// simulator's error streams.
fn logFiles(errors: bool) []const []const u8 {
    const l = run_entity.limits;
    return if (errors) &.{ l.DECK_LOG, l.STDERR } else &.{l.STDOUT};
}

/// `sim.log`: a job's output (`log`) or error (`errors`) lines of run `dir`,
/// `limit` lines from `offset`; the harness's last pass scrubs kit text.
fn simLog(
    rc: *const recompute.Rc,
    a: Allocator,
    rel: []const u8,
    dir: []const u8,
    args: Args,
) Allocator.Error!Reply {
    assert(rel.len > 0);
    assert(dir.len > 0);
    const job = args.int("job", 0);
    const at = try std.fmt.allocPrint(a, "{s}/{d}", .{ dir, job });
    const job_dirs = try rc.list(dir, .directory);
    const jobs_n = job_dirs.len;
    const there = for (job_dirs) |d| {
        if (std.mem.eql(u8, d, at)) break true;
    } else false;
    if (!there) return .{ .err = try std.fmt.allocPrint(a, "{s}: no job {d} (the run has {d}: 0 " ++
        "to {d})", .{ rel, job, jobs_n, jobs_n -| 1 }) };
    // The simulator echoes the kit lines its netlist includes: learned, so they are dropped.
    if (@constCast(rc.h).kits) |*k| {
        const net = try std.fmt.allocPrint(a, "{s}/{s}", .{ at, run_entity.limits.NETLIST });
        const base = try std.fs.path.join(a, &.{ rc.h.ports.root, at });
        try k.learnIncludes(rc.io, a, try rc.text(net), base);
    }
    const errors = std.mem.eql(u8, args.optStr("file") orelse "log", "errors");
    var text: Out = .empty;
    for (logFiles(errors)) |f| {
        const path = try std.fmt.allocPrint(a, "{s}/{d}/{s}", .{ dir, job, f });
        try text.appendSlice(a, try rc.text(path));
    }
    const offset: usize = @intCast(args.int("offset", 0));
    const limit: usize = @intCast(args.int("limit", 200));
    var shown: Out = .empty;
    var total: usize = 0;
    var n: usize = 0;
    var left: usize = 0;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text.items, "\n"), '\n');
    var card = false; // from the log's start: a page inside a card has only its `+` lines
    while (text.items.len > 0) {
        const l = it.next() orelse break;
        if (run_mod.op_save.asked(l)) continue;
        card = kit_text.inCard(l, card);
        defer total += 1;
        if (total < offset or n == limit) continue;
        if (card) {
            n += 1;
            left += 1;
            continue;
        }
        if (n > left) try shown.append(a, '\n');
        try shown.appendSlice(a, std.mem.trimEnd(u8, l, "\r"));
        n += 1;
    }
    var out: Out = .empty;
    try out.appendSlice(a, "{\"bench\":");
    try json.writeStr(rel, a, &out);
    try out.print(a, ",\"job\":{d},\"file\":\"{s}\",\"lines_total\":{d},\"offset\":{d}," ++
        "\"text\":", .{ job, if (errors) "errors" else "log", total, offset });
    try json.writeStr(shown.items, a, &out);
    const more = total -| (offset + n);
    if (more > 0) {
        try out.print(a, ",\"more\":\"{d} more lines: offset {d}\"", .{ more, offset + n });
    }
    try out.append(a, '}');
    return .{ .done = out.items };
}

fn list(a: Allocator, plots: []const wave.RawPlot) Allocator.Error!Reply {
    assert(plots.len > 0);
    var out: Out = .empty;
    try out.appendSlice(a, "{\"plots\":[");
    for (plots, 0..) |*p, i| {
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"plot\":");
        try json.writeStr(p.name, a, &out);
        try out.print(a, ",\"points\":{d},\"complex\":{},\"vectors\":[", .{ p.len(), p.complex });
        for (p.vars, 0..) |v, k| {
            if (k > 0) try out.append(a, ',');
            try out.appendSlice(a, "{\"name\":");
            try json.writeStr(v.name, a, &out);
            try out.print(a, ",\"kind\":\"{s}\"}}", .{@tagName(v.kind)});
        }
        try out.appendSlice(a, "]}");
    }
    try out.appendSlice(a, "]}");
    return .{ .done = out.items };
}

pub const isPlot = run_entity.record.isPlot;

/// A number argument: nothing, a JSON number or a SPICE one (`1.5u`, `-3meg`).
const Given = union(enum) { none, ok: f64, err: []const u8 };

fn number(a: Allocator, args: Args, name: []const u8) Allocator.Error!Given {
    assert(name.len > 0);
    const text = std.mem.trim(u8, args.optStr(name) orelse return .none, " \t");
    return switch (expr.num_text.parseNum(text)) {
        .ok => |x| .{ .ok = x },
        .err => |why| .{ .err = try std.fmt.allocPrint(a, "waves.read `{s}`: `{s}` is no number " ++
            "({s}): write 1e-6 or 1u", .{ name, text, why }) },
    };
}

/// What `from` and `to` were read as; a capital M, which SPICE reads as milli, is pointed out.
fn echo(a: Allocator, args: Args, given: [2]Given, out: *Out) Allocator.Error!void {
    for ([_][]const u8{ "from", "to" }, given) |name, g| {
        if (g != .ok) continue;
        try out.print(a, "\"{s}\":", .{name});
        try num(a, out, g.ok);
        try out.append(a, ',');
        const text = args.optStr(name).?;
        if (text[text.len - 1] != 'M') continue;
        try out.print(a, "\"{s}_note\":\"M is milli, as in SPICE: mega is meg\",", .{name});
    }
}

/// `,"key":"unit"`, null for a vector of no known unit.
fn unitField(a: Allocator, out: *Out, key: []const u8, kind: wave.VarKind) Allocator.Error!void {
    const u = kind.unit();
    try out.print(a, ",\"{s}\":", .{key});
    if (u.len == 0) try out.appendSlice(a, "null") else try json.writeStr(u, a, out);
}

/// The plot `name` is read from: the one called `want`, else the last that is no operating
/// point, else any that has it, with the vector's column: the answer names the scale it is over.
pub fn plotOf(
    plots: []const wave.RawPlot,
    name: []const u8,
    want: ?[]const u8,
) ?struct { *const wave.RawPlot, usize } {
    assert(name.len > 0);
    const op = wave.calc.opDataset(plots);
    var got: ?struct { *const wave.RawPlot, usize } = null;
    for (plots, 0..) |*p, k| {
        const v = p.findVar(name) orelse continue;
        // ngspice packs a device's real values among a complex plot's pairs: they are not read.
        if (p.complex and std.mem.indexOfScalar(u8, name, '@') != null) continue;
        if (want) |w| {
            if (isPlot(plots, k, w)) return .{ p, v };
        } else if (got == null or p != op) got = .{ p, v };
    }
    return got;
}

/// Samples of the named vectors over `[from, to]`, each reduced to at most `points` with
/// every bucket's minimum and maximum kept (complex data as magnitude).
fn read(a: Allocator, plots: []const wave.RawPlot, args: Args) Allocator.Error!Reply {
    const names = args.list("vectors");
    assert(plots.len > 0);
    if (names.len == 0 or names.len > VECTORS_MAX) return .{ .err = try std.fmt.allocPrint(
        a,
        "waves.read: name 1 to {d} vectors (waves.list lists them)",
        .{VECTORS_MAX},
    ) };
    const asked: usize = @intCast(args.int("points", 512));
    const points = @max(2, @min(asked, SAMPLES_MAX / names.len));
    const given = [2]Given{ try number(a, args, "from"), try number(a, args, "to") };
    for (given) |g| if (g == .err) return .{ .err = g.err };
    var out: Out = .empty;
    try out.append(a, '{');
    try echo(a, args, given, &out);
    try out.appendSlice(a, "\"vectors\":[");
    for (names, 0..) |node, i| {
        const name = args.tree.asStr(node).?;
        if (name.len == 0) return .{ .err = "waves.read `vectors`: a name is empty (waves.list " ++
            "lists them)" };
        const p, const v = plotOf(plots, name, args.optStr("plot")) orelse return .{
            .err = try std.fmt.allocPrint(a, "waves.read: no vector `{s}`{s} (waves.list lists " ++
                "them)", .{ name, if (args.optStr("plot") != null) " in that plot" else "" }),
        };
        const x = p.scale();
        const lo = if (given[0] == .ok) given[0].ok else x[0];
        const hi = if (given[1] == .ok) given[1].ok else x[x.len - 1];
        var first: usize = x.len;
        var last: usize = 0;
        for (x, 0..) |t, k| if (t >= @min(lo, hi) and t <= @max(lo, hi)) {
            first = @min(first, k);
            last = k;
        };
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"name\":");
        try json.writeStr(p.vars[v].name, a, &out);
        try unitField(a, &out, "unit", p.vars[v].kind);
        try out.print(a, ",\"scale\":", .{});
        try json.writeStr(p.vars[0].name, a, &out);
        try unitField(a, &out, "scale_unit", p.vars[0].kind);
        // How many samples the range holds: more than `points` lists means it was reduced.
        const held = if (first < x.len) last + 1 - first else 0;
        try out.print(a, ",\"complex\":{},\"in_range\":{d},\"points\":[", .{ p.complex, held });
        if (first < x.len) {
            const range = [2]f64{ @min(lo, hi), @max(lo, hi) };
            try reduce(a, p, v, .{ first, last + 1 }, range, points, &out);
        }
        try out.appendSlice(a, "]}");
    }
    try out.appendSlice(a, "]}");
    return .{ .done = out.items };
}

/// `[x, y]` pairs of column `v` over `lo..hi`: all of them when they fit, else per bucket
/// its minimum and maximum, in order. O(hi - lo).
fn reduce(
    a: Allocator,
    p: *const wave.RawPlot,
    v: usize,
    span: [2]usize,
    range: [2]f64,
    points: usize,
    out: *Out,
) !void {
    const lo, const hi = span;
    assert(lo < hi);
    assert(points >= 2);
    const x = p.scale();
    const re = p.col(v);
    const im = p.colIm(v);
    const y = struct {
        fn at(r: []const f64, i_: []const f64, k: usize) f64 {
            return if (i_.len == 0) r[k] else std.math.hypot(r[k], i_[k]);
        }
    }.at;
    var n: usize = 0;
    const emit = struct {
        fn one(al: Allocator, o: *Out, cnt: *usize, xs: f64, ys: f64) Allocator.Error!void {
            if (cnt.* > 0) try o.append(al, ',');
            cnt.* += 1;
            try o.append(al, '[');
            try num(al, o, short(xs, 9));
            try o.append(al, ',');
            try num(al, o, short(ys, 6));
            try o.append(al, ']');
        }
    }.one;
    if (hi - lo <= points) {
        for (lo..hi) |k| if (x[k] >= range[0] and x[k] <= range[1]) {
            try emit(a, out, &n, x[k], y(re, im, k));
        };
        return;
    }
    const buckets = points / 2;
    // One bucket a pass; each covers a slice of the range.
    for (0..buckets) |b| {
        const s = lo + (hi - lo) * b / buckets;
        const e = lo + (hi - lo) * (b + 1) / buckets;
        // A swept run's scale starts again at each step: its points outside the range are
        // between the first and the last inside it.
        const from = for (s..e) |k| {
            if (x[k] >= range[0] and x[k] <= range[1]) break k;
        } else continue;
        var kmin = from;
        var kmax = from;
        var ymin = y(re, im, from);
        var ymax = ymin;
        for (from..e) |k| {
            if (x[k] < range[0] or x[k] > range[1]) continue;
            const yk = y(re, im, k);
            if (yk < ymin) {
                kmin = k;
                ymin = yk;
            }
            if (yk > ymax) {
                kmax = k;
                ymax = yk;
            }
        }
        const k0 = @min(kmin, kmax);
        const k1 = @max(kmin, kmax);
        try emit(a, out, &n, x[k0], y(re, im, k0));
        if (k1 != k0) try emit(a, out, &n, x[k1], y(re, im, k1));
    }
    assert(n <= points);
}

/// Appends `v` as a JSON number; null for none and for a value JSON has no word for
/// (infinite, NaN).
pub fn num(a: Allocator, out: *Out, v: ?f64) Allocator.Error!void {
    var buf: [json.number_max]u8 = undefined;
    try out.appendSlice(a, if (v) |x| json.number(&buf, x) else "null");
}

/// `x` to `digits` significant digits: a sample is for reading, and 17 digits a number would
/// push a default `waves.read` past one reply.
pub fn short(x: f64, comptime digits: comptime_int) f64 {
    if (!std.math.isFinite(x)) return x;
    var buf: [64]u8 = undefined;
    const form = "{e:." ++ std.fmt.comptimePrint("{d}", .{digits - 1}) ++ "}";
    const text = std.fmt.bufPrint(&buf, form, .{x}) catch
        return x;
    return std.fmt.parseFloat(f64, text) catch x;
}
