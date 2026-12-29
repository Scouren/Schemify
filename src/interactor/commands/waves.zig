//! The waves the Results pane shows: a raw file read into `Sim.plots`, from the job picked
//! (`results.waves`, and again whenever another job is picked or a run ended while the pane shows
//! waves), from a file the waves chooser picked, or from the agent's `waves.show`. One owner reads
//! the file, installs the plots and drops them: `plots`, `plot`, `shown`, `waves_job` and
//! `waves_note` are written only here. What the person picked to see (`Sim.wv`) is by name and
//! stays from one file to the next; `waves_cmd.zig` changes it.
//!
//! Allocation failure is the only error; a file that does not read is the status line.
//!
//! Contents: `Shown`, `show(e, name, bytes) !void`, `openJob(e) !void`, `follow(e) !void`,
//! `chart(e, a, job, raw, names) !Shown`, `pickPlot(e, i) !void`, `resolve(e) !void`,
//! `clear(s, gpa) void`, `showResults(e) !void`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../platform/platform.zig");
const panes = @import("../../entity/panes/panes.zig");
const run_entity = @import("../../entity/run/run.zig");
const wave = @import("../../entity/wave/wave.zig");
const ed = @import("editor.zig");
const sim_state = @import("sim_state.zig");
const Editor = ed.Editor;
const Sim = sim_state.Sim;

/// The least height of the bottom dock that shows a plot under the table of jobs, px: a dock kept
/// small for the checks grows when the person asks for waves.
const ROOM_PX = 420;

/// What `chart` did: the plot charted and its columns' names, or why not.
pub const Shown = union(enum) {
    ok: struct { plot: []const u8, vectors: []const []const u8 },
    err: []const u8,
};

/// Shows raw file `name` (`bytes`) in the Results pane, replacing its plots.
pub fn show(e: *Editor, name: []const u8, bytes: []const u8) Allocator.Error!void {
    assert(name.len > 0);
    const ctx = e.sim.ctx orelse return e.say("this window cannot read waveforms");
    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena.deinit();
    const plots = switch (try parse(ctx.gpa, arena.allocator(), bytes)) {
        .plots => |p| p,
        .err => |why| return e.sayf("{s}: {s}", .{ name, why }),
    };
    try install(e, plots, .{ .job = 0, .file = name });
    try e.sayf("waves of {s}", .{name});
}

/// `results.waves`: reads the selected job's raw file; the Results pane draws what it holds.
pub fn openJob(e: *Editor) Allocator.Error!void {
    assert(e.active() != null);
    const s = &e.sim;
    const t = s.view() orelse return e.say("nothing simulated yet: S simulates the bench, and " ++
        "Waves, Open a waveform file reads one");
    const j = s.selected;
    if (j >= t.jobs.len() or !t.jobs.state.items[j].finished()) {
        return e.sayf("job {d} has not finished: its waves come with its end", .{j});
    }
    s.rv.tab = .waves;
    try readJob(e, t, j);
    try showResults(e);
    const bottom = @backingInt(panes.docks.Dock.bottom);
    if (e.dock_size.px[bottom]) |px| if (px < ROOM_PX) {
        e.dock_size.want[bottom] = ROOM_PX;
    };
    if (s.waves_note.items.len > 0) return e.sayf("job {d}: {s}", .{ j, s.waves_note.items });
    try e.sayf("waves of job {d}", .{j});
}

/// The waves of the job picked now, when the pane shows waves: another job was picked, or a run
/// ended. A file opened by hand, and the last run's plots while this one runs, stay.
pub fn follow(e: *Editor) Allocator.Error!void {
    const s = &e.sim;
    if (s.rv.tab != .waves or s.wv.file.items.len > 0) return;
    const t = s.view() orelse return;
    const j = s.selected;
    assert(s.ctx != null);
    if (j >= t.jobs.len() or !t.jobs.state.items[j].finished()) return;
    try readJob(e, t, j);
}

/// Installs the plots of finished job `j` of `t`, or why there are none.
// tidy: allow-fn(allocation-in-loop) one path and one text per raw name the simulator writes
fn readJob(e: *Editor, t: sim_state.results.Tables, j: u32) Allocator.Error!void {
    const s = &e.sim;
    const ctx = s.ctx.?;
    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try std.fmt.allocPrint(a, "{s}/{d}", .{ t.dir, j });
    const default_raw: []const []const u8 = &.{run_entity.limits.RAW};
    const raws = if (t.live) s.run.?.runner.cfg.sim.raw else default_raw;
    var plots: std.ArrayList(wave.RawPlot) = .empty;
    var why: []const u8 = "the job wrote no waveforms; its output says why";
    for (raws) |name| {
        const at = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name });
        const bytes = switch (try platform.fs.read(ctx.io, a, at)) {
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
}

/// The path of the raw file shown, in `a`; null when none is.
pub fn path(e: *const Editor, a: Allocator) Allocator.Error!?[]const u8 {
    const s = &e.sim;
    const j = s.waves_job orelse return null;
    const file = s.wv.file.items;
    if (file.len > 0) return try std.fs.path.resolve(a, &.{ e.session.root, file });
    const t = s.view() orelse return null;
    const names: []const []const u8 = if (t.live)
        s.run.?.runner.cfg.sim.raw
    else
        &.{run_entity.limits.RAW};
    for (names) |name| {
        const at = try std.fmt.allocPrint(a, "{s}/{d}/{s}", .{ t.dir, j, name });
        if (platform.fs.exists(s.ctx.?.io, at)) return at;
    }
    return null;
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
    const ctx = e.sim.ctx orelse return .{ .err = "this window cannot read waveforms" };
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
    const shown = try a.alloc([]const u8, names.len);
    for (names, shown) |n, *o| {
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
        o.* = try a.dupe(u8, p.vars[v].name);
    }
    const plot = try a.dupe(u8, p.name);
    const v = &e.sim.wv;
    v.forget(ctx.gpa);
    for (shown) |n| _ = try v.toggle(ctx.gpa, n);
    e.sim.rv.tab = .waves;
    taken = true; // `install` owns the plots from here, also when it fails
    try install(e, plots, .{ .job = job, .plot = @intCast(at) });
    try showResults(e);
    try e.sayf("waves: job {d}, {d} vector(s) of plot {s}", .{ job, names.len, plot });
    return .{ .ok = .{ .plot = plot, .vectors = shown } };
}

/// Shows plot `i` of the file, from its whole axis when it is another one's.
pub fn pickPlot(e: *Editor, i: usize) Allocator.Error!void {
    const s = &e.sim;
    const gpa = s.ctx.?.gpa;
    assert(i < s.plots.items.len);
    const name = s.plots.items[i].name;
    const v = &s.wv;
    if (!std.ascii.eqlIgnoreCase(v.analysis.items, name)) {
        v.whole();
        v.x_log = null;
        v.analysis.clearRetainingCapacity();
        try v.analysis.appendSlice(gpa, name);
    } else if (v.x) |x| {
        const all = wave.span(s.plots.items[i].col(0), .linear);
        if (x[1] <= all.min or x[0] >= all.max) v.whole();
    }
    s.plot = @intCast(i);
    try resolve(e);
}

/// Traces of a plot nobody picked signals of.
const FIRST = 4;

/// Finds the picked signals in the plot shown; none of them there: the ones its bench measures,
/// else its first few, the nets of the bench itself before those of the cells below.
pub fn resolve(e: *Editor) Allocator.Error!void {
    const s = &e.sim;
    const gpa = s.ctx.?.gpa;
    s.shown.clearRetainingCapacity();
    s.epoch +%= 1;
    e.flags.ui_stale = true;
    if (s.plots.items.len == 0) return;
    const p = &s.plots.items[s.plot];
    for (s.wv.names.items) |n| if (p.findVar(n)) |v| {
        if (v > 0) try s.shown.append(gpa, @intCast(v));
    };
    if (s.shown.items.len > 0 or (s.wv.is.picked and s.wv.names.items.len == 0)) return;
    for (0..3) |rank| {
        for (p.vars[1..], 1..) |v, k| {
            if (s.shown.items.len == FIRST) return;
            const top = v.kind == .voltage and std.mem.indexOfScalar(u8, v.name, '.') == null;
            const at: usize = if (measured(e, v.name)) 0 else if (top) 1 else 2;
            if (at == rank) try s.shown.append(gpa, @intCast(k));
        }
        if (rank == 0 and s.shown.items.len > 0) return;
    }
}

/// Whether an output of the bench in front reads vector `name`.
fn measured(e: *const Editor, name: []const u8) bool {
    const h = e.sim.front orelse return false;
    const d = e.project.doc(h) orelse return false;
    for (d.outputs.items(.fields)) |f| {
        if (std.ascii.findIgnoreCase(d.strings.get(f[1]), name) != null) return true;
    }
    return false;
}

/// Forgets the opened raw file; what the person picked to see stays.
pub fn clear(s: *Sim, gpa: Allocator) void {
    wave.freePlots(gpa, &s.plots);
    s.plots = .empty;
    s.plot = 0;
    s.waves_job = null;
    s.shown.clearRetainingCapacity();
    s.waves_note.clearRetainingCapacity();
    s.wv.file.clearRetainingCapacity();
    s.wv.is.stale = false;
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

/// What `install` records beside the plots: the job they are of, or the file; which one the pane
/// charts (null: the analysis shown before, else the last with more than a point); and why the
/// file did not read (empty: it did).
const Install = struct {
    job: u32,
    file: []const u8 = "",
    plot: ?u32 = null,
    note: []const u8 = "",
};

/// Makes `plots` the pane's, replacing the old ones. `plots` belong to the Sim from the first line
/// on: an allocation failure later leaves them there.
fn install(e: *Editor, plots: std.ArrayList(wave.RawPlot), at: Install) Allocator.Error!void {
    const s = &e.sim;
    const gpa = s.ctx.?.gpa;
    clear(s, gpa);
    s.plots = plots;
    s.waves_job = at.job;
    try s.wv.file.appendSlice(gpa, at.file);
    try s.waves_note.appendSlice(gpa, at.note);
    if (at.file.len > 0) s.rv.tab = .waves;
    if (at.file.len > 0) try showResults(e);
    if (plots.items.len == 0) return resolve(e);
    var pick: usize = plots.items.len - 1;
    for (plots.items, 0..) |*p, i| {
        if (p.n > 1) pick = i;
    }
    for (plots.items, 0..) |*p, i| {
        if (std.ascii.eqlIgnoreCase(p.name, s.wv.analysis.items)) pick = i;
    }
    try pickPlot(e, at.plot orelse pick);
    assert(s.waves_job != null);
}
