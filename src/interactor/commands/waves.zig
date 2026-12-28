//! The waves the Results pane shows: a raw file read into `Sim.plots`, from a job
//! (`results.waves`), from a file the waves chooser picked, or from the agent's `waves.show`. One
//! owner reads the file, installs the plots and drops them: `plots`, `plot`, `waves_job` and
//! `waves_note` are written only here, `shown` also by `layout_bridge_ops.sendToViewer` (it appends
//! the nets it sends). The pane draws the plot's first traces as text
//! charts.
//!
//! Allocation failure is the only error; a file that does not read is the status line.
//!
//! Contents: `Shown`, `show(e, name, bytes) !void`, `openJob(e) !void`,
//! `chart(e, a, job, raw, names) !Shown`, `clear(s, gpa) void`, `showResults(e) !void`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../platform/platform.zig");
const run_entity = @import("../../entity/run/run.zig");
const wave = @import("../../entity/wave/wave.zig");
const ed = @import("editor.zig");
const sim_state = @import("sim_state.zig");
const Editor = ed.Editor;
const Sim = sim_state.Sim;

/// What `chart` did: the plot charted and its columns' names, or why not.
pub const Shown = union(enum) {
    ok: struct { plot: []const u8, vectors: []const []const u8 },
    err: []const u8,
};

/// Shows raw file `name` (`bytes`) in the Results pane, replacing its plots.
// ponytail: the pane's heading says "job 0" for a file (no job of ours); a file heading when
// the Results pane has one.
pub fn show(e: *Editor, name: []const u8, bytes: []const u8) Allocator.Error!void {
    assert(name.len > 0);
    const ctx = e.sim.ctx orelse return e.say("the editor cannot read waves (no simulator rig)");
    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena.deinit();
    const plots = switch (try parse(ctx.gpa, arena.allocator(), bytes)) {
        .plots => |p| p,
        .err => |why| return e.sayf("{s}: {s}", .{ name, why }),
    };
    try install(e, plots, .{ .job = 0 });
    try e.sayf("waves: {s}, {d} plot(s)", .{ name, e.sim.plots.items.len });
}

/// `results.waves`: reads the selected job's raw file; the Results pane draws what it holds.
// tidy: allow-fn(allocation-in-loop) one path and one text per raw name the simulator writes
pub fn openJob(e: *Editor) Allocator.Error!void {
    assert(e.active() != null);
    const s = &e.sim;
    const ctx = s.ctx orelse return e.say("results.waves: no run");
    const t = s.view() orelse return e.say("results.waves: nothing simulated yet");
    const j = s.selected;
    if (j >= t.jobs.len() or !t.jobs.state.items[j].finished()) {
        return e.sayf("results.waves: job {d} has not finished", .{j});
    }
    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try std.fmt.allocPrint(a, "{s}/{d}", .{ t.dir, j });
    const default_raw: []const []const u8 = &.{run_entity.limits.RAW};
    const raws = if (s.run) |*r| r.runner.cfg.sim.raw else default_raw;
    var plots: std.ArrayList(wave.RawPlot) = .empty;
    var why: []const u8 = "no raw file (the job wrote none)";
    for (raws) |name| {
        const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name });
        const bytes = switch (try platform.fs.read(ctx.io, a, path)) {
            .ok => |b| b,
            .err => continue,
        };
        switch (try parse(ctx.gpa, a, bytes)) {
            .plots => |p| {
                plots = p;
                why = "";
                break;
            },
            .err => |reason| why = try std.fmt.allocPrint(a, "{s}: {s}", .{ name, reason }),
        }
    }
    try install(e, plots, .{ .job = j, .note = why });
    if (why.len > 0) return e.sayf("results.waves: {s}", .{why});
    try e.sayf("waves: job {d}, {d} plot(s)", .{ j, s.plots.items.len });
}

/// `waves.show` (the agent's): replaces the pane's plots with raw file `raw`'s and charts the
/// columns named `names`, which must be in one plot (the first name's); the Results pane
/// opens. Texts are in `a`.
// tidy: allow-fn(allocation-in-loop) one name and one text per vector, at most eight
pub fn chart(
    e: *Editor,
    a: Allocator,
    job: u32,
    raw: []const u8,
    names: []const []const u8,
) Allocator.Error!Shown {
    assert(names.len > 0);
    const ctx = e.sim.ctx orelse {
        return .{ .err = "the editor cannot read waves (no simulator rig)" };
    };
    var plots = switch (try parse(ctx.gpa, a, raw)) {
        .plots => |p| p,
        .err => |why| return .{ .err = try std.fmt.allocPrint(a, "job {d}: {s}", .{ job, why }) },
    };
    var taken = false;
    defer if (!taken) wave.freePlots(ctx.gpa, &plots);
    const at = for (plots.items, 0..) |*p, i| {
        if (p.findVar(names[0]) != null) break i;
    } else return .{ .err = try std.fmt.allocPrint(
        a,
        "no vector `{s}` in job {d} (waves.list lists them)",
        .{ names[0], job },
    ) };
    const p = &plots.items[at];
    const cols = try a.alloc(u32, names.len);
    const shown = try a.alloc([]const u8, names.len);
    for (names, cols, shown) |n, *c, *o| {
        const v = p.findVar(n) orelse return .{ .err = try std.fmt.allocPrint(
            a,
            "no vector `{s}` in plot `{s}` of job {d} (waves.list lists them)",
            .{ n, p.name, job },
        ) };
        if (v == 0) return .{ .err = try std.fmt.allocPrint(
            a,
            "`{s}` is the scale of plot `{s}`, not a trace",
            .{ n, p.name },
        ) };
        c.* = @intCast(v);
        o.* = try a.dupe(u8, p.vars[v].name);
    }
    const plot = try a.dupe(u8, p.name);
    taken = true; // `install` owns the plots from here, also when it fails
    try install(e, plots, .{ .job = job, .plot = @intCast(at), .shown = cols });
    try e.sayf("waves: job {d}, {d} vector(s) of plot {s}", .{ job, names.len, plot });
    return .{ .ok = .{ .plot = plot, .vectors = shown } };
}

/// Forgets the opened raw file and what was charted of it (it belonged to another run).
pub fn clear(s: *Sim, gpa: Allocator) void {
    wave.freePlots(gpa, &s.plots);
    s.plots = .empty;
    s.waves_job = null;
    s.shown.clearRetainingCapacity();
    s.waves_note.clearRetainingCapacity();
    assert(s.plots.items.len == 0);
}

/// Shows the Results pane (nothing when the UI declares none).
pub fn showResults(e: *Editor) Allocator.Error!void {
    assert(e.panes.len < 1 << 16);
    _ = e.docks.open(e.gpa, e.panes, "results") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownPane, error.EmptyDock => return,
    };
}

// ---- private ----

/// A raw file's plots (owned by the caller's `gpa`), or why it did not read (in `a`).
const Read = union(enum) { plots: std.ArrayList(wave.RawPlot), err: []const u8 };

fn parse(gpa: Allocator, a: Allocator, bytes: []const u8) Allocator.Error!Read {
    var diag: wave.Diag = .init(a);
    const plots = wave.parseRaw(gpa, bytes, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Empty, error.Header, error.Truncated, error.Values, error.NoPlots => |re| {
            var w: std.Io.Writer.Allocating = .init(a);
            diag.write(re, &w.writer) catch return error.OutOfMemory;
            return .{ .err = w.written() };
        },
    };
    return .{ .plots = plots };
}

/// What `install` records beside the plots: where they came from, which one the pane charts
/// (null: the last), the columns charted, and why the file did not read (empty: it did).
const Install = struct {
    job: u32,
    plot: ?u32 = null,
    shown: []const u32 = &.{},
    note: []const u8 = "",
};

/// Makes `plots` the pane's, replacing the old ones, and opens the Results pane. `plots`
/// belong to the Sim from the first line on: an allocation failure later leaves them there.
fn install(e: *Editor, plots: std.ArrayList(wave.RawPlot), at: Install) Allocator.Error!void {
    const s = &e.sim;
    const gpa = s.ctx.?.gpa;
    wave.freePlots(gpa, &s.plots);
    s.plots = plots;
    const last: u32 = @intCast(plots.items.len -| 1);
    s.plot = at.plot orelse last;
    s.waves_job = at.job;
    s.shown.clearRetainingCapacity();
    try s.shown.appendSlice(gpa, at.shown);
    s.waves_note.clearRetainingCapacity();
    try s.waves_note.appendSlice(gpa, at.note);
    s.epoch +%= 1;
    e.flags.ui_stale = true;
    try showResults(e);
    assert(s.waves_job != null);
}
