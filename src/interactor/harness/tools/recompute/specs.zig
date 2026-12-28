//! The spec recomputes over a bench's newest run (G0, G1, G2, G5): per-spec slack over corners ×
//! mismatch, the Clopper-Pearson bound on fresh seeds, and the centering slack with its binding
//! set, each from the re-measured raw files (`runs`).
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in an arena

const std = @import("std");
const assert = std.debug.assert;
const json = @import("../../../../entity/json/json.zig");
const run_entity = @import("../../../../entity/run/run.zig");
const recompute = @import("recompute.zig");
const runs = @import("runs.zig");
const reply = @import("../reply.zig");
const Rc = recompute.Rc;
const Why = recompute.Why;
const Obj = reply.Obj;
const Arr = reply.Arr;
const Outcome = recompute.Outcome;
const Run = runs.Run;
const NO_SAMPLE = run_entity.limits.NO_SAMPLE;

/// The yield target without a bench `yield` row: one-sided 3σ.
const YIELD_3SIGMA: f64 = 0.998_650_1;
/// The confidence of the yield bound without a bench `yield` row.
const CONFIDENCE: f64 = 0.95;

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

/// `recompute.bench`: per spec of every bench of the block, the worst normalized slack over
/// every job from the raw files; G1 and G5 also need every corner run with mismatch
/// samples, G5 the extracted view (a `post`/`pex` config).
pub fn bench(rc: *const Rc) !Outcome {
    const a = rc.a;
    var why: Why = .{};
    var rows: Arr = .{ .a = a };
    for (rc.benches) |b| {
        const run = try runs.runOrWhy(rc, b, &why) orelse continue;
        if (run.plan.specs.len == 0) continue;
        try run.audit(rc, b, &why);
        try specRows(rc, b, &run, &why, &rows);
        if (eql(rc.gate, "G1") or eql(rc.gate, "G5")) try coverage(rc, b, &run, &why);
        var extracted = false;
        for (0..run.jobs.len()) |k| if (run.jobs.configOf(@intCast(k))) |c| {
            extracted = extracted or std.mem.startsWith(u8, c, "post") or std.mem.startsWith(
                u8,
                c,
                "pex",
            );
        };
        if (eql(rc.gate, "G5") and !extracted) try why.fail(a, "{s}: no job ran the extracted " ++
            "view (a `post` config from annotate)", .{b});
    }
    if (rows.n == 0 and why.lines.items.len == 0)
        try why.open(a, "no bench of the block has specs and a saved run", .{});
    // Never a silent pass: no rows means a reason was given.
    assert(rows.n > 0 or why.lines.items.len > 0);
    var o = try Obj.begin(a);
    try o.raw("specs", try rows.end());
    return rc.outcome("recompute.bench", &why, try o.end());
}

/// `recompute.yield`: the Clopper-Pearson lower bound on the pass rate of the newest run's
/// Monte Carlo samples (a sample passes when every job of it passes every spec), against the
/// bench's `yield` row (one-sided 3σ at 95 % without one); at G2 the samples must be fresh.
pub fn yieldBound(rc: *const Rc) !Outcome {
    const a = rc.a;
    var why: Why = .{};
    var rows: Arr = .{ .a = a };
    for (rc.benches) |b| {
        const run = try runs.runOrWhy(rc, b, &why) orelse continue;
        if (run.plan.specs.len == 0) continue;
        try run.audit(rc, b, &why);
        var target = YIELD_3SIGMA;
        var confidence = CONFIDENCE;
        for (run.plan.optimizes) |op| if (op.yield_min) |y| {
            target = y[0];
            confidence = y[1];
            break;
        };
        // Per sample: whether every job of it passed every spec.
        var samples: std.AutoArrayHashMapUnmanaged(u32, bool) = .empty;
        for (0..run.jobs.len()) |k| {
            const j: u32 = @intCast(k);
            if (run.sample(j) == NO_SAMPLE) continue;
            var ok = run.ok(j);
            for (0..run.plan.specs.len) |s| ok = ok and run.now.passOf(j, @intCast(s)) == .pass;
            const g = try samples.getOrPut(a, run.sample(j));
            g.value_ptr.* = if (g.found_existing) g.value_ptr.* and ok else ok;
        }
        const total: u32 = @intCast(samples.count());
        var pass: u32 = 0;
        for (samples.values()) |ok| pass += @intFromBool(ok);
        assert(pass <= total);
        const low = run_entity.yield.clopperPearsonLow(pass, total, confidence);
        assert(low >= 0);
        assert(low <= 1);
        // Zero-fail samples the target needs: (1 − c)^(1/n) ≥ target.
        const needed = @ceil(@log(1 - confidence) / @log(target));
        if (total == 0) {
            try why.fail(a, "{s}: no Monte Carlo samples: nominal or corner results never bound " ++
                "a yield", .{b});
        } else if (low < target) {
            try why.fail(
                a,
                "{s}: the yield bound {d:.5} is below {d} at {d} ({d}/{d} samples " ++
                    "pass; {d} zero-fail samples are needed)",
                .{ b, low, target, confidence, pass, total, needed },
            );
        }
        for (run.plan.corners) |c| {
            const sampled = for (0..run.jobs.len()) |k| {
                const j: u32 = @intCast(k);
                const at = run.jobs.cornerOf(j) orelse continue;
                if (eql(at, c.name) and run.sample(j) != NO_SAMPLE) break true;
            } else false;
            if (!sampled) try why.fail(a, "{s}: no mismatch samples at corner {s}", .{ b, c.name });
        }
        if (eql(rc.gate, "G2")) try fresh(rc, b, &run, &why);
        var o = try Obj.begin(a);
        try o.str("bench", b);
        try o.num("pass", @floatFromInt(pass));
        try o.num("total", @floatFromInt(total));
        try o.num("yield_low", low);
        try o.num("target", target);
        try o.num("confidence", confidence);
        try o.num("samples_needed", needed);
        try rows.push(try o.end());
    }
    if (rows.n == 0 and why.lines.items.len == 0)
        try why.open(a, "no bench of the block has specs and a saved run", .{});
    assert(rows.n > 0 or why.lines.items.len > 0);
    var o = try Obj.begin(a);
    try o.raw("benches", try rows.end());
    return rc.outcome("recompute.yield", &why, try o.end());
}

/// `recompute.center`: `t`, the smallest normalized slack over specs × jobs of the newest
/// run (the chosen point under mismatch), and its binding set; `t` must be at or above 0 and
/// match the optimizer's `center.json` when it reports one.
pub fn center(rc: *const Rc) !Outcome {
    const a = rc.a;
    var why: Why = .{};
    var t = std.math.inf(f64);
    const Worst = struct { name: []const u8, w: f64 };
    var worst: std.ArrayList(Worst) = .empty;
    for (rc.benches) |b| {
        const run = try runs.runOrWhy(rc, b, &why) orelse continue;
        if (run.plan.specs.len == 0) continue;
        try run.audit(rc, b, &why);
        const sampled = for (run.jobs.sample.items) |s| {
            if (s != NO_SAMPLE) break true;
        } else false;
        if (!sampled) try why.fail(a, "{s}: the point has no mismatch samples: t needs k-sigma " ++
            "mismatch", .{b});
        for (run.plan.specs, 0..) |spec, s| {
            const name = run.plan.outputs[spec.output].name;
            const w = try worstSlack(rc, &run, @intCast(s)) orelse -std.math.inf(f64);
            t = @min(t, w);
            try worst.append(
                a,
                .{ .name = try std.fmt.allocPrint(a, "{s}:{s}", .{ b, name }), .w = w },
            );
        }
    }
    if (!std.math.isFinite(t) and worst.items.len == 0) {
        try why.open(a, "no bench of the block has specs and a saved run", .{});
    } else if (t < 0) {
        try why.fail(a, "t = {d:.4}: below the floor 0, a spec fails at some corner", .{t});
    }
    // `t` is the minimum over `worst`, so every row is at or above it.
    for (worst.items) |x| assert(x.w >= t);
    const near = @max(0.01, 0.1 * @abs(t));
    var binding: Arr = .{ .a = a };
    for (worst.items) |x| if (x.w <= t + near) try binding.pushStr(x.name);
    const report = try std.fmt.allocPrint(
        a,
        ".schemify/tools/centering/{s}/outputs/center.json",
        .{rc.name},
    );
    if (std.math.isFinite(t)) switch (try rc.read(report)) {
        .ok => |bytes| {
            var tree: json.Tree = .empty;
            switch (try json.parse(&tree, a, bytes)) {
                .ok => |n| if (tree.get(n, "t")) |v| if (tree.asNum(v)) |r| {
                    if (@abs(r - t) > 1e-6 * @max(@abs(t), 1.0))
                        try why.fail(
                            a,
                            "center.json reports t = {d}, the raw files give {d:.6}",
                            .{ r, t },
                        );
                },
                .err => {},
            }
        },
        .err => {},
    };
    var o = try Obj.begin(a);
    try o.num("t", if (std.math.isFinite(t)) t else null);
    try o.raw("binding", try binding.end());
    return rc.outcome("recompute.center", &why, try o.end());
}

/// The smallest slack of spec `s` over the run's jobs; null when a finished job has none.
fn worstSlack(rc: *const Rc, run: *const Run, s: u16) !?f64 {
    var w = std.math.inf(f64);
    for (0..run.jobs.len()) |k| {
        const j: u32 = @intCast(k);
        if (!run.ok(j)) continue;
        w = @min(
            w,
            try run_entity.centering.slack(rc.a, &run.plan, &run.now, j, s) orelse return null,
        );
    }
    assert(!std.math.isNan(w));
    return if (std.math.isFinite(w)) w else null;
}

/// One row per spec of `run` (worst slack, where), and its failures added to `why`.
fn specRows(rc: *const Rc, b: []const u8, run: *const Run, why: *Why, rows: *Arr) !void {
    assert(b.len > 0);
    assert(run.plan.specs.len > 0);
    const a = rc.a;
    for (run.plan.specs, 0..) |spec, s| {
        const name = run.plan.outputs[spec.output].name;
        var at: ?struct { w: f64, j: u32 } = null;
        for (0..run.jobs.len()) |k| {
            const j: u32 = @intCast(k);
            if (!run.ok(j)) continue;
            if (try run_entity.centering.slack(a, &run.plan, &run.now, j, @intCast(s))) |x| {
                if (at == null or x < at.?.w) at = .{ .w = x, .j = j };
            } else try why.fail(a, "{s}: {s} has no value at job {d}", .{ b, name, j });
        }
        if (at) |w| {
            if (w.w < 0) try why.fail(a, "{s}: {s} fails: slack {d:.4} at job {d} (corner {s})", .{
                b, name, w.w, w.j, run.jobs.cornerOf(w.j) orelse "default",
            });
        } else try why.fail(a, "{s}: {s}: no finished job", .{ b, name });
        var o = try Obj.begin(a);
        try o.str("bench", b);
        try o.str("spec", name);
        try o.num("worst_slack", if (at) |w| w.w else null);
        const corner = if (at) |w| run.jobs.cornerOf(w.j) else null;
        if (corner) |c| try o.str("worst_corner", c) else try o.raw("worst_corner", "null");
        try rows.push(try o.end());
    }
}

/// G1/G5: every corner of the bench ran, each with mismatch samples ("never nominal-only").
fn coverage(rc: *const Rc, b: []const u8, run: *const Run, why: *Why) !void {
    assert(b.len > 0);
    assert(run.plan.specs.len > 0);
    const a = rc.a;
    if (run.plan.corners.len == 0) {
        if (!sampledAt(run, null)) try why.fail(
            a,
            "{s}: nominal only: no corners and no mismatch samples",
            .{b},
        );
        return;
    }
    for (run.plan.corners) |c| {
        const ran = for (0..run.jobs.len()) |k| {
            const j: u32 = @intCast(k);
            if (run.ok(j) and eql(run.jobs.cornerOf(j) orelse "", c.name)) break true;
        } else false;
        if (!ran) {
            try why.fail(a, "{s}: corner {s} never ran", .{ b, c.name });
        } else if (!sampledAt(run, c.name)) {
            try why.fail(a, "{s}: no mismatch Monte Carlo at corner {s}", .{ b, c.name });
        }
    }
}

fn sampledAt(run: *const Run, corner: ?[]const u8) bool {
    for (0..run.jobs.len()) |k| {
        const j: u32 = @intCast(k);
        if (!run.ok(j) or run.sample(j) == NO_SAMPLE) continue;
        const c = corner orelse return true;
        if (eql(run.jobs.cornerOf(j) orelse "", c)) return true;
    }
    return false;
}

/// G2's fresh seeds: the run is not a search (no (sample, corner, config) twice) and none of
/// its sample seeds appears in an earlier run of the bench.
fn fresh(rc: *const Rc, b: []const u8, run: *const Run, why: *Why) !void {
    assert(b.len > 0);
    assert(run.dir.len > 0);
    const a = rc.a;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var seeds: std.AutoHashMapUnmanaged(u32, void) = .empty;
    for (0..run.jobs.len()) |k| {
        const j: u32 = @intCast(k);
        if (run.sample(j) == NO_SAMPLE) continue;
        const key = try std.fmt.allocPrint(a, "{d}|{s}|{s}", .{
            run.sample(j), run.jobs.cornerOf(j) orelse "", run.jobs.configOf(j) orelse "",
        });
        if ((try seen.getOrPut(a, key)).found_existing) {
            return why.fail(a, "{s}: the newest run is the search itself (sample {d} repeats): " ++
                "verify the point on fresh seeds (sim.mc)", .{ b, run.sample(j) });
        }
        if (run.jobs.seedOf(j)) |s| try seeds.put(a, s, {});
    }
    for (try runs.runDirs(rc, b)) |dir| {
        if (eql(dir, run.dir)) continue;
        const jobs = try runs.reported(rc, dir) orelse continue;
        for (0..jobs.len()) |k| if (jobs.seedOf(@intCast(k))) |s| if (seeds.contains(s)) {
            return why.fail(
                a,
                "{s}: the verify run reuses seeds of {s}: fresh seeds only",
                .{ b, dir },
            );
        };
    }
}
