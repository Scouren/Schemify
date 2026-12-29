//! The editor's simulation owner state: the shown run's `interactor/run` tables, whether it is
//! still being driven, the selected job and the numbers the Results pane keys on. `sim_cmd.zig`
//! writes it; the presenter reads it.
//!
//! The run is frame-polled, never threaded: jobs are child processes the runner starts and reaps
//! without blocking, and the frame prepares a few decks per step. ponytail: one run at a time, no
//! history and no optimizer. Invariants: `running` implies `run != null`, `bench != null`,
//! `ctx != null`; the run's texts (plan, command, directories) live in `arena`. Allocation failure
//! is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const platform = @import("../platform/platform.zig");
const run_mod = @import("../run/run.zig");
const run_entity = @import("../../entity/run/run.zig");
const wave = @import("../../entity/wave/wave.zig");
const sim_pick = @import("sim_pick.zig");
const door_job = @import("door_job.zig");
/// The pane's sort, filter, history and log state.
pub const results = @import("results_state.zig");
const waves_state = @import("waves_state.zig");

/// Jobs one frame prepares and submits.
pub const SUBMIT_PER_FRAME: u32 = 8;
/// The run's poll period while it is driven (ms).
pub const POLL_MS: u32 = 25;

/// How the results of a bench were looked at when another one came to the front: the run shown (its
/// directory), the job picked and the waves.
pub const Look = struct {
    bench: doc.open.DocHandle,
    dir: []u8,
    job: u32,
    wv: waves_state.View,

    /// Frees it.
    pub fn deinit(l: *Look, gpa: Allocator) void {
        gpa.free(l.dir);
        l.wv.deinit(gpa);
        l.* = undefined;
    }
};

/// The run a `Sim` drives (its tables are `run_entity`'s).
pub const Run = run_mod.Run;

/// The simulation owner.
pub const Sim = struct {
    /// The process's I/O, lent once by the app (or a test); null: no run can start.
    ctx: ?*const platform.Context = null,
    rig: sim_pick.Rig = .{},
    /// Owns the run's texts; reset when the next run starts.
    arena: std.heap.ArenaAllocator.State = .{},
    run: ?run_mod.Run = null,
    /// The bench `run` simulates, and the name its results are saved under.
    bench: ?doc.open.DocHandle = null,
    name: []const u8 = "",
    /// `sim.optimize`: the record's optimizer bound to `run` (null: a plain Simulate), and the
    /// record's name (the run's arena keeps it). See `sim_optimize.zig`.
    opt: ?run_entity.OptRun = null,
    opt_name: []const u8 = "",
    /// The bench whose results the pane shows: the last one in front (`sim_follow.zig`), and its
    /// name as its runs are saved under. Null: no bench was opened yet.
    front: ?doc.open.DocHandle = null,
    front_name: std.ArrayList(u8) = .empty,
    /// How the other open benches' results were looked at.
    looks: std.ArrayList(Look) = .empty,
    /// Counts the tables the pane showed (a run started, an earlier one loaded), and
    /// `Editor.generation` when the last ones came: what an edit since makes of the results.
    runs: u32 = 0,
    generation: u32 = 0,
    /// The run is still being submitted, polled or saved.
    running: bool = false,
    /// A cancel was asked and not yet passed to the run.
    cancel: bool = false,
    /// The job the waves, logs and OP marks follow.
    selected: u32 = 0,
    /// Bumped whenever anything the Results pane shows changed.
    epoch: u32 = 0,
    /// The first progress line of the run (`Runner.progress`), copied.
    progress: std.ArrayList(u8) = .empty,
    /// The run directory the results were saved to, "" before.
    saved: []const u8 = "",
    /// Why the last start was refused or the last save failed, "" none.
    note: []const u8 = "",
    /// The raw file `results.waves` opened: its job (0 for a file opened by hand, `wv.file`), the
    /// plots read and, when it did not read, why. The waves dock (`results.dock`) draws the plot
    /// shown.
    waves_job: ?u32 = null,
    plots: std.ArrayList(wave.RawPlot) = .empty,
    waves_note: std.ArrayList(u8) = .empty,
    /// The plot of `plots` the pane charts, and its columns that have a trace.
    plot: u32 = 0,
    shown: std.ArrayList(u32) = .empty,
    /// How they are looked at: it stays when another job, or the next run, is shown.
    wv: waves_state.View = .{},
    /// The Results pane's sort, filter, history and log (`results_cmd.zig`).
    rv: results.State = .{},
    /// The plugin job of the Netlist view or `script.run`, and `script.edit`'s file.
    door: door_job.State = .{},

    /// Frees the run and its texts.
    pub fn deinit(s: *Sim) void {
        assert(!s.running or s.run != null);
        if (s.ctx) |c| {
            if (s.opt) |*o| o.deinit(c.gpa);
            if (s.run) |*r| r.deinit(c.gpa);
            s.arena.promote(c.gpa).deinit();
            s.progress.deinit(c.gpa);
            wave.freePlots(c.gpa, &s.plots);
            s.waves_note.deinit(c.gpa);
            s.shown.deinit(c.gpa);
            s.wv.deinit(c.gpa);
            s.front_name.deinit(c.gpa);
            for (s.looks.items) |*l| l.deinit(c.gpa);
            s.looks.deinit(c.gpa);
            s.rv.deinit(c.gpa);
            s.door.deinit(c.gpa);
        }
        s.* = undefined;
    }

    /// Whether the frame must keep polling (the window's wake time).
    pub fn polling(s: *const Sim) bool {
        assert(!s.running or s.run != null);
        return s.running or s.door.job != null;
    }

    /// Whether this session's run is of the bench the pane shows.
    pub fn ownRun(s: *const Sim) bool {
        if (s.run == null) return false;
        const f = s.front orelse return true;
        const b = s.bench orelse return true;
        return b.eql(f);
    }

    /// The tables the pane lists: a loaded earlier run's, else this session's run of the bench.
    pub fn view(s: *const Sim) ?results.Tables {
        if (s.rv.loaded) |*l| return .{
            .jobs = &l.jobs,
            .results = &l.results,
            .dir = l.dir,
            .live = false,
        };
        if (!s.ownRun()) return null;
        const r = &s.run.?;
        assert(r.runner.cfg.dir.len > 0);
        return .{ .jobs = &r.jobs, .results = &r.results, .dir = r.runner.cfg.dir, .live = true };
    }

    /// The shown run's jobs, if there is a run.
    pub fn jobs(s: *const Sim) ?*const run_entity.Jobs {
        return if (s.run) |*r| &r.jobs else null;
    }

    /// Job counts `(done, failed, running, cancelled)` of the shown run.
    pub fn counts(s: *const Sim) [4]u32 {
        var n: [4]u32 = @splat(0);
        const j = s.jobs() orelse return n;
        for (j.state.items) |st| switch (st) {
            .done => n[0] += 1,
            .failed => n[1] += 1,
            .running => n[2] += 1,
            .cancelled => n[3] += 1,
            .pending, .queued => {},
        };
        assert(n[0] + n[1] + n[2] + n[3] <= j.len());
        return n;
    }

    /// The status line: progress while running, a summary after
    /// (`simulate: 3/6 done, 1 failed, 2 running`), "" with no run.
    pub fn summary(s: *const Sim, buf: []u8) []const u8 {
        const j = s.jobs() orelse return "";
        const n = s.counts();
        var w = std.Io.Writer.fixed(buf);
        w.print("simulate: {d}/{d} done, {d} failed, {d} running", .{
            n[0], j.len(), n[1], n[2],
        }) catch return w.buffered();
        if (n[3] > 0) w.print(", {d} cancelled", .{n[3]}) catch return w.buffered();
        assert(w.buffered().len <= buf.len);
        return w.buffered();
    }
};
