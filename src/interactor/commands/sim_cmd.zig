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
const format = @import("../../entity/format/format.zig");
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
const sim_follow = @import("sim_follow.zig");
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
    e.sim.wv.file.clearRetainingCapacity(); // its waves, not a file's opened by hand
    try results_cmd.readJob(e);
    e.sim.epoch +%= 1;
    e.flags.ui_stale = true;
    try e.sayf("job {d} selected", .{n});
}

/// Drops the run of this session.
fn dropRun(s: *Sim, gpa: Allocator) void {
    var h: Held = .take(s);
    h.free(gpa);
    s.note = ""; // it was the run's
    if (s.rv.loaded == null) waves.clear(s, gpa);
    assert(s.run == null);
}

/// A run and what is said of it, taken out of a `Sim` while the next one starts: a start that is
/// refused puts it back, so nobody loses results to a bench that does not run.
const Held = struct {
    run: ?run_mod.Run,
    opt: ?run_entity.OptRun,
    opt_name: []const u8,
    bench: ?doc.open.DocHandle,
    name: []const u8,
    saved: []const u8,
    arena: std.heap.ArenaAllocator.State,

    fn take(s: *Sim) Held {
        assert(!s.running);
        const h: Held = .{
            .run = s.run,
            .opt = s.opt,
            .opt_name = s.opt_name,
            .bench = s.bench,
            .name = s.name,
            .saved = s.saved,
            .arena = s.arena,
        };
        s.run, s.opt, s.arena = .{ null, null, .{} };
        s.opt_name, s.name, s.saved = .{ "", "", "" };
        return h;
    }

    fn back(h: Held, s: *Sim, gpa: Allocator) void {
        var new: Held = .take(s);
        new.free(gpa);
        s.run, s.opt, s.arena = .{ h.run, h.opt, h.arena };
        s.opt_name, s.name, s.saved, s.bench = .{ h.opt_name, h.name, h.saved, h.bench };
    }

    fn free(h: *Held, gpa: Allocator) void {
        if (h.opt) |*o| o.deinit(gpa); // it borrows the run's plan
        if (h.run) |*r| r.deinit(gpa);
        h.arena.promote(gpa).deinit();
    }
};

/// The kind of file `cmd` acts on: the shown cell's; Simulate and Optimize go to the bench at the
/// bottom of the open hierarchy, whatever cell of it is shown.
pub fn kindFor(e: *const Editor, cmd: Cmd) ?format.FileKind {
    const of_bench = cmd == .simulate or cmd == .optimize;
    return if (of_bench and sim_follow.bench(e) != null) .shbench else e.activeKind();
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
    const h = sim_follow.bench(e) orelse return e.say("only a bench simulates; Simulation, " ++
        "New bench for this cell makes one");
    const ctx = s.ctx orelse return e.say("simulate: no simulator is set up in this window");
    if (s.running and !try sim_keep.leave(e)) {
        return e.say("a simulation is running: Stop ends it");
    }
    const what = if (optimize) "optimize" else "simulate";
    const how: How = .{ .arg = arg, .optimize = optimize, .only = only };
    if (try replace(e, ctx, h, how)) |m| {
        try waves.showResults(e);
        return e.sayf("{s}: {s}", .{ what, m });
    }
    const jobs = s.run.?.jobs.len();
    s.running = true;
    s.cancel = false;
    if (s.selected >= jobs) s.selected = 0;
    if (s.wv.file.items.len > 0) waves.clear(s, ctx.gpa); // it is of no run: this one's come
    s.wv.is.stale = s.waves_job != null; // the next ones come with the job's end
    _ = try sim_follow.step(e);
    try sim_follow.refresh(e); // the one that ran before is an earlier one now
    try waves.showResults(e);
    if (optimize) return e.sayf("optimize {s}: started", .{s.opt_name});
    const c = s.run.?.runner.kept;
    if (c != null) try sim_keep.refresh(e); // it may have been one of the list
    if (c == null) return e.sayf("simulate: {d} job(s) queued", .{jobs});
    try e.sayf("simulate: {d} job(s) queued; they go on when you close the window", .{jobs});
}

/// Starts a run in the place of the one there is. The refusal, which the pane shows over the
/// results it had, or null.
fn replace(
    e: *Editor,
    ctx: *const platform.Context,
    h: doc.open.DocHandle,
    how: How,
) Allocator.Error!?[]const u8 {
    const s = &e.sim;
    const gpa = ctx.gpa;
    s.epoch +%= 1;
    e.flags.ui_stale = true;
    var old: Held = .take(s);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    const a = arena.allocator();
    const refused = blk: {
        errdefer {
            s.arena = arena.state;
            old.back(s, gpa);
        }
        break :blk (try start(e, ctx, a, h, how)) orelse
            if (how.optimize and how.bind) try sim_optimize.begin(e, a, how.arg) else null;
    };
    if (refused) |m| {
        const why = try e.frame.allocator().dupe(u8, m);
        s.arena = arena.state;
        old.back(s, gpa);
        var kept = s.arena.promote(gpa);
        defer s.arena = kept.state;
        s.note = try kept.allocator().dupe(u8, why);
        return why;
    }
    old.free(gpa);
    s.arena = arena.state;
    s.rv.dropLoaded(gpa);
    s.note = "";
    assert(s.run != null);
    assert(s.bench != null);
    return null;
}

/// The person trusts this project: the answer is of this root, not of the one open before it.
pub fn trusted(e: *const Editor) bool {
    const asked = e.trust.asked orelse return false;
    return e.trust.granted and std.mem.eql(u8, asked, e.session.root);
}

/// What a start was asked: the words, an optimizer instead (`bind`: of the bench's own record;
/// else the caller pushes the jobs), or (`only`) a kept run to take up.
const How = struct {
    arg: []const u8 = "",
    optimize: bool = false,
    bind: bool = true,
    only: []const u8 = "",
};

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
    const name = try sim_follow.nameOf(e, a, h);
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
    const why = try replace(e, ctx, h, .{ .optimize = true, .bind = false });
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
    const other = try sim_follow.step(e);
    const looked = try sim_keep.step(e) or other;
    if (!s.running) return looked;
    const ctx = s.ctx.?;
    const r = &s.run.?;
    const gpa = ctx.gpa;
    assert(s.bench != null);
    if (e.project.doc(s.bench.?) == null) {
        // The bench was closed under the run: a kept one goes on, every job handed over.
        if (r.next == r.jobs.len() and try sim_keep.leave(e)) {
            try e.sayf("the simulation of {s} goes on; Results lists it", .{
                sim_follow.short(s.name),
            });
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
    const picked = std.mem.indexOfScalar(u32, r.finished.items, s.selected) != null;
    r.finished.clearRetainingCapacity();
    const moved = try note(s, gpa);
    const grows = moved and s.rv.tab == .output; // its log, as the job runs
    if (picked or grows) try results_cmd.readJob(e);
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
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    if (lines.items.len > 0 and lines.items[0].line.len > 0) {
        try line.print(gpa, "job {d}:", .{lines.items[0].job});
        var words = std.mem.tokenizeAny(u8, lines.items[0].line, " \t"); // columns of a table
        while (words.next()) |w| try line.print(gpa, " {s}", .{w});
    }
    if (std.mem.eql(u8, s.progress.items, line.items)) return false;
    s.progress.clearRetainingCapacity();
    try s.progress.appendSlice(gpa, line.items);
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
    const said = sim_optimize.summary(s, &buf) orelse s.summary(&buf);
    // Of a bench that is not in front it says which one.
    const name = sim_follow.short(s.name);
    if (s.ownRun()) try e.say(said) else try e.sayf("{s}: {s}", .{ name, said });
    try sim_optimize.stageBest(e);
    s.progress.clearRetainingCapacity();
    try sim_follow.refresh(e);
    try results_cmd.readJob(e);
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
