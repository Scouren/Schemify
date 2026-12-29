//! The runs that go on without the window (`run/kept.zig`): when the project opens they are looked
//! for under `.schemify/runs/`, said and listed in the Results pane, each with what it
//! runs, where and how far it is; picking one opens its bench and takes it up, so its results, and
//! every log line written meanwhile, are read as if the window had been there. `leave` lets the run
//! in flight go on when the window, or the project, closes. The project's Python scripts that run
//! on their own are in the same list (`script_cmd.zig`).
//!
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("../platform/platform.zig");
const run_mod = @import("../run/run.zig");
const ed = @import("editor.zig");
const opening = @import("opening.zig");
const script_cmd = @import("script_cmd.zig");
const sim_cmd = @import("sim_cmd.zig");
const sim_follow = @import("sim_follow.zig");
const sim_state = @import("sim_state.zig");
const waves = @import("waves.zig");
const Editor = ed.Editor;
const kept = run_mod.kept;
const rs = sim_state.results;

/// How often the list is read again while a run of it goes on.
pub const LOOK_MS = 2000;

/// One frame: the first look at a project, the list while a run of it goes on, and the bench a
/// picked run waits for. Whether anything shown changed.
pub fn step(e: *Editor) Allocator.Error!bool {
    const rv = &e.sim.rv;
    if (e.sim.ctx == null or e.sim.rig.keeper.len == 0) return false;
    if (rv.wanted) |w| {
        const h, _ = e.active() orelse return false;
        const path = e.session.docs.pathOf(h) orelse return false;
        if (!std.mem.eql(u8, path, w.bench)) return false;
        rv.wanted = null;
        try sim_cmd.takeUp(e, w.select, w.dir);
        return true;
    }
    const ended = try script_cmd.step(e);
    const first = rv.looked_ms == null;
    const due = first or (rv.goesOn() and e.now_ms -| rv.looked_ms.? >= LOOK_MS);
    if (!due) return ended;
    const before = rv.runs.items.len;
    try refresh(e);
    if (!first) return before > 0;
    if (rv.runs.items.len == 0) return false;
    var on: usize = 0;
    for (rv.runs.items) |r| on += @intFromBool(r.alive);
    const over = rv.runs.items.len - on;
    try waves.showResults(e);
    try e.sayf("simulations of this project went on without the window: {d} finished, " ++
        "{d} still running (Results lists them)", .{ over, on });
    return true;
}

/// Reads the list again: every kept run of the project nobody has read yet, but the one shown.
pub fn refresh(e: *Editor) Allocator.Error!void {
    const rv = &e.sim.rv;
    const ctx = e.sim.ctx orelse return;
    rv.looked_ms = e.now_ms;
    rv.runs.clearRetainingCapacity();
    var keep = rv.runs_arena.promote(ctx.gpa);
    _ = keep.reset(.retain_capacity);
    defer rv.runs_arena = keep.state;
    const a = keep.allocator();
    const root = try std.fmt.allocPrint(a, "{s}/.schemify/runs", .{e.session.root});
    const own = if (e.sim.run) |*r| r.runner.cfg.dir else "";
    for (try platform.fs.children(ctx.io, a, root)) |name| {
        const dir = try std.fs.path.join(a, &.{ root, name });
        if (std.mem.eql(u8, dir, own) or !try kept.unread(ctx.io, a, dir)) continue;
        const spec = try kept.readSpec(ctx.io, a, dir) orelse continue;
        if (rv.runs.items.len == rs.RUNS_MAX) break;
        if (try row(ctx, a, dir, spec)) |r| try rv.runs.append(ctx.gpa, r);
    }
    try script_cmd.rows(e, a, &rv.runs);
}

/// What the list says of the run in `dir`; null: stopped before a job ended, so there is nothing to
/// read.
fn row(
    ctx: *const platform.Context,
    a: Allocator,
    dir: []const u8,
    spec: *const kept.Spec,
) Allocator.Error!?rs.Kept {
    const ends = try kept.ends(ctx.io, a, dir);
    // A job that was wrong before it was handed over is in no journal.
    const all = ends.over or ends.ran + ends.stopped >= spec.jobs;
    const alive = try kept.alive(ctx.io, a, dir);
    if (!alive and ends.ran == 0 and ends.stopped > 0) return null;
    // Without its keeper a run here has stopped; one on a host goes on there, unwatched.
    const what = if (alive)
        "running"
    else if (ends.stopped > 0)
        "stopped"
    else if (all)
        "finished"
    else if (spec.host == null) "stopped" else "disconnected";
    const to = if (!alive and !all and ends.stopped == 0) "from" else "on";
    const where = if (spec.host) |h| try std.fmt.allocPrint(a, " {s} {s}", .{ to, h }) else "";
    return .{
        .dir = dir,
        .bench = spec.bench,
        .select = spec.select,
        .alive = alive,
        .label = try std.fmt.allocPrint(a, "{s}: {s}{s}, {d}/{d} jobs", .{
            sim_follow.short(spec.name), what,      where,
            @min(ends.ran, spec.jobs),   spec.jobs,
        }),
    };
}

/// `results.hist.kept.<i>`: opens the run's bench, then takes the run up (`step`).
pub fn pick(e: *Editor, i: usize) Allocator.Error!void {
    const rv = &e.sim.rv;
    if (i >= rv.runs.items.len) return e.say("results.history: no such run");
    const r = rv.runs.items[i];
    if (r.script) {
        const dir = try e.frame.allocator().dupe(u8, r.dir);
        if (try script_cmd.show(e, dir, true)) try refresh(e);
        return;
    }
    const ctx = e.sim.ctx.?;
    var keep = rv.wanted_arena.promote(ctx.gpa);
    _ = keep.reset(.retain_capacity);
    defer rv.wanted_arena = keep.state;
    const a = keep.allocator();
    rv.wanted = .{
        .dir = try a.dupe(u8, r.dir),
        .bench = try a.dupe(u8, r.bench),
        .select = try a.dupe(u8, r.select),
        .label = "",
        .alive = r.alive,
    };
    try opening.openNamed(e, rv.wanted.?.bench);
}

/// `results.hist.stop.<i>`: ends the run's jobs, here and on its host.
pub fn stop(e: *Editor, i: usize) Allocator.Error!void {
    const rv = &e.sim.rv;
    if (i >= rv.runs.items.len) return e.say("results.history: no such run");
    const r = rv.runs.items[i];
    const io = e.sim.ctx.?.io;
    const a = e.frame.allocator();
    if (r.script) {
        const why = try run_mod.kept_script.stop(io, a, r.dir) orelse
            return e.sayf("stopping {s}", .{r.label});
        return e.sayf("results.history: {s}", .{why});
    }
    for ([_]kept.Ask{ .{ .stop = .{} }, .{ .end = .{} } }) |w| {
        const why = kept.say(io, a, r.dir, kept.QUEUE, w) catch |x| switch (x) {
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (why) |m| return e.sayf("results.history: {s}", .{m});
    }
    try e.sayf("stopping {s}", .{r.label});
    rv.looked_ms = e.now_ms;
}

/// Lets the run in flight go on without the window: its jobs not handed over yet are now. Whether
/// there was one.
pub fn leave(e: *Editor) Allocator.Error!bool {
    const s = &e.sim;
    if (!s.running or s.run.?.runner.kept == null) return false;
    const gpa = s.ctx.?.gpa;
    if (e.project.doc(s.bench.?) != null) s.run.?.leave(gpa, sim_cmd.designOf(e)) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try e.sayf("simulate: {t}", .{err});
    };
    s.running = false;
    return true;
}
