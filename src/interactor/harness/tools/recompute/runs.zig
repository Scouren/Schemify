//! A bench's saved runs, re-measured: the frozen bench and each job's raw file in, the run's jobs
//! with values and verdicts evaluated again out.
//!
//! A run is re-measured, never read: the results file's `value`, `pass` and `error` lines are
//! dropped, every finished job's raw file is evaluated again with the bench's own outputs and
//! specs (`run_entity.record`), and each value the run's file reported is compared with the
//! re-measured one. A job whose raw file is missing or does not parse counts as lost; a run
//! older than the bench, the block's cell or a cell file either reaches (`reach`) is stale. A
//! job's raw file is read and freed before the next one's.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const run_entity = @import("../../../../entity/run/run.zig");
const doc = @import("../../../../entity/doc/doc.zig");
const elab = @import("../../../../entity/elab/elab.zig");
const platform = @import("../../../platform/platform.zig");
const run_mod = @import("../../../run/run.zig");
const spines = @import("../../../spines/spines.zig");
const wave = @import("../../../../entity/wave/wave.zig");
const recompute = @import("recompute.zig");
const reach = @import("reach.zig");
const run_record = @import("../run_record.zig");
const Rc = recompute.Rc;
const Why = recompute.Why;
const Jobs = run_entity.Jobs;
const Results = run_entity.Results;
const Plan = run_entity.Plan;
const limits = run_entity.limits;

/// Relative difference past which a reported value is not the re-measured one.
const VALUE_RTOL: f64 = 1e-9;
/// Saved runs of one bench a recompute reads (newest first).
const RUNS_MAX: usize = 32;
/// The editor's sidecar naming a run's bench.
const BENCH = "bench";

/// One saved run of a bench, re-measured (arena-owned).
pub const Run = struct {
    /// Project-relative run directory.
    dir: []const u8,
    plan: Plan,
    jobs: Jobs,
    /// The re-measured values and verdicts.
    now: Results,
    /// Done jobs whose raw file is missing or does not parse.
    lost: []const u32,
    /// Reported values that differ from the re-measured ones.
    differ: []const []const u8,
    /// The bench, the block's cell or a cell file either reaches changed after the run began.
    stale: bool,

    /// Whether job `j` finished with a raw file (counts toward every spec).
    pub fn ok(r: *const Run, j: u32) bool {
        assert(j < r.jobs.len());
        return r.jobs.state.items[j] == .done and std.mem.indexOfScalar(u32, r.lost, j) == null;
    }

    /// Job `j`'s Monte Carlo sample (`NO_SAMPLE` outside one).
    pub fn sample(r: *const Run, j: u32) u32 {
        return r.jobs.sample.items[j];
    }

    /// The common reasons every run recompute reports: stale, lost raw files, differing
    /// reports, failed jobs.
    pub fn audit(r: *const Run, rc: *const Rc, bench: []const u8, why: *Why) !void {
        assert(bench.len > 0);
        assert(r.lost.len <= r.jobs.len());
        const a = rc.a;
        if (r.stale) try why.open(a, "{s}: the bench or a cell it reaches changed after its " ++
            "newest run: run it again", .{bench});
        for (r.lost[0..@min(r.lost.len, 4)]) |j| try why.fail(
            a,
            "{s}: job {d} has no readable raw file",
            .{ bench, j },
        );
        for (r.differ[0..@min(r.differ.len, 4)]) |d| try why.fail(a, "{s}: {s}", .{ bench, d });
        var failed: u32 = 0;
        for (r.jobs.state.items) |s| {
            if (s == .failed or s == .cancelled) failed += 1;
        }
        if (failed > 0) try why.fail(
            a,
            "{s}: {d} jobs failed or were cancelled",
            .{ bench, failed },
        );
    }
};

/// A bench's run: none saved, re-measured, or why it does not load.
const Latest = union(enum) { none, ok: Run, err: []const u8 };

/// The files beside a run's results: its short id (one word), and what it simulated (`saved`,
/// the default, or `staged <digest>`: edits the person had not accepted).
pub const ID = "id";
pub const VIEW = "view";

/// The least of a run's directory name that names it.
const PREFIX_MIN = 4;

/// What a run is called: its `id` file's word, else its directory's name.
pub fn idOf(rc: *const Rc, dir: []const u8) Allocator.Error![]const u8 {
    assert(dir.len > 0);
    const text = try rc.text(try std.fmt.allocPrint(rc.a, "{s}/{s}", .{ dir, ID }));
    const id = std.mem.trim(u8, text, &std.ascii.whitespace);
    return if (id.len > 0) id else std.fs.path.basename(dir);
}

/// What run `dir` simulated when it was not the saved design; null when it was.
pub fn stagedView(rc: *const Rc, dir: []const u8) Allocator.Error!?[]const u8 {
    assert(dir.len > 0);
    const abs = try std.fs.path.join(rc.a, &.{ rc.h.ports.root, dir });
    if (try run_record.viewOf(rc.io, rc.a, abs) == .saved) return null;
    const text = try rc.text(try std.fmt.allocPrint(rc.a, "{s}/{s}", .{ dir, VIEW }));
    const view = std.mem.trim(u8, text, &std.ascii.whitespace);
    return if (view.len > 0) view else "staged";
}

/// The documents run `dir` simulated in place of the disk's (a run of staged edits).
fn cellsOf(rc: *const Rc, dir: []const u8) ![]const spines.load.Extra {
    const root = std.Io.Dir.cwd().realPathFileAlloc(rc.io, rc.h.ports.root, rc.a) catch
        rc.h.ports.root;
    return run_record.cells(rc.io, rc.a, root, try std.fs.path.join(rc.a, &.{ root, dir }));
}

/// The text of `bench` as run `dir` simulated it: as staged then, else as saved now.
pub fn benchText(rc: *const Rc, bench: []const u8, dir: []const u8) !platform.Res([]const u8) {
    const root = std.Io.Dir.cwd().realPathFileAlloc(rc.io, rc.h.ports.root, rc.a) catch
        rc.h.ports.root;
    const path = try platform.paths.absolute(rc.a, root, bench);
    for (try cellsOf(rc, dir)) |x| {
        if (platform.paths.order(x.path, path) == .eq) return .{ .ok = x.bytes };
    }
    return switch (try rc.read(bench)) {
        .ok => |b| .{ .ok = b },
        .err => |e| .{ .err = e },
    };
}

/// The directory of `bench`'s run `named`: an id, a directory name or enough of it to be the only
/// one; the newest when null or `latest`.
pub fn pick(
    rc: *const Rc,
    bench: []const u8,
    named: ?[]const u8,
) !union(enum) { none, dir: []const u8, err: []const u8 } {
    const dirs = try runDirs(rc, bench);
    if (dirs.len == 0) return .none;
    const want = named orelse return .{ .dir = dirs[0] };
    if (std.mem.eql(u8, want, "latest")) return .{ .dir = dirs[0] };
    var found: ?[]const u8 = null;
    for (dirs) |d| {
        const base = std.fs.path.basename(d);
        if (std.mem.eql(u8, want, base) or std.mem.eql(u8, want, try idOf(rc, d))) {
            return .{ .dir = d };
        }
        if (want.len < PREFIX_MIN or !std.mem.startsWith(u8, base, want)) continue;
        if (found != null) return .{ .err = try std.fmt.allocPrint(rc.a, "{s}: more than one " ++
            "run starts with `{s}` (results.list names them)", .{ bench, want }) };
        found = d;
    }
    if (found) |d| return .{ .dir = d };
    return .{ .err = try std.fmt.allocPrint(rc.a, "{s}: no run `{s}` (results.list names them; " ++
        "the newest is {s})", .{ bench, want, try idOf(rc, dirs[0]) }) };
}

/// The run `named` of project bench `bench` (`pick`), re-measured.
pub fn remeasured(rc: *const Rc, bench: []const u8, named: ?[]const u8) !Latest {
    return switch (try pick(rc, bench, named)) {
        .none => .none,
        .err => |e| .{ .err = e },
        .dir => |d| load(rc, bench, d),
    };
}

/// The newest run of `bench` a verdict may rest on, or the reason it has none added to `why`
/// (open). A run of staged edits is none: what the person has not accepted is no evidence.
pub fn runOrWhy(rc: *const Rc, bench: []const u8, why: *Why) !?Run {
    var staged = false;
    const dir = for (try runDirs(rc, bench)) |d| {
        if (try stagedView(rc, d) == null) break d;
        staged = true;
    } else {
        const also = if (staged) ": a run of staged edits is no evidence" else "";
        try why.open(rc.a, "{s}: no saved run (sim.run it){s}", .{ bench, also });
        return null;
    };
    return switch (try load(rc, bench, dir)) {
        .ok => |r| r,
        .none => unreachable, // `load` loads or says why
        .err => |e| {
            try why.open(rc.a, "{s}", .{e});
            return null;
        },
    };
}

/// What the specs of a bench are checked by (names in the call's arena).
pub const Coverage = struct {
    unmeasured: []const []const u8,
    no_bound: []const []const u8,
    no_spec: []const []const u8,
};

/// Which spec of `bench` has no measurement in its newest saved run (every one without a run),
/// which has no bound, and which output no spec asks about.
pub fn coverage(rc: *const Rc, bench: []const u8) !platform.Res(Coverage) {
    const a = rc.a;
    const dir = for (try runDirs(rc, bench)) |d| {
        if (try stagedView(rc, d) == null) break d;
    } else null;
    const loaded: ?Latest = if (dir) |d| try load(rc, bench, d) else null;
    const run: ?Run = if (loaded) |l| if (l == .ok) l.ok else null else null;
    const plan = if (run) |r| r.plan else switch (try planOf(rc, bench, dir orelse bench)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    var lists: [3]std.ArrayList([]const u8) = @splat(.empty);
    for (plan.specs) |s| {
        const name = plan.outputs[s.output].name;
        if (s.min == null and s.max == null) try lists[1].append(a, name);
        if (run == null) try lists[0].append(a, name);
    }
    if (run) |*r| {
        const in: run_entity.spec_table.In = .{
            .plan = &r.plan,
            .jobs = &r.jobs,
            .results = &r.now,
            .lost = r.lost,
        };
        for ((try run_entity.spec_table.rows(a, in)).items) |row| {
            if (row.unmeasured > 0 or row.measured == 0) try lists[0].append(a, row.name);
        }
    }
    for (plan.outputs, 0..) |o, k| {
        for (plan.specs) |s| {
            if (s.output == k) break;
        } else try lists[2].append(a, o.name);
    }
    return .{ .ok = .{
        .unmeasured = lists[0].items,
        .no_bound = lists[1].items,
        .no_spec = lists[2].items,
    } };
}

/// Job `j`'s raw file in run directory `dir`, parsed and grouped; null when missing or bad.
pub fn rawOf(rc: *const Rc, dir: []const u8, j: u32) !?[]const wave.RawPlot {
    const bytes = try rawBytes(rc, dir, j) orelse return null;
    var d = wave.Diag.init(rc.a);
    var plots = wave.parseRaw(rc.a, bytes, &d) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (plots.items.len == 0) return null;
    try wave.groupDatasets(rc.a, &plots);
    return plots.items;
}

/// Job `j`'s raw file bytes in run directory `dir`; null when missing or unreadable.
pub fn rawBytes(rc: *const Rc, dir: []const u8, j: u32) !?[]u8 {
    const path = try rawPath(rc, dir, j) orelse return null;
    return switch (try rc.read(path)) {
        .ok => |b| b,
        .err => null,
    };
}

/// The bench's saved run directories, newest results file first (the `bench` sidecar names
/// the bench as `spines.open.benchName` writes it, `dir/stem` or `lib:dir/stem`, or as its
/// project path; `bench` is any spelling of its project path).
pub fn runDirs(rc: *const Rc, bench: []const u8) ![]const []const u8 {
    assert(bench.len > 0);
    assert(bench.len < std.fs.max_path_bytes);
    const want = try platform.paths.normal(rc.a, stemOf(bench));
    const libs = try reach.libs(rc);
    const Dated = struct { t: i96, d: []const u8 };
    var dirs: std.ArrayList(Dated) = .empty;
    for (try rc.list(".schemify/runs", .directory)) |d| {
        const side = try rc.text(try std.fmt.allocPrint(rc.a, "{s}/{s}", .{ d, BENCH }));
        if (!try names(rc, libs, std.mem.trim(u8, side, &std.ascii.whitespace), want)) continue;
        const res = try std.fmt.allocPrint(rc.a, "{s}/{s}", .{ d, limits.RESULTS });
        const t = try rc.mtime(res) orelse continue;
        try dirs.append(rc.a, .{ .t = t, .d = d });
    }
    std.mem.sort(Dated, dirs.items, {}, struct {
        fn newer(_: void, x: Dated, y: Dated) bool {
            if (x.t != y.t) return x.t > y.t;
            return std.mem.order(u8, x.d, y.d) == .gt;
        }
    }.newer);
    const n = @min(dirs.items.len, RUNS_MAX);
    const out = try rc.a.alloc([]const u8, n);
    for (out, dirs.items[0..n]) |*o, d| o.* = d.d;
    return out;
}

fn stemOf(bench: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, bench, ".shbench")) bench[0 .. bench.len - 8] else bench;
}

/// Whether sidecar text `side` names the bench at normal project path `want` (no extension).
fn names(rc: *const Rc, libs: []const [2][]const u8, side: []const u8, want: []const u8) !bool {
    const colon = std.mem.indexOfScalar(u8, side, ':');
    const lib = if (colon) |i| side[0..i] else "";
    const rest = stemOf(if (colon) |i| side[i + 1 ..] else side);
    if (colon == null and std.mem.eql(u8, try platform.paths.normal(rc.a, rest), want)) return true;
    for (libs) |l| if (std.mem.eql(u8, l[0], lib)) {
        const path = try std.fs.path.join(rc.a, &.{ l[1], rest });
        if (std.mem.eql(u8, try platform.paths.normal(rc.a, path), want)) return true;
    };
    return false;
}

/// When run `dir` read its design: its first job's deck, written as the run starts, else its
/// results file; null when neither is there.
fn began(rc: *const Rc, dir: []const u8) !?i96 {
    const res = try rc.mtime(try std.fmt.allocPrint(rc.a, "{s}/{s}", .{ dir, limits.RESULTS }));
    const first = try std.fmt.allocPrint(rc.a, "{s}/0/{s}", .{ dir, limits.DECK });
    const deck = try rc.mtime(first) orelse return res;
    return @min(deck, res orelse return deck);
}

/// Whether run `dir` is older than `bench` or a cell file it reaches (or the block's cell).
pub fn isStale(rc: *const Rc, bench: []const u8, dir: []const u8) !bool {
    const t = try began(rc, dir) orelse return true;
    for ([_][]const u8{ bench, rc.cell }, 0..) |f, i| {
        if (i == 1 and std.mem.eql(u8, bench, f)) break;
        if (try reach.newest(rc, f)) |x| if (x > t) return true;
    }
    return false;
}

/// The results file of run `dir` read as written (jobs and reported values).
pub fn reported(rc: *const Rc, dir: []const u8) !?Jobs {
    const res = try std.fmt.allocPrint(rc.a, "{s}/{s}", .{ dir, limits.RESULTS });
    const bytes = switch (try rc.read(res)) {
        .ok => |b| b,
        .err => return null,
    };
    return switch (try run_entity.results_file.read(rc.a, rc.a, bytes)) {
        .ok => |r| r.jobs,
        .err => null,
    };
}

/// A saved run before any raw file is read: its plan, its jobs and the values its file
/// claims (`rep`); `now` has the jobs' vars and no value.
pub const Saved = struct {
    dir: []const u8,
    plan: Plan,
    jobs: Jobs,
    now: Results,
    rep: Results,
};

/// The run `named` of `bench` (`pick`), its raw files not read: what a tool that looks at one
/// job's waves needs.
pub fn unread(
    rc: *const Rc,
    bench: []const u8,
    named: ?[]const u8,
) !union(enum) { none, ok: Saved, err: []const u8 } {
    return switch (try pick(rc, bench, named)) {
        .none => .none,
        .err => |e| .{ .err = e },
        .dir => |d| switch (try bare(rc, bench, d)) {
            .ok => |x| .{ .ok = x },
            .err => |e| .{ .err = e },
        },
    };
}

/// Run `dir` of `bench` without its measurements.
fn bare(rc: *const Rc, bench: []const u8, dir: []const u8) !platform.Res(Saved) {
    const a = rc.a;
    const results = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, limits.RESULTS });
    const text = switch (try rc.read(results)) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    };
    const rep = switch (try run_entity.results_file.read(a, a, text)) {
        .ok => |r| r.results,
        .err => |e| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ results, e }) },
    };
    var kept: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        const measured = for ([_][]const u8{ "  value ", "  pass ", "  error " }) |m| {
            if (std.mem.startsWith(u8, l, m)) break true;
        } else false;
        if (measured) continue;
        try kept.appendSlice(a, l);
        try kept.append(a, '\n');
    }
    const jobs, var now = switch (try run_entity.results_file.read(a, a, kept.items)) {
        .ok => |r| .{ r.jobs, r.results },
        .err => |e| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ results, e }) },
    };
    const plan = switch (try planOf(rc, bench, dir)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    const same = plan.outputs.len == now.outputs.len and plan.specs.len == now.specs.len and
        for (plan.outputs, now.outputs) |o, n| {
            if (!std.mem.eql(u8, o.name, n)) break false;
        } else true;
    if (!same) return .{ .err = try std.fmt.allocPrint(a, "{s}: its outputs or specs changed " ++
        "since the run in {s}: run it again", .{ bench, dir }) };
    try now.setOps(a, &plan);
    return .{ .ok = .{ .dir = dir, .plan = plan, .jobs = jobs, .now = now, .rep = rep } };
}

/// Run `dir` of `bench`, re-measured (module header).
fn load(rc: *const Rc, bench: []const u8, dir: []const u8) !Latest {
    const a = rc.a;
    const s = switch (try bare(rc, bench, dir)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    const plan = s.plan;
    const rep = s.rep;
    var jobs = s.jobs;
    var now = s.now;
    if (now.ops.len > 0) try resolveOps(rc, bench, dir, &jobs, &now, null);
    var lost: std.ArrayList(u32) = .empty;
    var scratch: std.heap.ArenaAllocator = .init(rc.h.gpa);
    defer scratch.deinit();
    var one = rc.*;
    one.a = scratch.allocator();
    for (0..jobs.len()) |k| {
        const j: u32 = @intCast(k);
        if (jobs.state.items[j] != .done) continue;
        _ = scratch.reset(.retain_capacity);
        if (try rawBytes(&one, dir, j)) |b| {
            // `record` settles it again: done, or failed when the raw file does not parse.
            jobs.state.items[j] = .running;
            try run_entity.record.recordIn(&now, a, one.a, &plan, &jobs, j, b);
            if (jobs.state.items[j] == .done) continue;
            jobs.state.items[j] = .done;
        }
        try lost.append(a, j);
    }
    const differ = try differences(a, &plan, &rep, &now, jobs.len());
    for (lost.items) |j| assert(j < jobs.len());
    return .{ .ok = .{
        .dir = dir,
        .plan = plan,
        .jobs = jobs,
        .now = now,
        .lost = lost.items,
        .differ = differ,
        .stale = try isStale(rc, bench, dir),
    } };
}

/// The device vector behind each `op()` signal, per job: the results file keeps none, so each
/// job is netlisted again for its names, for the simulator set up now. A design that does not
/// elaborate any more (or no simulator) leaves them missing with the reason, and the outputs
/// that read them get an error row, never a value. `only`: that job alone.
// tidy: allow(too-many-parameters) the run, and the tables it fills
pub fn resolveOps(
    rc: *const Rc,
    bench: []const u8,
    dir: []const u8,
    jobs: *Jobs,
    now: *Results,
    only: ?u32,
) !void {
    assert(now.ops.len > 0);
    const a = rc.a;
    const ports = &rc.h.ports;
    const sim = ports.sim orelse return;
    const scoped: platform.Context = .{ .io = rc.io, .gpa = a, .environ = ports.ctx.?.environ };
    const extra = try cellsOf(rc, dir);
    var o = switch (try spines.open.openFileOver(&scoped, a, ports.root, bench, 7, extra)) {
        .ok => |x| x,
        .io, .design => return,
    };
    const dialect = run_mod.prepare.emitDialect(sim.desc);
    const funcs = ports.funcs orelse elab.no_funcs;
    var opened: ??[]const u8 = null;
    for (0..jobs.len()) |k| {
        const j: u32 = @intCast(k);
        if (jobs.state.items[j] != .done or (only orelse j) != j) continue;
        try now.ensure(a, j);
        // A Monte Carlo sample changes values, not names: its job's first twin has them.
        if (only == null) if (twinOf(jobs, j)) |i| {
            for (0..now.ops.len) |op| {
                try now.setOpVector(j, op, now.op_vector.items[i * now.ops.len + op]);
            }
            continue;
        };
        // Every cell the job's config reaches is opened first (`jobs.zig` `openConfigs`).
        const config = jobs.configOf(j);
        if (opened == null or !sameText(opened.?, config)) {
            const req: elab.Request = .{ .config = config, .env = sim.env, .dialect = dialect };
            switch (try spines.open.elaborateAll(a, &o, o.top, req, funcs)) {
                .ok => opened = config,
                .err => return,
            }
        }
        var scratch: std.heap.ArenaAllocator = .init(rc.h.gpa);
        defer scratch.deinit();
        const in: run_mod.prepare.Design = .{
            .project = &o.project,
            .top = o.top,
            .env = sim.env,
            .funcs = funcs,
        };
        const t: run_mod.prepare.Tables = .{ .jobs = jobs, .results = now };
        if (try run_mod.prepare.opVectors(rc.h.gpa, &scratch, in, t, j, sim.desc)) |_| return;
    }
}

/// The MOS devices of job `j` of `bench` by schematic path, netlisted again for the simulator
/// set up now; null without one, or when the design does not elaborate any more.
pub fn opDevices(
    rc: *const Rc,
    bench: []const u8,
    dir: []const u8,
    jobs: *const Jobs,
    j: u32,
) !?run_mod.op_save.Devices {
    assert(j < jobs.len());
    const a = rc.a;
    const ports = &rc.h.ports;
    const sim = ports.sim orelse return null;
    const scoped: platform.Context = .{ .io = rc.io, .gpa = a, .environ = ports.ctx.?.environ };
    const extra = try cellsOf(rc, dir);
    var o = switch (try spines.open.openFileOver(&scoped, a, ports.root, bench, 7, extra)) {
        .ok => |x| x,
        .io, .design => return null,
    };
    const funcs = ports.funcs orelse elab.no_funcs;
    const req: elab.Request = .{
        .config = jobs.configOf(j),
        .env = sim.env,
        .dialect = run_mod.prepare.emitDialect(sim.desc),
    };
    if (try spines.open.elaborateAll(a, &o, o.top, req, funcs) == .err) return null;
    var scratch: std.heap.ArenaAllocator = .init(a); // its texts are the answer's
    const in: run_mod.prepare.Design = .{
        .project = &o.project,
        .top = o.top,
        .env = sim.env,
        .funcs = funcs,
    };
    return run_mod.prepare.opDevices(a, &scratch, in, jobs, j, sim.desc);
}

/// The first done job of `j`'s config and corner when both are Monte Carlo samples; null
/// when that is `j` itself or it is no sample.
fn twinOf(jobs: *const Jobs, j: u32) ?u32 {
    assert(j < jobs.len());
    const samples = jobs.sample.items;
    if (samples[j] == limits.NO_SAMPLE) return null;
    for (0..j) |k| {
        const i: u32 = @intCast(k);
        if (jobs.state.items[i] != .done or samples[i] == limits.NO_SAMPLE) continue;
        if (sameText(jobs.configOf(i), jobs.configOf(j)) and
            sameText(jobs.cornerOf(i), jobs.cornerOf(j))) return i;
    }
    return null;
}

/// The refusal for bench `rel` when it has no saved run.
pub fn noSavedRun(a: Allocator, rel: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{s}: no saved run: start one with sim.run", .{rel});
}

/// Whether two optional names are both absent or both the same text.
pub fn sameText(x: ?[]const u8, y: ?[]const u8) bool {
    if (x == null or y == null) return x == null and y == null;
    return std.mem.eql(u8, x.?, y.?);
}

/// Each value the run reported that the re-measure does not reproduce, worded.
fn differences(
    a: Allocator,
    plan: *const Plan,
    rep: *const Results,
    now: *const Results,
    n: u32,
) ![]const []const u8 {
    assert(rep.outputs.len == plan.outputs.len);
    assert(now.outputs.len == plan.outputs.len);
    var differ: std.ArrayList([]const u8) = .empty;
    for (0..n) |k| {
        const j: u32 = @intCast(k);
        for (plan.outputs, 0..) |o, oi| {
            const r = rep.valueOf(j, @intCast(oi)) orelse continue;
            const x = now.valueOf(j, @intCast(oi)) orelse {
                const why = "job {d} {s}: the run reports {d}, its raw file gives no value";
                try differ.append(a, try std.fmt.allocPrint(a, why, .{ j, o.name, r }));
                continue;
            };
            if (@abs(x - r) <= VALUE_RTOL * @max(@abs(x), @abs(r))) continue;
            const why = "job {d} {s}: the run reports {d}, its raw file gives {d}";
            try differ.append(a, try std.fmt.allocPrint(a, why, .{ j, o.name, r, x }));
        }
    }
    return differ.items;
}

/// Job `j`'s raw file in run `dir`: `out.raw`, else the first `.raw` it wrote.
fn rawPath(rc: *const Rc, dir: []const u8, j: u32) !?[]const u8 {
    const files = try rc.list(try std.fmt.allocPrint(rc.a, "{s}/{d}", .{ dir, j }), .file);
    const main = try std.fmt.allocPrint(rc.a, "{s}/{d}/{s}", .{ dir, j, limits.RAW });
    for (files) |f| if (std.mem.eql(u8, f, main)) return main;
    for (files) |f| if (std.mem.endsWith(u8, f, ".raw")) return f;
    return null;
}

/// The bench's plan as run `dir` simulated it (the freeze keeps a saved one the golden one).
fn planOf(rc: *const Rc, bench: []const u8, dir: []const u8) !platform.Res(Plan) {
    const a = rc.a;
    const bytes = switch (try benchText(rc, bench, dir)) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    };
    var why: std.ArrayList(u8) = .empty;
    const d = try a.create(doc.Document);
    d.* = doc.Document.fromText(a, bytes, 7, &why) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ bench, why.items }) },
    };
    var perr: run_entity.PlanError = .{};
    const plan = run_entity.plan.read(a, d, &perr) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Plan => return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}: {s}", .{
            bench, perr.record, perr.detail,
        }) },
    };
    return .{ .ok = plan };
}
