//! What the session's own sensitivities and searches say about a spec that was not met
//! (`gate.infeasible`): a knob that still moved it toward its bound and was not followed there, or
//! a search that stopped at every bound. In: the settled tasks' answers (`sim.sensitivity`,
//! `sim.optimize`) and the attempts' var values. Out: the refusal naming the knob, or the proof.
// ponytail: the tasks of this session only; their answers are kept nowhere else.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in the call's arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const run_entity = @import("../../../entity/run/run.zig");
const attempts = @import("attempts.zig");
const call_mod = @import("call.zig");
const recompute = @import("recompute/recompute.zig");
const runs = @import("recompute/runs.zig");
const Attempt = attempts.Attempt;
const Harness = call_mod.Harness;

/// A slope under this part of the spec's value per part of the var's is none to follow.
const SLOPE_MIN = 0.05;
/// A var is at its bound within this part of it.
const EDGE = 0.01;
/// A var with no bound was followed once it moved by this factor.
const FAR = 2;
/// A search that last got better this late in its budget had not ended.
const LATE = 0.9;

/// The spec that was not met, which way its value must go, and the bench's vars.
pub const Aim = struct {
    bench: []const u8,
    spec: []const u8,
    up: bool,
    vars: []const run_entity.plan.Var,
};

/// The verdict of a search of `spec` named among the runs that stopped at every bound, or null.
pub fn proven(
    h: *Harness,
    a: Allocator,
    spec: []const u8,
    all: []const Attempt,
) Allocator.Error!?[]const u8 {
    const s = try lastSearch(h, a, spec) orelse return null;
    if (s.vars == 0 or s.hit != s.vars) return null;
    for (all) |*x| if (std.mem.eql(u8, x.run, s.run)) return try std.fmt.allocPrint(a, "not met " ++
        "within the bounds of sim.optimize `{s}`: every var stopped at one", .{s.record});
    return null;
}

/// Why a slope that is known was not followed, naming the knob; null when none was.
pub fn unfollowed(
    h: *Harness,
    rc: *const recompute.Rc,
    aim: Aim,
    all: []const Attempt,
) !?[]const u8 {
    assert(all.len > 0);
    const a = rc.a;
    if (try lastSearch(h, a, aim.spec)) |s| {
        const mine = switch (try runs.pick(rc, aim.bench, s.run)) {
            .dir => true,
            .none, .err => false,
        };
        const late = s.improved >= LATE * s.evaluations;
        if (mine and late and s.free.len > 0) return try std.fmt.allocPrint(a, "sim.optimize " ++
            "`{s}` was still getting better at evaluation {d} of {d} and `{s}` is at no bound: " ++
            "give it a larger budget and run it again", .{
            s.record, s.improved, s.evaluations, s.free,
        });
    }
    var k = h.tasks.rows.items.len;
    while (k > 0) {
        k -= 1;
        const r = &h.tasks.rows.items[k];
        if (r.state != .done or !std.mem.eql(u8, r.tool, "sim.sensitivity")) continue;
        var t: json.Tree = .empty;
        const n = switch (try json.parse(&t, a, r.out)) {
            .ok => |n| n,
            .err => continue,
        };
        if (!std.mem.eql(u8, text(&t, n, "bench"), aim.bench)) continue;
        if (!std.mem.eql(u8, text(&t, n, "spec"), aim.spec)) continue;
        const rows = t.get(n, "ranked") orelse continue;
        for (t.items(rows)) |row| if (try slope(a, &t, row, aim, all)) |why| return why;
        return null; // the newest one is what is known
    }
    return null;
}

/// Why the slope `row` was not followed to its bound, or null.
fn slope(
    a: Allocator,
    t: *const json.Tree,
    row: json.Node,
    aim: Aim,
    all: []const Attempt,
) !?[]const u8 {
    assert(all.len > 0);
    const s = t.asNum(t.get(row, "sensitivity") orelse return null) orelse return null;
    if (@abs(s) < SLOPE_MIN) return null;
    const up = (s > 0) == aim.up;
    var names = std.mem.tokenizeScalar(u8, text(t, row, "params"), '+');
    while (names.next()) |name| {
        const v: u16 = for (aim.vars, 0..) |x, i| {
            if (std.mem.eql(u8, x.name, name)) break @intCast(i);
        } else continue;
        const bound = if (up) aim.vars[v].max else aim.vars[v].min;
        const limit: ?f64 = if (bound) |b| switch (try run_entity.num.constValue(a, b)) {
            .ok => |x| x,
            .err => null,
        } else null;
        if (followed(all, v, up, limit)) continue;
        const way = if (up) "raise" else "lower";
        const side = if (up) "max" else "min";
        const to = if (bound) |b|
            try std.fmt.allocPrint(a, "its {s} {s}", .{ side, b })
        else
            "at least twice as far (it has no bound)";
        const f = "sim.sensitivity says `{s}` still moves `{s}` toward its bound ({s} it), and " ++
            "no run named goes to {s}: simulate there and name that run too";
        return try std.fmt.allocPrint(a, f, .{ name, aim.spec, way, to });
    }
    return null;
}

/// Whether an attempt took var `v` to `limit`, or, with none, as far as `FAR`.
fn followed(all: []const Attempt, v: u16, up: bool, limit: ?f64) bool {
    var low = std.math.inf(f64);
    var high = -std.math.inf(f64);
    for (all) |*x| {
        if (v >= x.vars.len) continue;
        const at = x.vars[v] orelse continue;
        low, high = .{ @min(low, at), @max(high, at) };
        const edge = limit orelse continue;
        const slack = EDGE * @abs(edge);
        if (if (up) at >= edge - slack else at <= edge + slack) return true;
    }
    return limit == null and low > 0 and high >= FAR * low;
}

/// The newest settled search whose binding spec is `spec`.
const Search = struct {
    run: []const u8,
    record: []const u8,
    evaluations: f64,
    improved: f64,
    /// Vars it varied, and how many of them sit on a bound.
    vars: usize,
    hit: usize,
    /// The var at no bound that mattered most; "" when none is.
    free: []const u8,
};

fn lastSearch(h: *Harness, a: Allocator, spec: []const u8) Allocator.Error!?Search {
    assert(spec.len > 0);
    var k = h.tasks.rows.items.len;
    while (k > 0) {
        k -= 1;
        const r = &h.tasks.rows.items[k];
        if (r.state != .done or !std.mem.eql(u8, r.tool, "sim.optimize")) continue;
        var t: json.Tree = .empty;
        const n = switch (try json.parse(&t, a, r.out)) {
            .ok => |n| n,
            .err => continue,
        };
        // A search over sizes has no record and no run: it proves nothing of the bench's vars.
        if (t.get(n, "record") == null) continue;
        const binding = t.get(n, "binding") orelse return null;
        if (!std.mem.eql(u8, text(&t, binding, "spec"), spec)) return null;
        if (t.asBool(t.get(n, "feasible") orelse return null) orelse true) return null;
        const best = t.get(n, "best") orelse return null;
        const vars = if (t.tagOf(best) == .obj) t.get(best, "vars") else null;
        const hits = t.get(n, "bound_hits") orelse return null;
        const impact = t.get(n, "impact");
        var free: []const u8 = "";
        if (vars) |x| {
            const pairs = t.pairs(x);
            var i: usize = 0;
            while (i < pairs.len) : (i += 2) {
                const name = t.asStr(pairs[i]).?;
                if (free.len == 0 and t.get(hits, name) == null) free = name;
            }
        }
        // The impact list is ranked: its first var at no bound.
        if (impact) |x| for (t.items(x)) |row| {
            const name = text(&t, row, "var");
            if (name.len == 0 or t.get(hits, name) != null) continue;
            free = name;
            break;
        };
        return .{
            .run = text(&t, n, "run"),
            .record = text(&t, n, "record"),
            .evaluations = t.asNum(t.get(n, "evaluations") orelse return null) orelse 0,
            .improved = t.asNum(t.get(n, "improved_at") orelse return null) orelse 0,
            .vars = if (vars) |x| t.pairs(x).len / 2 else 0,
            .hit = t.pairs(hits).len / 2,
            .free = free,
        };
    }
    return null;
}

/// The text of member `key` of object `n`; "" for anything else.
fn text(t: *const json.Tree, n: json.Node, key: []const u8) []const u8 {
    if (t.tagOf(n) != .obj) return "";
    return t.asStr(t.get(n, key) orelse return "") orelse "";
}
