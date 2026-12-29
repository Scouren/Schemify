//! Simulate in the editor: `sim.simulate` starts a run of the active bench through `interactor/run`
//! and the frame step (17) drives it without blocking; `sim.cancel` stops it; `results.pick`
//! selects a job. Errors are text: a refused start is the status line, a job that cannot run is an
//! error row in the run's `Results`.
//!
//! Start: the bench's cells are opened (the editor's own open documents win, the rest read
//! from their libraries), the simulator picked (`sim_pick.zig`), the plan expanded and the
//! design gated by `run.Run.start`; a blocked design says why (its violations are the
//! Checks table's). Each frame: `submitNext` prepares a few decks, `poll` reaps children;
//! when every job has finished the results are saved under `.schemify/runs/`. The jobs are a
//! keeper's (`run/kept.zig`): the window closing, or another Simulate, leaves them running
//! (`sim_keep.zig`). An optimizer's are the window's: it chooses the next from the last.
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const platform = @import("../platform/platform.zig");
const run_mod = @import("../run/run.zig");
const run_entity = @import("../../entity/run/run.zig");
const spines = @import("../spines/spines.zig");
const ed = @import("editor.zig");
const apply = @import("apply.zig");
const elab_step = @import("elab_step.zig");
const net_elab = @import("net_elab.zig");
const sim_pick = @import("sim_pick.zig");
const sim_state = @import("sim_state.zig");
const sim_optimize = @import("sim_optimize.zig");
const results_cmd = @import("results_cmd.zig");
const waves = @import("waves.zig");
const sim_keep = @import("sim_keep.zig");
const Editor = ed.Editor;
const Cmd = commands.Cmd;
const Sim = sim_state.Sim;

/// Lends the process's I/O and the simulator rig to the editor (the app, once at start).
pub fn attach(e: *Editor, ctx: *const platform.Context, rig: sim_pick.Rig) void {
    assert(e.sim.ctx == null or !e.sim.running);
    e.sim.ctx = ctx;
    e.sim.rig = rig;
    assert(e.sim.ctx != null);
}

/// The Results and Simulate commands (`net` family arms of `arms.run`).
pub fn run(e: *Editor, cmd: Cmd, arg: []const u8, node: []const u8) Allocator.Error!bool {
    assert(e.active() != null);
    switch (cmd) {
        .simulate => try simulate(e, arg, false),
        .optimize => try simulate(e, arg, true),
        .sim_cancel => if (e.sim.running) {
            e.sim.cancel = true;
            try e.say("simulate: cancelling");
        } else try e.say("simulate: no run in flight"),
        .results_pick => try pick(e, node),
        .results_waves => try waves.openJob(e),
        else => unreachable,
    }
    assert(e.status().len > 0);
    return true;
}

/// `results.row.<j>` / `results.best.<j>`: selects job `j`.
fn pick(e: *Editor, node: []const u8) Allocator.Error!void {
    const dot = std.mem.lastIndexOfScalar(u8, node, '.') orelse
        return e.say("results.pick: no job");
    const n = std.fmt.parseInt(u32, node[dot + 1 ..], 10) catch
        return e.say("results.pick: no job");
    assert(node.len > dot);
    const jobs = (e.sim.view() orelse return e.say("results.pick: nothing simulated yet")).jobs;
    if (n >= jobs.len()) return e.say("results.pick: no such job");
    e.sim.selected = n;
    try results_cmd.readLog(e);
    e.sim.epoch +%= 1;
    e.flags.ui_stale = true;
    try e.sayf("job {d} selected", .{n});
}

/// Drops the previous run, its loaded results and its plots (the next run starts clean).
fn dropRun(s: *Sim, gpa: Allocator) void {
    sim_optimize.clear(s, gpa); // it borrows the old run's plan
    if (s.run) |*r| r.deinit(gpa);
    s.run = null;
    s.rv.dropLoaded(gpa);
    waves.clear(s, gpa);
    assert(s.run == null);
}

/// `sim.simulate [config=<k>] [corner=<c>] [sweep=<s>] [mc=<m>]`: starts a run of the
/// active bench (an empty selection is every corner, every sweep and the first Monte Carlo).
/// `optimize`: `sim.optimize [<record>]`, the bench's optimizer instead (`sim_optimize.zig`).
fn simulate(e: *Editor, arg: []const u8, optimize: bool) Allocator.Error!void {
    if (optimize or arg.len > 0) return begin(e, arg, optimize, "");
    const words = try ticked(e, e.gpa);
    defer e.gpa.free(words);
    return begin(e, words, false, "");
}

/// The words of a plain Simulate: what is ticked in the bench's settings, "" when all of it is.
/// Of a kind with nothing ticked the bench's own runs, and `default` is that alone.
fn ticked(e: *Editor, gpa: Allocator) Allocator.Error![]const u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const h, _ = e.active().?;
    const d = e.project.doc(h) orelse return "";
    const path = e.session.docs.pathOf(h) orelse return "";
    var out: std.ArrayList(u8) = .empty;
    var all = true;
    for ([_]ed.bench_ops.Bench{ .config, .corner, .sweep, .mc }) |b| {
        for (try ed.cell_ops.names(a, d, b.table())) |n| {
            const w = try std.fmt.allocPrint(a, "{s}={s}", .{ b.word(), n });
            if (!e.cell.simulates(path, w)) {
                all = false;
                continue;
            }
            try out.print(a, "{s} ", .{w});
            if (b == .mc) break; // a run has one
        }
    }
    if (all) return "";
    return gpa.dupe(u8, if (out.items.len == 0) "default" else out.items);
}

/// Takes up the kept run in `dir`, started with the words `select` on the active bench.
pub fn takeUp(e: *Editor, select: []const u8, dir: []const u8) Allocator.Error!void {
    assert(dir.len > 0);
    return begin(e, select, false, dir);
}

/// Starts a run, or (`only`) takes up the one in that directory and never another.
fn begin(e: *Editor, arg: []const u8, optimize: bool, only: []const u8) Allocator.Error!void {
    const s = &e.sim;
    const h, _ = e.active().?;
    const d = e.project.doc(h) orelse return e.say("simulate: the bench is closed");
    if (d.kind != .shbench) return e.say("simulate: only a bench runs; Simulation, " ++
        "New bench for this cell makes one");
    const ctx = s.ctx orelse return e.say("simulate: no simulator is set up in this window");
    if (s.running and !try sim_keep.leave(e)) {
        return e.say("simulate: a run is in flight (sim.cancel stops it)");
    }
    const gpa = ctx.gpa;
    dropRun(s, gpa);
    var arena = s.arena.promote(gpa);
    _ = arena.reset(.retain_capacity);
    defer s.arena = arena.state;
    const a = arena.allocator();
    s.note = "";
    s.name = "";
    s.saved = "";
    const what = if (optimize) "optimize" else "simulate";
    const how: How = .{ .arg = arg, .optimize = optimize, .only = only };
    const why = (try start(e, ctx, a, h, how)) orelse
        if (optimize) try sim_optimize.begin(e, a, arg) else null;
    if (why) |m| {
        s.note = m;
        if (s.run) |*r| r.deinit(gpa); // an optimizer that did not bind leaves its run
        s.run = null;
        return e.sayf("{s}: {s}", .{ what, m });
    }
    const jobs = s.run.?.jobs.len();
    s.running = true;
    s.cancel = false;
    s.selected = 0;
    s.saved = "";
    s.epoch +%= 1;
    e.flags.ui_stale = true;
    try waves.showResults(e);
    if (optimize) try e.sayf("optimize {s}: started", .{s.opt_name}) else {
        const c = s.run.?.runner.kept;
        const id = std.fs.path.basename(s.run.?.runner.cfg.dir);
        if (c != null) try sim_keep.refresh(e); // it may have been one of the list
        if (c == null) try e.sayf("simulate: {d} job(s) queued", .{jobs}) else try e.sayf(
            "simulate: {d} job(s) queued as {s}: closing the window leaves them running",
            .{ jobs, id[0..@min(id.len, 8)] },
        );
    }
    assert(s.run != null);
    assert(s.bench != null);
}

/// The person trusts this project: the answer is of this root, not of the one open before it.
pub fn trusted(e: *const Editor) bool {
    const asked = e.trust.asked orelse return false;
    return e.trust.granted and std.mem.eql(u8, asked, e.session.root);
}

/// What a start was asked: the words, an optimizer instead, or (`only`) a kept run to take up.
const How = struct { arg: []const u8 = "", optimize: bool = false, only: []const u8 = "" };

/// The refusal of a start, null when `s.run` is set. Texts in `a` (the run's arena).
fn start(
    e: *Editor,
    ctx: *const platform.Context,
    a: Allocator,
    h: doc.open.DocHandle,
    how: How,
) !?[]const u8 {
    const arg = how.arg;
    const optimize = how.optimize;
    const s = &e.sim;
    assert(s.run == null);
    assert(!s.running);
    // A run taken up goes on as it was started, whatever is picked now.
    const kept = run_mod.kept;
    const old = if (how.only.len == 0) null else try kept.readSpec(ctx.io, a, how.only) orelse
        return "simulate: no run to take up there";
    var cfg = if (old) |x| x.config(how.only) else switch (try pickedConfig(e, ctx, a)) {
        .ok => |x| x,
        .err => |m| return m,
    };
    cfg.deck = s.rig.deck;
    var cells = try net_elab.Cells.init(e, ctx, a);
    const dirs = cells.dirs;
    const emit = run_mod.prepare.emitDialect(cfg.sim);
    // An optimizer pushes its own candidates: no plan selection.
    const select = if (optimize) null else try selection(a, &e.project, h, arg);
    if (!optimize and select == null) return USAGE;
    const none = [_]?[]const u8{null};
    const configs = if (select) |x| x.configs else &.{};
    var views: std.ArrayList(?[]const u8) = try .initCapacity(a, configs.len);
    for (configs) |c| try views.append(a, c);
    for (if (views.items.len == 0) &none else views.items) |v| {
        const req: elab.Request = .{ .config = v, .env = s.rig.env, .dialect = emit };
        switch (try spines.open.elaborateAll(ctx.gpa, &cells, h, req, elab_step.funcsOf(e))) {
            .ok => |x| {
                var ex = x;
                ex.deinit(ctx.gpa);
            },
            .err => |m| return m,
        }
    }
    const in = designAt(e, h);
    const name = try benchName(e, a, dirs, h);
    // An unsaved bench has no file to find it by.
    const file = e.session.docs.pathOf(h);
    const own = optimize or s.rig.keeper.len == 0 or file == null;
    const keep: ?kept.Keep = if (own) null else .{
        .exe = s.rig.keeper,
        .bench = file.?,
        .name = name,
        .select = arg,
        .only = old != null,
    };
    const started = try run_mod.Run.start(ctx, a, .{
        .design = in,
        .select = select,
        .cfg = cfg,
        .root = e.session.root,
        .keep = keep,
    });
    switch (started) {
        .err => |m| return m,
        .ok => |r| s.run = r,
    }
    s.bench, s.runs, s.generation = .{ h, s.runs +% 1, e.generation };
    s.name = name;
    return null;
}

/// A plugin's `run` request on bench `h` (the plugin host, `plugin/bridge/runs.zig`): a fresh
/// run with no jobs, which the caller fills with `e.sim.run.?.jobs.push`, then marks
/// `e.sim.running`. Null when it started, else why not.
pub fn beginEmpty(e: *Editor, h: doc.open.DocHandle) Allocator.Error!?[]const u8 {
    const s = &e.sim;
    const d = e.project.doc(h) orelse return "the bench is closed";
    if (d.kind != .shbench) return "only a .shbench runs";
    const ctx = s.ctx orelse return "no simulator is set up in this window";
    if (s.running) return "a run is in flight";
    const gpa = ctx.gpa;
    dropRun(s, gpa);
    var arena = s.arena.promote(gpa);
    _ = arena.reset(.retain_capacity);
    defer s.arena = arena.state;
    s.note = "";
    s.name = "";
    s.saved = "";
    const why = try start(e, ctx, arena.allocator(), h, .{ .optimize = true });
    if (why) |m| s.note = m;
    assert(why != null or s.run != null);
    return why;
}

/// How the picked simulator runs, here or on its host; or why it cannot.
fn pickedConfig(
    e: *Editor,
    ctx: *const platform.Context,
    a: Allocator,
) !platform.Res(run_mod.tools.Config) {
    const rig = &e.sim.rig;
    const picked = switch (try sim_pick.pick(ctx, a, rig, &e.project, ed.DIALECTS[e.dialect])) {
        .ok => |x| x,
        .err => |m| return .{ .err = m },
    };
    const lib_dirs = try a.alloc([]const u8, e.session.lib_dir.items.len);
    for (lib_dirs, e.session.lib_dir.items) |*l, x| l.* = x orelse e.session.root;
    const remote = picked.remote;
    return .{
        .ok = .{
            .sim = picked.desc,
            .command = picked.command,
            .python_path = picked.python_path,
            .dir = "",
            .workers = if (remote != null) @min(rig.workers, 8) else rig.workers,
            .host = if (remote) |r| r.host else null,
            .send_models = if (remote) |r| r.send_models else false,
            .lib_dirs = lib_dirs,
            .openvaf = rig.openvaf,
            .ssh = rig.ssh,
            // Only Stop ends a simulation: a long one is no hung one.
            .timeout_ms = run_mod.kept.FOREVER_MS,
        },
    };
}

/// The design of the run in flight, as its jobs are prepared from.
pub fn designOf(e: *const Editor) run_mod.prepare.Design {
    return designAt(e, e.sim.bench.?);
}

fn designAt(e: *const Editor, h: doc.open.DocHandle) run_mod.prepare.Design {
    return .{
        .project = &e.project,
        .top = h,
        .env = e.sim.rig.env,
        .funcs = elab_step.funcsOf(e),
        .dirs = cornerDirs(e, h),
    };
}

/// Where bench `h`'s relative corner paths (`lib ${PDK_MODELS} tt` of an installed kit)
/// resolve; null for an unsaved bench, whose paths stay as written.
fn cornerDirs(e: *const Editor, h: doc.open.DocHandle) ?run_mod.sources.Dirs {
    const path = e.session.docs.pathOf(h) orelse return null;
    return .ofBench(path, e.session.root);
}

/// The name the run's `bench` sidecar records: `lib:dir/stem`, else the file's stem.
fn benchName(
    e: *Editor,
    a: Allocator,
    dirs: []const ?[]const u8,
    h: doc.open.DocHandle,
) ![]const u8 {
    assert(dirs.len == e.session.lib_dir.items.len);
    const path = e.session.docs.pathOf(h) orelse return "bench";
    if (try spines.open.benchName(a, &e.project, dirs, path)) |n| return n;
    return a.dupe(u8, std.fs.path.stem(path));
}

const Key = enum { config, corner, sweep, mc };
const USAGE = "simulate: want config=<name>, corner=<name>, sweep=<name> or one mc=<name>";

/// The configs, corners, sweeps and Monte Carlo `arg` names (the whole plan when empty, none of
/// them for `default`); null for a word that is none of them.
// tidy: allow-fn(missing-reserve) a handful of words, or the plan's few corners and sweeps
fn selection(
    a: Allocator,
    p: *const doc.project.Project,
    h: doc.open.DocHandle,
    arg: []const u8,
) !?run_entity.Select {
    assert(arg.len < 1 << 16);
    var configs: std.ArrayList([]const u8) = .empty;
    var corners: std.ArrayList([]const u8) = .empty;
    var sweeps: std.ArrayList([]const u8) = .empty;
    var mc: ?[]const u8 = null;
    var words = std.mem.tokenizeAny(u8, arg, " \t\r\n");
    var any = false;
    while (words.next()) |w| {
        any = true;
        if (std.mem.eql(u8, w, "default")) continue;
        const eq = std.mem.indexOfScalar(u8, w, '=') orelse return null;
        const key = std.meta.stringToEnum(Key, w[0..eq]) orelse return null;
        const v = w[eq + 1 ..];
        if (v.len == 0) return null;
        switch (key) {
            .config => try configs.append(a, v),
            .corner => try corners.append(a, v),
            .sweep => try sweeps.append(a, v),
            .mc => {
                if (mc != null) return null;
                mc = v;
            },
        }
    }
    if (!any) {
        // The whole plan; a plan that does not read is `Run.start`'s refusal to word.
        var perr: run_entity.PlanError = .{};
        const plan = run_entity.plan.read(a, p.doc(h).?, &perr) catch
            return .{ .configs = &.{} };
        // Every config too: a bench's views (beh, sch, pex) run side by side in one run.
        try configs.appendSlice(a, plan.configs);
        for (plan.corners) |c| try corners.append(a, c.name);
        for (plan.sweeps) |sw| try sweeps.append(a, sw.name);
        if (plan.montecarlos.len > 0) mc = plan.montecarlos[0].name;
    }
    return .{
        .configs = configs.items,
        .corners = corners.items,
        .sweeps = sweeps.items,
        .montecarlo = mc,
    };
}

/// Step 17: drives the run a frame (cancel, submit a few decks, poll children) and saves it
/// when every job finished. Returns whether anything the Results pane shows changed.
pub fn step(e: *Editor) Allocator.Error!bool {
    const s = &e.sim;
    const looked = try sim_keep.step(e);
    if (!s.running) return looked;
    const ctx = s.ctx.?;
    const r = &s.run.?;
    const gpa = ctx.gpa;
    assert(s.bench != null);
    if (e.project.doc(s.bench.?) == null) {
        // The bench was closed under the run: a kept one goes on, every job handed over.
        if (r.next == r.jobs.len() and try sim_keep.leave(e)) {
            try e.sayf("simulate: {s} goes on, its bench closed (Results lists it)", .{s.name});
            dropRun(s, gpa);
            try sim_keep.refresh(e);
            return true;
        }
        s.cancel = true;
        try e.say("simulate: stopped, the bench was closed");
    }
    if (s.cancel) {
        try sim_optimize.abandon(e); // the search ends with its best point staged
        r.cancel(gpa) catch |err| return fail(e, err);
        s.cancel = false;
    }
    const in = designAt(e, s.bench.?);
    if (try sim_optimize.step(e)) |c| {
        _ = r.submitNext(gpa, in, c[1] - c[0]) catch |err| return fail(e, err);
    }
    const n = r.submitNext(gpa, in, sim_state.SUBMIT_PER_FRAME) catch |err| return fail(e, err);
    r.poll() catch |err| return fail(e, err);
    const finished = r.finished.items.len;
    r.finished.clearRetainingCapacity();
    const moved = try note(s, gpa);
    if (moved and s.rv.tab == .output) try results_cmd.readLog(e); // it grows as the job runs
    // The optimizer tells a finished candidate and asks the next one in the same frame.
    if (try sim_optimize.step(e)) |c| {
        _ = r.submitNext(gpa, in, c[1] - c[0]) catch |err| return fail(e, err);
    }
    const done = r.idle() and sim_optimize.done(s);
    if (done) try finish(e);
    const changed = n > 0 or finished > 0 or moved or done;
    if (changed) {
        s.epoch +%= 1;
        e.flags.ui_stale = true;
    }
    return changed;
}

/// Copies the first progress line of the run into `s.progress`; whether it changed.
fn note(s: *Sim, gpa: Allocator) Allocator.Error!bool {
    var lines: std.ArrayList(run_mod.runner.Progress) = .empty;
    defer lines.deinit(gpa);
    try s.run.?.runner.progress(gpa, &lines);
    const line = if (lines.items.len > 0) lines.items[0].line else "";
    if (std.mem.eql(u8, s.progress.items, line)) return false;
    s.progress.clearRetainingCapacity();
    try s.progress.appendSlice(gpa, line);
    return true;
}

/// Every job finished: saves the results beside the project and says the summary.
fn finish(e: *Editor) Allocator.Error!void {
    const s = &e.sim;
    const ctx = s.ctx.?;
    assert(s.run.?.idle());
    s.running = false;
    var arena = s.arena.promote(ctx.gpa);
    defer s.arena = arena.state;
    switch (s.run.?.save(ctx.io, arena.allocator(), s.name) catch |err| {
        s.note = try arena.allocator().dupe(u8, @errorName(err));
        return e.sayf("{s}: results: {s}", .{ s.name, s.note });
    }) {
        .ok => |dir| s.saved = dir,
        .err => |m| s.note = m,
    }
    var buf: [160]u8 = undefined;
    try e.say(sim_optimize.summary(s, &buf) orelse s.summary(&buf));
    try sim_optimize.stageBest(e);
    s.progress.clearRetainingCapacity();
    try results_cmd.refreshHistory(e);
    try results_cmd.readLog(e);
}

/// A run that cannot go on: cancelled, saved as far as it got, the reason the status line.
fn fail(e: *Editor, err: anyerror) Allocator.Error!bool {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    const s = &e.sim;
    // tidy: allow(swallowed-error) the run is being abandoned for `err`
    s.run.?.cancel(s.ctx.?.gpa) catch {};
    s.running = false;
    try e.sayf("simulate: {t}", .{err});
    s.epoch +%= 1;
    e.flags.ui_stale = true;
    return true;
}
