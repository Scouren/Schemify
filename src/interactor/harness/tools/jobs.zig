//! The long jobs: a bench run (`sim.run`, `sim.sweep`, `sim.mc`, of the view asked for: `view.zig`)
//! over frames on `interactor/run`'s `Run`, a store request, a package's long tool, a python
//! script. A layout check (`layout.drc`, `layout.lvs`, `layout.pex`, `layout.erc`) is a package job
//! too (`layout_check.zig`). Each starts a row of the task table and answers
//! `{task, state: running}` at once; `tick` advances every job a frame and settles its row. Cancel
//! is a flag the job polls each tick (`task.cancel`): a run cancels its jobs; a program cannot be
//! stopped mid-run, so its result is dropped and the row settles `cancelled` once it answers.
//!
//! Memory: a job owns an arena (its project, plan and texts) and is freed when settled.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const elab = @import("../../../entity/elab/elab.zig");
const spines = @import("../../spines/spines.zig");
const run_mod = @import("../../run/run.zig");
const run_entity = @import("../../../entity/run/run.zig");
const json = @import("../../../entity/json/json.zig");
const platform = @import("../../platform/platform.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const layout = @import("../../layout/layout.zig");
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const reads = @import("reads.zig");
const recompute = @import("recompute/recompute.zig");
const runs = @import("recompute/runs.zig");
const op_region = @import("op_region.zig");
const spec_rows = @import("spec_rows.zig");
const baseline = @import("baseline.zig");
const best = @import("best.zig");
const sim_opt = @import("sim_opt.zig");
const sim_probe = @import("sim_probe.zig");
const sizes = @import("sizes.zig");
const receipts = @import("receipts.zig");
const ports = @import("ports.zig");
const view = @import("view.zig");
const run_record = @import("run_record.zig");
const provider = @import("provider.zig");
const resources = @import("../runtime/resources.zig");
const plugin_job = @import("jobs_plugin.zig");
const python_job = @import("python_run.zig");
const net_job = @import("net_job.zig");
const read_job = @import("read_job.zig");
const ids = @import("../../../entity/harness/harness.zig").ids;
const TaskState = @import("../../../entity/harness/harness.zig").tasks.State;
const PROGRESS_MAX = @import("../../../entity/harness/harness.zig").tasks.PROGRESS_MAX;
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Tool = toolcenter.Tool;
const Args = toolcenter.Args;

/// Jobs in flight at once (runs and checks).
pub const JOBS_MAX = 8;
/// Jobs of a run prepared and submitted per tick (a deck step each).
const SUBMIT_PER_TICK: u32 = 4;
/// Reasons of failed jobs a settled run names.
const ERRORS_SHOWN = 3;
/// Jobs a run starts at most when the call named no corner: more is asked for by name.
const UNASKED_MAX = 2048;

/// One job in flight: its task row, its admission, its arena and its work.
pub const Job = struct {
    task: u32,
    /// The admission's job id (the task id it was admitted under; 0: none).
    admitted: u32 = 0,
    arena: std.heap.ArenaAllocator,
    work: union(enum) {
        sim: Sim,
        store: StoreWait,
        plugin: plugin_job.Wait,
        python: python_job.Wait,
        net: net_job.Wait,
        read: read_job.Read,
    },
};

/// A store request in flight: its ticket at the app's store door (`Ports.Store.poll`).
const StoreWait = struct { ticket: u32 };

pub const Sim = struct {
    opened: spines.open.Opened,
    run: run_mod.Run,
    design: run_mod.prepare.Design,
    /// The name the run's `bench` sidecar records.
    name: []const u8,
    /// The bench file, absolute (`running`), and as the call named it.
    abs: []const u8,
    rel: []const u8 = "",
    /// `sim.optimize`: the search that pushes the run's jobs, and its record's name.
    opt: ?run_entity.OptRun = null,
    opt_name: []const u8 = "",
    /// Why the first candidate whose region could not be told could not (`sim_opt.zig`).
    opt_region: []const u8 = "",
    /// `sim.stability`, `sim.sensitivity`: what the run's jobs ask (`sim_probe.zig`).
    probe: ?sim_probe.Probe = null,
    /// `vary`: the sizes of a cell that are vars of this run's bench alone (`sizes.zig`).
    sizes: ?*sizes.Sizes = null,
    /// What its record says: the project's number of it, the view and the design simulated.
    id: u32 = 0,
    /// The corners it runs at (none: the bench's own alone).
    corners: []const []const u8 = &.{},
    request: run_record.Request = .{},
};

/// Starts row `t`'s job (the gate allowed it).
pub fn start(h: *Harness, a: Allocator, t: *const Tool, args: Args) Allocator.Error!Reply {
    assert(t.runs == .job);
    assert(h.jobs.items.len <= JOBS_MAX);
    if (h.ports.ctx == null) return fail(a, "{s}: needs a project", .{t.name});
    const sim = std.mem.startsWith(u8, t.name, "sim.");
    if (sim) return startSim(h, a, t, args);
    if (eql(t.name, "layout.open")) return @import("layout_calls.zig").open(h, a, args);
    if (std.mem.startsWith(u8, t.name, "layout.")) return @import("layout_check.zig").start(h, a, t, args);
    return reply.notYet(a, t.name);
}

/// Advances every job a frame (`Conversation.tick` calls it) and settles finished rows.
pub fn tick(h: *Harness) Allocator.Error!void {
    var i: usize = 0;
    // Bounded by `JOBS_MAX`: each pass settles a job or moves on.
    while (i < h.jobs.items.len) {
        const job = h.jobs.items[i];
        const settled = switch (job.work) {
            .sim => try stepSim(h, job),
            .store => try stepStore(h, job),
            .plugin => try plugin_job.step(h, job),
            .python => try python_job.step(h, job),
            .net => try net_job.step(h, job),
            .read => try read_job.step(h, job),
        };
        if (!settled) {
            i += 1;
            continue;
        }
        _ = h.jobs.orderedRemove(i);
        const r = h.tasks.find(job.task);
        try receipts.settled(h, job.task, if (r) |x| @tagName(x.state) else "dropped");
        free(h, job);
    }
    assert(h.jobs.items.len <= JOBS_MAX);
}

/// Stops and frees every job (a run's children are killed; a worker is joined).
pub fn deinitAll(h: *Harness) void {
    for (h.jobs.items) |job| {
        // tidy: allow(swallowed-error) closing: an unwritten settle reconciles as interrupted
        receipts.settled(h, job.task, "stopped") catch {};
        switch (job.work) {
            // tidy: allow(swallowed-error) closing: `free` kills the children either way
            .sim => |*s| s.run.cancel(h.gpa) catch {},
            .store, .plugin, .python, .net, .read => {},
        }
        free(h, job);
    }
    h.jobs.deinit(h.gpa);
    h.admission.deinit(h.gpa);
}

/// Asks every run in flight to stop (`sim.cancel`): how many there are.
pub fn cancelSims(h: *Harness) usize {
    var n: usize = 0;
    for (h.jobs.items) |job| {
        if (job.work != .sim) continue;
        const r = h.tasks.find(job.task) orelse continue;
        r.cancel = true;
        n += 1;
    }
    assert(n <= h.jobs.items.len);
    return n;
}

/// Whether a run of the bench at absolute path `abs` is in flight.
pub fn running(h: *const Harness, abs: []const u8) bool {
    assert(abs.len > 0);
    for (h.jobs.items) |job| switch (job.work) {
        .sim => |*s| if (eql(s.abs, abs)) return true,
        .store, .plugin, .python, .net, .read => {},
    };
    return false;
}

// ---- runs ----

fn startSim(h: *Harness, a: Allocator, t: *const Tool, args: Args) Allocator.Error!Reply {
    assert(h.ports.ctx != null);
    assert(std.mem.startsWith(u8, t.name, "sim."));
    const sim = h.ports.sim orelse return fail(a, "{s}: {s}", .{
        t.name,
        if (h.ports.sim_why.len > 0) h.ports.sim_why else "no simulator is set up in " ++
            "this run (the app picks it from your sim rows)",
    });
    const rel = args.str("bench");
    if (!std.mem.endsWith(u8, rel, ".shbench")) {
        return fail(a, "{s}: not a bench (.shbench)", .{rel});
    }
    const abs = switch (try reads.resolve(h, a, rel)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    const seats: u16 = @intFromBool(licensed(sim.desc.name));
    const job = switch (try open(h, a, t.name, .run, std.hash.Wyhash.hash(0, abs), seats)) {
        .job => |j| j,
        .refused => |r| return r,
    };
    const ja = job.arena.allocator();
    const ctx = h.ports.ctx.?;
    const seen = switch (try view.files(h, ja, view.of(args), rel)) {
        .ok => |x| x,
        .err => |e| return abandon(h, job, a, "{s}: {s}", .{ t.name, e }),
    };
    const sized = switch (try sizes.begin(h, ja, t.name, args, abs, seen, sim)) {
        .ok => |x| x,
        .err => |e| return abandon(h, job, a, "{s}: {s}", .{ t.name, e }),
    };
    const extra = if (sized) |x| x.over.files else seen;
    const root = h.ports.root;
    const opened = switch (try spines.open.openFileOver(ctx, ja, root, abs, 0, extra)) {
        .ok => |o| o,
        .io, .design => |e| return abandon(h, job, a, "{s}: {s}", .{ rel, e }),
    };
    job.work = .{ .sim = .{
        .opened = opened,
        .run = undefined,
        .design = undefined,
        .name = "",
        .abs = try ja.dupe(u8, abs),
        .rel = try reads.tidy(ja, rel),
        .sizes = sized,
    } };
    const s = &job.work.sim;
    const optimize = eql(t.name, "sim.optimize");
    const probe = sim_probe.is(t.name);
    var select: run_entity.Select = if (probe) .{} else try selectOf(ja, t.name, args);
    if (try openConfigs(h, ja, s, select.configs, sim)) |e| {
        return abandonOpened(h, job, a, "{s}: {s}", .{ rel, e });
    }
    s.design = .{
        .project = &s.opened.project,
        .top = s.opened.top,
        .env = sim.env,
        .funcs = h.ports.funcs orelse elab.no_funcs,
        .dirs = .ofBench(s.abs, h.ports.root),
    };
    if (eql(t.name, "sim.sweep")) {
        if (sized) |x| select.sweeps =
            try std.mem.concat(ja, []const u8, &.{ select.sweeps, x.over.names });
        if (select.sweeps.len == 0) return abandonOpened(h, job, a, "sim.sweep `sweeps`: name " ++
            "at least one sweep of the bench (its `sweep` records), or sizes in `vary`", .{});
    }
    // Without corners a run is at every one the bench has, as its row says.
    const unasked = !optimize and !probe and select.corners.len == 0;
    if (unasked) select.corners = try cornersOf(ja, s.opened.project.doc(s.opened.top).?);
    const started = try run_mod.Run.start(ctx, ja, .{
        .design = s.design,
        .select = if (optimize or probe) null else select, // these push their own jobs
        .cfg = configOf(sim),
        .root = root,
    });
    s.run = switch (started) {
        .ok => |r| r,
        .err => |e| return abandonOpened(h, job, a, "{s}: {s}{s}", .{
            t.name, e, try choices(ja, s.opened.project.doc(s.opened.top).?),
        }),
    };
    s.corners = select.corners;
    if (unasked) if (try tooMany(h, a, job, t.name)) |r| return r;
    if (probe) {
        if (try sim_probe.bind(h, ja, s, t.name, args)) |why| {
            s.run.deinit(h.gpa);
            return abandonOpened(h, job, a, "{s}: {s}", .{ t.name, why });
        }
        const runs_n = s.run.jobs.len();
        const r = try begin(h, job, a, t.name, try fmtKey(a, "bench", rel));
        return if (r != .done) r else .{ .done = try sim_probe.started(a, r.done, runs_n) };
    }
    const search = optimize and sized != null; // its jobs are no run of the bench
    if (!search) if (try record(h, a, job, sim, optimize)) |r| return r;
    if (optimize) if (try sim_opt.bind(h, ja, s, args.optStr("record"), sim)) |why| {
        s.run.deinit(h.gpa);
        return abandonOpened(h, job, a, "{s}: {s}", .{ t.name, why });
    };
    s.name = (try spines.open.benchName(ja, &s.opened.project, s.opened.lib_dir, abs)) orelse
        rel[0 .. rel.len - ".shbench".len];
    const r = try begin(h, job, a, t.name, try fmtKey(a, "bench", rel));
    return if (optimize) r else upFront(a, r, s);
}

/// What a run of simulator `sim` is started with; its directory is the run's to name.
pub fn configOf(sim: ports.Sim) run_mod.tools.Config {
    assert(sim.python_path.len < 1 << 16);
    return .{
        .sim = sim.desc,
        .command = sim.command,
        .python_path = sim.python_path,
        .deck = sim.deck,
        .dir = "",
        .workers = sim.workers,
        .openvaf = sim.openvaf,
        .ssh = sim.ssh,
        .host = sim.host,
        .send_models = sim.send_models,
    };
}

/// The refusal of a started run that is too large to be at every corner unasked, or null.
fn tooMany(h: *Harness, a: Allocator, job: *Job, name: []const u8) Allocator.Error!?Reply {
    const s = &job.work.sim;
    const n = s.run.jobs.len();
    if (n <= UNASKED_MAX) return null;
    const names = try std.mem.join(a, ", ", s.corners);
    s.run.deinit(h.gpa);
    const f = "{s}: {d} jobs at every corner ({s}), at most {d} unasked: name `corners`";
    return try abandonOpened(h, job, a, f, .{ name, n, names, UNASKED_MAX });
}

/// `{task, state, jobs, corners}`: how much the started task simulates, and where.
fn upFront(a: Allocator, r: Reply, s: *const Sim) Allocator.Error!Reply {
    if (r != .done) return r;
    assert(r.done[r.done.len - 1] == '}');
    var out: std.ArrayList(u8) = .empty;
    const head = r.done[0 .. r.done.len - 1];
    try out.print(a, "{s},\"jobs\":{d}", .{ head, s.run.jobs.len() });
    if (s.corners.len > 0) {
        try out.appendSlice(a, ",\"corners\":");
        try reply.writeStrs(a, &out, s.corners);
    }
    try out.append(a, '}');
    return .{ .done = out.items };
}

/// Names the run's directory and writes its record (`run_record.zig`), or the reply that ends the
/// call: an exact duplicate of a finished run is answered from it, and a record that cannot be
/// written starts nothing.
fn record(h: *Harness, a: Allocator, job: *Job, sim: ports.Sim, optimize: bool) !?Reply {
    const s = &job.work.sim;
    const ja = job.arena.allocator();
    const io = h.ports.ctx.?.io;
    const cfg = &s.run.runner.cfg;
    if (s.request.view == .staged) {
        cfg.dir = try std.mem.concat(ja, u8, &.{ cfg.dir, run_record.STAGED });
    }
    const request = s.request.final(&s.run.digest, sim);
    const rc = recompute.ofBench(h, a, s.rel);
    const at = cfg.dir[h.ports.root.len + 1 ..];
    // A search has no jobs yet to compare; a run older than a cell it reaches is run again.
    const stale = optimize or try runs.isStale(&rc, s.rel, at);
    if (!stale) if (try run_record.duplicate(io, a, cfg.dir, &request)) |r| {
        const f = "{{\"run\":\"r{d}\",\"view\":\"{t}\",\"digest\":\"{s}\",\"note\":\"already " ++
            "run as r{d}: the same design and options; results.read and waves.* read it\"}}";
        const text = try std.fmt.allocPrint(a, f, .{ r.id, r.view, r.digest, r.id });
        free(h, job);
        return .{ .done = text };
    };
    const extra = s.opened.extra;
    const root = h.ports.root;
    s.id = switch (try run_record.begin(io, ja, root, cfg.dir, &s.request, request, extra)) {
        .ok => |id| id,
        .err => |why| {
            const r = try fail(a, "{s}", .{why});
            free(h, job);
            return r;
        },
    };
    assert(s.id > 0);
    return null;
}

/// The names a call picks of the bench (`sim.optimize` picks none: its search pushes its own).
fn selectOf(ja: Allocator, tool: []const u8, args: Args) Allocator.Error!run_entity.Select {
    const optimize = eql(tool, "sim.optimize");
    return .{
        .configs = if (optimize) &.{} else try strs(ja, args, "configs"),
        .corners = if (optimize) &.{} else try strs(ja, args, "corners"),
        .sweeps = if (eql(tool, "sim.sweep")) try strs(ja, args, "sweeps") else &.{},
        .montecarlo = if (eql(tool, "sim.mc")) try ja.dupe(u8, args.str("montecarlo")) else null,
    };
}

/// What bench `d` offers to name in a call, for the refusal of a name it does not have.
fn choices(a: Allocator, d: anytype) Allocator.Error![]const u8 {
    var perr: run_entity.PlanError = .{};
    const plan = run_entity.plan.read(a, d, &perr) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Plan => return "",
    };
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, ". The bench has");
    const kinds = .{ .{ "corners", plan.corners }, .{ "sweeps", plan.sweeps }, .{ "montecarlos", plan.montecarlos } };
    inline for (kinds) |k| {
        try out.print(a, " {s}", .{k[0]});
        if (k[1].len == 0) try out.appendSlice(a, " (none)");
        for (k[1]) |x| try out.print(a, " {s}", .{x.name});
        try out.append(a, ';');
    }
    try out.appendSlice(a, " configs");
    if (plan.configs.len == 0) try out.appendSlice(a, " (none)");
    for (plan.configs) |c| try out.print(a, " {s}", .{c});
    return out.items;
}

/// The names of bench `d`'s corners, in file order.
fn cornersOf(a: Allocator, d: anytype) Allocator.Error![]const []const u8 {
    var perr: run_entity.PlanError = .{};
    const plan = run_entity.plan.read(a, d, &perr) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Plan => return &.{}, // `Run.start` says what is wrong with it
    };
    const out = try a.alloc([]const u8, plan.corners.len);
    for (out, plan.corners) |*o, c| o.* = c.name;
    return out;
}

/// Elaborates the bench under each config (the default when none), so every cell a job
/// reaches is open before the design gate (the CLI's `openConfigs`), and adds each to the run's
/// request; why one does not.
pub fn openConfigs(
    h: *Harness,
    ja: Allocator,
    s: *Sim,
    configs: []const []const u8,
    sim: ports.Sim,
) !?[]const u8 {
    assert(configs.len <= 64);
    const dialect = run_mod.prepare.emitDialect(sim.desc);
    const funcs = h.ports.funcs orelse elab.no_funcs;
    const none = [_]?[]const u8{null};
    const dirs: run_mod.sources.Dirs = .ofBench(s.abs, h.ports.root);
    var named: [64]?[]const u8 = undefined;
    for (configs, 0..) |c, i| named[i] = c;
    const views: []const ?[]const u8 = if (configs.len == 0) &none else named[0..configs.len];
    for (views) |v| {
        const req: elab.Request = .{ .config = v, .env = sim.env, .dialect = dialect };
        switch (try spines.open.elaborateAll(h.gpa, &s.opened, s.opened.top, req, funcs)) {
            .ok => |e| {
                var x = e;
                defer x.deinit(h.gpa);
                try s.request.add(h.ports.ctx.?.io, ja, &s.opened, &x, sim.desc, dirs);
            },
            .err => |e| return e,
        }
    }
    assert(views.len >= 1);
    return null;
}

/// One frame of a run; true once its row is settled.
fn stepSim(h: *Harness, job: *Job) Allocator.Error!bool {
    assert(job.work == .sim);
    assert(job.task != 0);
    const s = &job.work.sim;
    const gpa = h.gpa;
    if (h.tasks.cancelRequested(job.task)) {
        s.run.cancel(gpa) catch |e| return settleErr(h, job, .failed, @errorName(e));
        try h.tasks.finish(gpa, job.task, .cancelled, "cancelled: the run's jobs were stopped");
        return true;
    }
    _ = s.run.submitNext(gpa, s.design, SUBMIT_PER_TICK) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return settleErr(h, job, .failed, @errorName(e)),
    };
    if (try sim_opt.step(h, job)) |why| return stopOpt(h, job, why);
    try s.run.poll();
    if (s.sizes) |x| try x.poll();
    const unsaid = h.tasks.progressOf(job.task).len == 0;
    if (unsaid or s.run.finished.items.len > 0) sayFar(h, job);
    s.run.finished.clearRetainingCapacity();
    // The next candidate, in the same frame.
    if (try sim_opt.step(h, job)) |why| return stopOpt(h, job, why);
    const idle = s.run.idle() and if (s.opt) |*o| o.done() else true;
    if (!idle) return false;
    const a = job.arena.allocator();
    const io = h.ports.ctx.?.io;
    // Their jobs are no run of the bench: nothing is saved.
    if (s.probe != null or (s.opt != null and s.sizes != null)) {
        try learnDeck(h, a);
        if (s.probe == null) {
            try h.tasks.finish(gpa, job.task, .done, try sim_opt.result(h, a, s));
            return true;
        }
        const r = try sim_probe.result(h, a, s);
        const text = if (r == .done) r.done else r.err;
        try h.tasks.finish(gpa, job.task, if (r == .done) .done else .failed, text);
        return true;
    }
    const saved = s.run.save(io, a, s.name) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return settleErr(h, job, .failed, @errorName(e)),
    };
    if (saved == .err) return settleErr(h, job, .failed, saved.err);
    try learnDeck(h, a);
    if (s.opt != null) {
        try h.tasks.finish(gpa, job.task, .done, try sim_opt.result(h, a, s));
        return true;
    }
    const count = struct {
        fn of(states: []const run_entity.State, want: run_entity.State) usize {
            return std.mem.count(run_entity.State, states, &.{want});
        }
    }.of;
    const st = s.run.jobs.state.items;
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '{');
    try what(h, a, s, &out);
    try out.print(a, ",\"jobs\":{d},\"done\":{d},\"failed\":{d},\"cancelled\":{d}", .{
        st.len, count(st, .done), count(st, .failed), count(st, .cancelled),
    });
    if (s.corners.len > 0) {
        try out.appendSlice(a, ",\"corners\":");
        try reply.writeStrs(a, &out, s.corners);
    }
    try whyFailed(a, &s.run.results, &out);
    try settleSpecs(h, a, job, saved.ok, &out);
    const missed = s.sizes == null and
        std.mem.indexOf(u8, out.items, "\"verdict\":\"fail\"") != null;
    try out.appendSlice(a, ",\"next\":\"results.read gives each job's values and yield bounds");
    if (missed) try out.appendSlice(a, "; a miss that sizes can mend: sim.optimize with `vary` " ++
        "(and `benches`, `area_max`) tries many in one call");
    try out.appendSlice(a, "\"}");
    try h.tasks.finish(gpa, job.task, .done, out.items);
    return true;
}

/// The spec table, as `results.read` gives it, of the run just saved in `dir`; the region check is
/// over the design that was simulated.
fn settleSpecs(
    h: *Harness,
    a: Allocator,
    job: *const Job,
    dir: []const u8,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    assert(std.mem.startsWith(u8, dir, h.ports.root));
    const s = &job.work.sim;
    const rc = recompute.ofBench(h, a, s.rel);
    const at = std.mem.trimStart(u8, dir[h.ports.root.len..], "/");
    const in: run_entity.spec_table.In = .{
        .plan = &s.run.plan,
        .jobs = &s.run.jobs,
        .results = &s.run.results,
    };
    var rows = try run_entity.spec_table.rows(a, in);
    const from: op_region.From = .{
        .rel = s.rel,
        .jobs = &s.run.jobs,
        .dir = at,
        .design = s.design,
    };
    const bench = try s.opened.project.doc(s.opened.top).?.canonical(a);
    const home = run_entity.spec_table.nominalJob(in);
    const region = try op_region.ofRun(&rc, from, bench, home);
    if (region) |x| try op_region.insert(a, &rows, x.row);
    try spec_rows.settled(a, rows.items, in, out);
    if (s.sizes != null) return sizes.points(a, s, out); // a sweep of sizes is no change
    try baseline.settled(h, &rc, s, out);
    const tool = if (h.tasks.find(job.task)) |t| t.tool else "";
    try best.settled(h, a, s, tool, rows.items, in, out);
}

/// `"run","view","digest"` of a settled run: what was simulated.
pub fn what(
    h: *const Harness,
    a: Allocator,
    s: *const Sim,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    assert(s.id > 0);
    const q = &s.request;
    const f = "\"run\":\"r{d}\",\"view\":\"{t}\",\"digest\":\"{s}\"";
    try out.print(a, f, .{ s.id, q.view, q.digest });
    try notSimulated(h, a, out);
}

/// `,"not_simulated"`: the staged files, which are in no view; nothing without one.
pub fn notSimulated(
    h: *const Harness,
    a: Allocator,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    if (h.files.items.len == 0) return;
    try out.appendSlice(a, ",\"not_simulated\":[");
    for (h.files.items, 0..) |x, i| {
        if (i > 0) try out.append(a, ',');
        try json.writeStr(x.rel, a, out);
    }
    try out.append(a, ']');
}

/// The kit files the deck steps of a settled run read, learned before its result is.
fn learnDeck(h: *Harness, a: Allocator) Allocator.Error!void {
    const door = h.ports.plugin orelse return;
    const found = provider.find(h, run_mod.deck.CAPABILITY) orelse return;
    try provider.learn(h, a, door, found.package);
}

/// Says on the task's row how far its run is.
fn sayFar(h: *Harness, job: *const Job) void {
    assert(job.work == .sim);
    const s = &job.work.sim;
    const st = s.run.jobs.state.items;
    const more: [3]usize = if (s.sizes) |x| x.counts() else @splat(0);
    const own = std.mem.count(run_entity.State, st, &.{.failed});
    const failed = own + more[2];
    const ended = own + std.mem.count(run_entity.State, st, &.{.done}) + more[1];
    const all = st.len + more[0];
    var buf: [PROGRESS_MAX]u8 = undefined;
    const row = h.tasks.find(job.task) orelse return;
    // tidy: allow(swallowed-error) three job counts and 16 bytes of words fit
    row.say((if (failed > 0)
        std.fmt.bufPrint(&buf, "{d}/{d} jobs · {d} failed", .{ ended, all, failed })
    else
        std.fmt.bufPrint(&buf, "{d}/{d} jobs", .{ ended, all })) catch unreachable);
}

/// `,"errors"`: why whole jobs failed, the first `ERRORS_SHOWN` different reasons. A job that
/// never reached the simulator has no raw file and no log: this is the one place it says why.
fn whyFailed(
    a: Allocator,
    r: *const run_entity.Results,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    assert(r.error_output.items.len == r.error_message.items.len);
    var seen: [ERRORS_SHOWN][]const u8 = undefined;
    var n: usize = 0;
    for (r.error_job.items, r.error_output.items, r.error_message.items) |j, output, m| {
        if (output != run_entity.limits.JOB_LEVEL) continue;
        for (seen[0..n]) |x| {
            if (eql(x, m)) break;
        } else {
            try out.appendSlice(a, if (n == 0) ",\"errors\":[" else ",");
            try json.writeStr(try std.fmt.allocPrint(a, "job {d}: {s}", .{ j, m }), a, out);
            seen[n] = m;
            n += 1;
        }
        if (n == ERRORS_SHOWN) break;
    }
    if (n > 0) try out.append(a, ']');
}

/// A search that cannot go on: its jobs are stopped and the row fails with `why`.
fn stopOpt(h: *Harness, job: *Job, why: []const u8) Allocator.Error!bool {
    // tidy: allow(swallowed-error) the row fails either way; `free` kills what is left
    job.work.sim.run.cancel(h.gpa) catch {};
    return settleErr(h, job, .failed, why);
}

// ---- store requests ----

/// A request to the store's door: the tool that asked, and what it asks of `name`.
const StoreRequest = struct {
    tool: []const u8,
    verb: ports.Store.Verb,
    kind: []const u8 = "",
    name: []const u8 = "",
    arg: []const u8 = "",
};

/// Starts `r` at the store's door (`Ports.store.start`) and answers `{task, state:
/// running}`: the request lands over frames (the grants dialog, the worker, the index
/// fetch) and `task.status` carries its answer.
pub fn startStore(h: *Harness, a: Allocator, r: StoreRequest) Allocator.Error!Reply {
    const tool, const verb, const name = .{ r.tool, r.verb, r.name };
    const s = h.ports.store orelse return fail(a, "{s}: the store is not reachable", .{tool});
    const begin_at = s.start orelse return fail(a, "{s}: the store answers at once", .{tool});
    assert(s.poll != null);
    const writes = verb == .install or verb == .update or verb == .remove;
    const object: u64 = if (writes) 0 else std.hash.Wyhash.hash(1, name);
    const job = switch (try open(h, a, tool, .store, object, 0)) {
        .job => |j| j,
        .refused => |refusal| return refusal,
    };
    const ticket = switch (try begin_at(s.ctx, a, verb, r.kind, name, r.arg)) {
        .ok => |t| t,
        .err => |e| return abandon(h, job, a, "{s}: {s}", .{ tool, e }),
    };
    // ponytail: when 64 tasks run, `begin` refuses and the door's request is never polled;
    // the door keeps it (bounded) until the session ends.
    job.work = .{ .store = .{ .ticket = ticket } };
    return begin(h, job, a, tool, try fmtKey(a, "name", name));
}

/// One frame of a store request; true once its row is settled.
fn stepStore(h: *Harness, job: *Job) Allocator.Error!bool {
    assert(job.work == .store);
    assert(job.task != 0);
    const s = h.ports.store.?;
    if (h.tasks.cancelRequested(job.task)) {
        const gone = "cancelled: the store's work, if started, goes on; its answer is dropped";
        try h.tasks.finish(h.gpa, job.task, .cancelled, gone);
        return true;
    }
    const a = job.arena.allocator();
    const got = (try s.poll.?(s.ctx, a, job.work.store.ticket)) orelse return false;
    switch (got) {
        .ok => |text| try h.tasks.finish(h.gpa, job.task, .done, text),
        .err => |why| try h.tasks.finish(h.gpa, job.task, .failed, why),
    }
    return true;
}

// ---- admission ----

/// Claim domains; a claim's object says what one job holds in its domain.
pub const Domain = enum(u32) {
    /// A bench's run directory.
    run = 1,
    /// A block's layout directory: one check of a block at a time.
    block = 2,
    /// The store's one worker: an install, update or removal holds object 0 (one at a time);
    /// a list or info of one name holds that name's.
    store = 3,
    /// One run of a given tool at a time.
    plugin = 5,
    /// One object a run, so runs go side by side within the job cap.
    python = 6,
    /// One object a call, so web calls go side by side within the job cap.
    net = 7,
    /// One object a call: a search holds nothing another needs.
    read = 8,
};

/// Licence seats a harness may hold at once (Spectre, HSPICE, sign-off checkers).
pub const SEATS_MAX: u16 = 1;

/// The admission limits: `JOBS_MAX` jobs, `SEATS_MAX` licence seats.
pub const LIMIT: resources.Capacity = .{ .jobs = JOBS_MAX, .licenses = SEATS_MAX };

/// Whether `program` takes a licence seat.
pub fn licensed(program: []const u8) bool {
    for ([_][]const u8{ "spectre", "hspice", "calibre", "pegasus", "assura", "icv" }) |p| {
        if (eql(p, program)) return true;
    }
    return false;
}

/// What `open` gives back: the admitted job, or the reply that refuses the call.
pub const Admission = union(enum) { job: *Job, refused: Reply };

/// Admits tool `tool`'s job: reserves the exclusive claim (`domain`, `object`), a job slot and
/// `seats` licence seats under the next task id, and makes the job (`begin` adds its row). The
/// refusal is `{tool}: {why}` when another job holds the claim or the capacity is used up.
pub fn open(
    h: *Harness,
    a: Allocator,
    tool: []const u8,
    domain: Domain,
    object: u64,
    seats: u16,
) Allocator.Error!Admission {
    const key: resources.Key = .{ .domain = @backingInt(domain), .object = object };
    if (try admit(h, a, key, seats)) |why| {
        return .{ .refused = try fail(a, "{s}: {s}", .{ tool, why }) };
    }
    const job = try newJob(h);
    job.admitted = h.tasks.next;
    return .{ .job = job };
}

/// Reserves an exclusive `key` and a job (and `seats`) under the next task id; the
/// refusal when another job holds the key or the capacity is used up.
fn admit(
    h: *Harness,
    a: Allocator,
    key: resources.Key,
    seats: u16,
) Allocator.Error!?[]const u8 {
    const id: ids.JobId = @fromBackingInt(@intCast(h.tasks.next));
    const claim = [_]resources.Claim{.{ .key = key, .access = .exclusive }};
    const ok = h.admission.reserve(h.gpa, id, &claim, .{ .jobs = 1, .licenses = seats }) catch |e|
        switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable, // a fresh id and one claim
        };
    if (ok) return null;
    for (h.admission.reservations.items) |r| for (r.claims) |c| if (c.key.overlaps(key)) {
        const holder: u32 = @intCast(@backingInt(r.job));
        const f = "{s}t{d} holds it: wait for it (task.status)";
        return try std.fmt.allocPrint(a, f, .{ try runsWhat(h, a, holder), holder });
    };
    return try std.fmt.allocPrint(a, "all {d} job slots or the {d} licence seat are in use: " ++
        "wait for one (task.list)", .{ JOBS_MAX, SEATS_MAX });
}

/// `{bench} runs ({tool}): ` of the task that holds a bench; "" when it is no run here.
fn runsWhat(h: *const Harness, a: Allocator, task: u32) Allocator.Error![]const u8 {
    const s = for (h.jobs.items) |j| {
        if (j.task == task and j.work == .sim) break &j.work.sim;
    } else return "";
    const tool = for (h.tasks.rows.items) |*x| {
        if (x.id == task) break x.tool;
    } else "a run";
    return std.fmt.allocPrint(a, "{s} runs ({s}): ", .{ s.rel, tool });
}

// ---- rows and jobs ----

fn newJob(h: *Harness) Allocator.Error!*Job {
    const job = try h.gpa.create(Job);
    job.* = .{ .task = 0, .arena = .init(h.gpa), .work = undefined };
    return job;
}

/// Adds the task row, its receipt and the job; `{task, state: running}`. Nothing has run yet: a
/// run's jobs start at the next tick.
pub fn begin(
    h: *Harness,
    job: *Job,
    a: Allocator,
    tool: []const u8,
    key: []const u8,
) Allocator.Error!Reply {
    const id = try h.tasks.start(h.gpa, tool) orelse {
        free(h, job);
        return fail(a, "{d} tasks are running: wait for one (task.status)", .{64});
    };
    try receipts.started(h, id, tool, key);
    assert(id == job.admitted); // admitted under the id the row got
    job.task = id;
    try h.jobs.append(h.gpa, job);
    const running_text = "{{\"task\":\"t{d}\",\"state\":\"running\"}}";
    return .{ .done = try std.fmt.allocPrint(a, running_text, .{id}) };
}

fn settleErr(h: *Harness, job: *Job, state: TaskState, why: []const u8) Allocator.Error!bool {
    assert(state != .running);
    assert(job.task != 0);
    try h.tasks.finish(h.gpa, job.task, state, why);
    return true;
}

fn free(h: *Harness, job: *Job) void {
    release(h, job);
    switch (job.work) {
        .sim => |*s| {
            if (s.opt) |*o| o.deinit(h.gpa); // it borrows the run's plan
            if (s.sizes) |x| x.deinit(h.gpa);
            s.run.deinit(h.gpa);
            s.opened.deinit();
        },
        .store => {},
        .plugin => {},
        .python => |*p| p.child.deinit(),
        .net => |*n| n.join(),
        .read => |r| r.end(h.gpa),
    }
    job.arena.deinit();
    h.gpa.destroy(job);
}

/// Drops a job that never started: its reservation too, or the next start, admitted
/// under the same task id, would find it taken.
pub fn abandon(
    h: *Harness,
    job: *Job,
    a: Allocator,
    comptime f: []const u8,
    args: anytype,
) !Reply {
    const r = try fail(a, f, args);
    drop(h, job);
    return r;
}

/// `abandon` of a run whose bench is already open.
pub fn abandonOpened(
    h: *Harness,
    job: *Job,
    a: Allocator,
    comptime f: []const u8,
    x: anytype,
) !Reply {
    const r = try fail(a, f, x);
    job.work.sim.opened.deinit();
    drop(h, job);
    return r;
}

fn drop(h: *Harness, job: *Job) void {
    release(h, job);
    job.arena.deinit();
    h.gpa.destroy(job);
}

fn release(h: *Harness, job: *Job) void {
    // tidy: allow(swallowed-error) a job admitted under `admitted` holds its reservation
    if (job.admitted != 0) h.admission.finish(h.gpa, @fromBackingInt(job.admitted)) catch
        unreachable;
    job.admitted = 0;
}

fn fmtKey(a: Allocator, name: []const u8, value: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{{\"{s}\":", .{name});
    try @import("../../../entity/json/json.zig").writeStr(value, a, &out);
    try out.append(a, '}');
    return out.items;
}

const fail = reply.fail;

fn strs(a: Allocator, args: Args, name: []const u8) Allocator.Error![]const []const u8 {
    const items = args.list(name);
    const out = try a.alloc([]const u8, items.len);
    for (items, out) |n, *s| s.* = try a.dupe(u8, args.tree.asStr(n).?);
    return out;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}
