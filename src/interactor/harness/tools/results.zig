//! `results.read` and `results.list`: a bench's saved runs. A run is the newest one or the one its
//! `run` argument names (`runs.pick`), re-measured from its raw files (`recompute/runs.zig`), never
//! the values a results file claims. `results.read` gives the spec table every other tool gives
//! (`spec_rows.zig`: pass, fail or unmeasured, with the margin), the region check among it, the
//! Clopper-Pearson bound of a Monte Carlo run, the job rows with the failing ones first, and per
//! spec the difference from another run.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in the call's arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const run_entity = @import("../../../entity/run/run.zig");
const call_mod = @import("call.zig");
const jobs = @import("jobs.zig");
const reads = @import("reads.zig");
const recompute = @import("recompute/recompute.zig");
const runs = @import("recompute/runs.zig");
const op_region = @import("op_region.zig");
const spec_rows = @import("spec_rows.zig");
const waves = @import("waves.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Args = toolcenter.Args;
const Out = std.ArrayList(u8);
const num = waves.num;
const table = run_entity.spec_table;

/// Job rows a concise `results.read` lists (failures first), and a detailed one.
const JOBS_CONCISE: usize = 20;
const JOBS_DETAILED: usize = 200;

const field = @import("reply.zig").field;

/// `results.list`: the bench's saved runs by id, newest first, each fresh or stale against the
/// bench (its file changed after the run's results file was written).
pub fn list(rc: *const recompute.Rc, a: Allocator, rel: []const u8) Allocator.Error!Reply {
    assert(rel.len > 0);
    const dirs = try runs.runDirs(rc, rel);
    var out: Out = .empty;
    try out.appendSlice(a, "{\"bench\":");
    try json.writeStr(rel, a, &out);
    try out.appendSlice(a, ",\"runs\":[");
    for (dirs, 0..) |d, i| {
        const res = try std.fmt.allocPrint(a, "{s}/{s}", .{ d, run_entity.limits.RESULTS });
        const saved = try rc.mtime(res);
        const stale = try runs.isStale(rc, rel, d);
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"run\":");
        try json.writeStr(try runs.idOf(rc, d), a, &out);
        if (try runs.stagedView(rc, d)) |v| try field(a, &out, "view", v);
        try field(a, &out, "dir", d);
        try out.print(a, ",\"jobs\":{d},\"saved\":", .{(try rc.list(d, .directory)).len});
        if (saved) |s| {
            try out.print(a, "{d}", .{@divTrunc(s, std.time.ns_per_s)});
        } else try out.appendSlice(a, "null");
        try out.print(a, ",\"stale\":{}}}", .{stale});
    }
    try out.appendSlice(a, "]}");
    return .{ .done = out.items };
}

/// `results.read` of run `r`.
pub fn read(
    rc: *const recompute.Rc,
    a: Allocator,
    rel: []const u8,
    r: *const runs.Run,
    args: Args,
) Allocator.Error!Reply {
    assert(rel.len > 0);
    const confidence = args.optNum("confidence") orelse 0.95;
    if (!(confidence > 0 and confidence < 1)) return .{ .err = try std.fmt.allocPrint(
        a,
        "results.read `confidence`: {d} is not in (0, 1). Example: 0.95",
        .{confidence},
    ) };
    const against: ?runs.Run = if (args.optStr("compare")) |x| switch (try other(rc, a, rel, x)) {
        .ok => |o| o,
        .err => |e| return .{ .err = e },
    } else null;
    const n = r.jobs.len();
    var out: Out = .empty;
    try out.appendSlice(a, "{\"bench\":");
    try json.writeStr(rel, a, &out);
    try field(a, &out, "run", try runs.idOf(rc, r.dir));
    if (try runs.stagedView(rc, r.dir)) |v| try field(a, &out, "view", v);
    const abs = switch (try reads.resolve(rc.h, a, rel)) {
        .ok => |p| p,
        .err => rel,
    };
    try out.print(a, ",\"running\":{},\"jobs\":{d},\"stale\":{},", .{
        jobs.running(rc.h, abs), n, r.stale,
    });
    const specs = try specTable(rc, rel, r);
    try spec_rows.verdicts(a, specs.rows, &out);
    try out.appendSlice(a, ",\"specs\":[");
    for (specs.rows, 0..) |*row, i| {
        if (i > 0) try out.append(a, ',');
        try spec_rows.open(a, row, &out);
        if (row.spec) |s| try yieldOf(a, r, s, confidence, &out);
        try out.append(a, '}');
    }
    try out.append(a, ']');
    if (specs.region) |*x| try op_region.declared(a, x, &out);
    try spec_rows.notRun(a, inOf(r), &out);
    if (against) |*x| try compared(rc, rel, specs.rows, x, &out);
    try units(a, r, &out);
    const page = try jobRows(a, r, args, &out);
    try errorRows(a, r, &out);
    try compare(a, r, &out);
    try reads.more(a, &out, n, page, "job rows");
    try out.append(a, '}');
    return .{ .done = out.items };
}

/// The run another is compared with, or why there is none.
fn other(
    rc: *const recompute.Rc,
    a: Allocator,
    rel: []const u8,
    named: []const u8,
) Allocator.Error!union(enum) { ok: runs.Run, err: []const u8 } {
    return switch (try runs.remeasured(rc, rel, named)) {
        .ok => |r| .{ .ok = r },
        .none => .{ .err = try runs.noSavedRun(a, rel) },
        .err => |e| .{ .err = try std.fmt.allocPrint(a, "results.read `compare`: {s}", .{e}) },
    };
}

fn inOf(r: *const runs.Run) table.In {
    return .{ .plan = &r.plan, .jobs = &r.jobs, .results = &r.now, .lost = r.lost };
}

/// A run's spec table, the region check among it.
fn specTable(
    rc: *const recompute.Rc,
    rel: []const u8,
    r: *const runs.Run,
) !struct { rows: []const table.Row, region: ?op_region.Region } {
    const in = inOf(r);
    var rows = try table.rows(rc.a, in);
    const from: op_region.From = .{ .rel = rel, .jobs = &r.jobs, .dir = r.dir };
    const bench: []const u8 = switch (try runs.benchText(rc, rel, r.dir)) {
        .ok => |text| text,
        .err => "",
    };
    const region = try op_region.ofRun(rc, from, bench, table.nominalJob(in));
    if (region) |x| try op_region.insert(rc.a, &rows, x.row);
    return .{ .rows = rows.items, .region = region };
}

/// The spec table of run `r` as `results.read` gives it, the region check among it.
pub fn specRows(
    rc: *const recompute.Rc,
    rel: []const u8,
    r: *const runs.Run,
) ![]const table.Row {
    return (try specTable(rc, rel, r)).rows;
}

/// `,"pass","total","yield_low"` of spec `s` over the Monte Carlo samples of the run; nothing
/// for another run. A sample without a raw file counts as a fail.
fn yieldOf(a: Allocator, r: *const runs.Run, s: u16, confidence: f64, out: *Out) !void {
    assert(confidence > 0);
    var pass: u32 = 0;
    var total: u32 = 0;
    for (0..r.jobs.len()) |k| {
        const j: u32 = @intCast(k);
        const st = r.jobs.state.items[j];
        if (r.sample(j) == run_entity.limits.NO_SAMPLE) continue;
        if (!st.finished() or st == .cancelled) continue;
        total += 1;
        pass += @intFromBool(r.ok(j) and r.now.passOf(j, s) == .pass);
    }
    if (total == 0) return;
    assert(pass <= total);
    const low = run_entity.yield.clopperPearsonLow(pass, total, confidence);
    try out.print(a, ",\"pass\":{d},\"total\":{d},\"yield_low\":{d}", .{ pass, total, low });
}

/// `,"compared"`: per spec of this run (`rows`) its worst value against the same spec's in run
/// `x`, the difference, and both verdicts.
fn compared(
    rc: *const recompute.Rc,
    rel: []const u8,
    rows: []const table.Row,
    x: *const runs.Run,
    out: *Out,
) !void {
    const a = rc.a;
    const then = try specTable(rc, rel, x);
    try out.appendSlice(a, ",\"compared\":{");
    try out.appendSlice(a, "\"run\":");
    try json.writeStr(try runs.idOf(rc, x.dir), a, out);
    try out.appendSlice(a, ",\"specs\":[");
    for (rows, 0..) |*row, i| {
        const old = for (then.rows) |*o| {
            if (std.mem.eql(u8, o.name, row.name)) break o;
        } else null;
        const was: ?f64 = if (old) |o| o.worst else null;
        const delta: ?f64 = if (was != null and row.worst != null) row.worst.? - was.? else null;
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"spec\":");
        try json.writeStr(row.name, a, out);
        if (row.unit) |u| try field(a, out, "unit", u);
        try spec_rows.number(a, out, "worst", row.worst);
        try spec_rows.number(a, out, "was", was);
        try spec_rows.number(a, out, "delta", delta);
        try field(a, out, "verdict", @tagName(row.verdict));
        try field(a, out, "was_verdict", if (old) |o| @tagName(o.verdict) else "unmeasured");
        try out.append(a, '}');
    }
    try out.appendSlice(a, "]}");
}

/// `,"units"`: the unit of each output in the job rows, null when it is not known.
fn units(a: Allocator, r: *const runs.Run, out: *Out) Allocator.Error!void {
    try out.appendSlice(a, ",\"units\":{");
    for (r.plan.outputs, 0..) |o, k| {
        if (k > 0) try out.append(a, ',');
        try json.writeStr(o.name, a, out);
        try out.append(a, ':');
        const u = try table.unitOf(a, inOf(r), @intCast(k));
        if (u) |x| try json.writeStr(x, a, out) else try out.appendSlice(a, "null");
    }
    try out.append(a, '}');
}

/// `,"job_rows"` from `offset`, failing jobs first; the row after the last one shown.
fn jobRows(a: Allocator, r: *const runs.Run, args: Args, out: *Out) Allocator.Error!usize {
    const n = r.jobs.len();
    try out.appendSlice(a, ",\"job_rows\":[");
    var order: std.ArrayList(u32) = .empty;
    for (0..n) |k| if (failing(r, @intCast(k))) try order.append(a, @intCast(k));
    for (0..n) |k| if (!failing(r, @intCast(k))) try order.append(a, @intCast(k));
    const max = if (args.detailed()) JOBS_DETAILED else JOBS_CONCISE;
    const offset = @min(@as(usize, @intCast(args.int("offset", 0))), order.items.len);
    const page = order.items[offset..][0..@min(max, order.items.len - offset)];
    for (page, 0..) |j, i| {
        if (i > 0) try out.append(a, ',');
        try jobRow(a, r, j, out);
    }
    try out.append(a, ']');
    return offset + page.len;
}

fn errorRows(a: Allocator, r: *const runs.Run, out: *Out) Allocator.Error!void {
    try out.appendSlice(a, ",\"errors\":[");
    const errs = r.now.error_job.items;
    const shown = @min(errs.len, JOBS_CONCISE);
    for (errs[0..shown], r.now.error_message.items[0..shown], 0..) |j, m, i| {
        if (i > 0) try out.append(a, ',');
        try json.writeStr(try std.fmt.allocPrint(a, "job {d}: {s}", .{ j, m }), a, out);
    }
    try out.append(a, ']');
}

/// `,"compare"` when the run holds two or more configs: per output and corner, each config's
/// value side by side and its difference from the reference, the first config in job order
/// (`sim.run`'s `configs` order). Monte Carlo samples are left out.
fn compare(a: Allocator, r: *const runs.Run, out: *Out) Allocator.Error!void {
    var configs: std.ArrayList([]const u8) = .empty;
    var corners: std.ArrayList(?[]const u8) = .empty;
    for (0..r.jobs.len()) |k| {
        const j: u32 = @intCast(k);
        if (r.sample(j) != run_entity.limits.NO_SAMPLE) continue;
        const c = r.jobs.configOf(j) orelse continue;
        if (indexOf(configs.items, c) == null) try configs.append(a, c);
        const corner = r.jobs.cornerOf(j);
        for (corners.items) |x| {
            if (runs.sameText(x, corner)) break;
        } else try corners.append(a, corner);
    }
    if (configs.items.len < 2) return;
    const ref = configs.items[0];
    try out.appendSlice(a, ",\"compare\":{\"reference\":");
    try json.writeStr(ref, a, out);
    try out.appendSlice(a, ",\"rows\":[");
    var first = true;
    for (r.plan.outputs, 0..) |o, k| for (corners.items) |corner| {
        if (!first) try out.append(a, ',');
        first = false;
        try out.appendSlice(a, "{\"output\":");
        try json.writeStr(o.name, a, out);
        try out.appendSlice(a, ",\"corner\":");
        if (corner) |c| try json.writeStr(c, a, out) else try out.appendSlice(a, "null");
        const base = valueAt(r, @intCast(k), ref, corner);
        for ([_][]const u8{ "values", "delta" }) |part| {
            try out.print(a, ",\"{s}\":{{", .{part});
            var n: usize = 0;
            for (configs.items) |c| {
                if (part[0] == 'd' and std.mem.eql(u8, c, ref)) continue;
                if (n > 0) try out.append(a, ',');
                n += 1;
                try json.writeStr(c, a, out);
                const v = valueAt(r, @intCast(k), c, corner);
                const shown = if (part[0] == 'v') v else if (v != null and base != null)
                    v.? - base.?
                else
                    null;
                try out.append(a, ':');
                try num(a, out, shown);
            }
            try out.append(a, '}');
        }
        try out.append(a, '}');
    };
    try out.appendSlice(a, "]}");
}

/// Output `k` of the unsampled job of `config` at `corner`, or null.
fn valueAt(r: *const runs.Run, k: u16, config: []const u8, corner: ?[]const u8) ?f64 {
    for (0..r.jobs.len()) |i| {
        const j: u32 = @intCast(i);
        if (r.sample(j) != run_entity.limits.NO_SAMPLE) continue;
        const c = r.jobs.configOf(j) orelse continue;
        if (std.mem.eql(u8, c, config) and runs.sameText(r.jobs.cornerOf(j), corner))
            return r.now.valueOf(j, k);
    }
    return null;
}

fn indexOf(names: []const []const u8, s: []const u8) ?usize {
    for (names, 0..) |x, i| if (std.mem.eql(u8, x, s)) return i;
    return null;
}

fn failing(r: *const runs.Run, j: u32) bool {
    if (!r.ok(j)) return true;
    for (0..r.plan.specs.len) |s| if (r.now.passOf(j, @intCast(s)) == .fail) return true;
    return false;
}

fn jobRow(a: Allocator, r: *const runs.Run, j: u32, out: *Out) Allocator.Error!void {
    assert(j < r.jobs.len());
    assert(r.plan.outputs.len == r.now.outputs.len);
    try out.print(a, "{{\"job\":{d},\"corner\":", .{j});
    if (r.jobs.cornerOf(j)) |c| try json.writeStr(c, a, out) else try out.appendSlice(a, "null");
    try out.appendSlice(a, ",\"config\":");
    if (r.jobs.configOf(j)) |c| try json.writeStr(c, a, out) else try out.appendSlice(a, "null");
    const s = r.sample(j);
    if (s == run_entity.limits.NO_SAMPLE) {
        try out.appendSlice(a, ",\"sample\":null");
    } else try out.print(a, ",\"sample\":{d}", .{s});
    try out.print(a, ",\"state\":\"{s}\",\"outputs\":{{", .{r.jobs.state.items[j].asStr()});
    for (r.plan.outputs, 0..) |o, k| {
        if (k > 0) try out.append(a, ',');
        try json.writeStr(o.name, a, out);
        try out.append(a, ':');
        const v = r.now.valueOf(j, @intCast(k));
        try num(a, out, if (v) |x| waves.short(x, 6) else null);
    }
    try out.appendSlice(a, "},\"fails\":[");
    var first = true;
    for (r.plan.specs, 0..) |sp, k| if (r.now.passOf(j, @intCast(k)) == .fail) {
        if (!first) try out.append(a, ',');
        first = false;
        try json.writeStr(r.plan.outputs[sp.output].name, a, out);
    };
    try out.appendSlice(a, "]}");
}
