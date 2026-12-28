//! What the Results pane keeps beyond the run: the header sort, the filter text, a loaded earlier
//! run and the earlier runs' list, and the log tail of the selected job. `results_cmd.zig` writes
//! it, `presenter/editor/results.zig` reads it. Owned by `gpa` (`deinit`); a loaded run is
//! read-only: its table replaces the live run's in the pane until the next Simulate.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const run_entity = @import("../../entity/run/run.zig");

const Jobs = run_entity.Jobs;
const Results = run_entity.Results;

/// Earlier runs listed at most, and runs that go on without the window.
pub const HISTORY_MAX = 8;
pub const RUNS_MAX = 16;
/// Non-blank lines of a log file shown.
pub const LOG_LINES = 12;
/// Bytes read from the end of each log file.
pub const LOG_BYTES = 8 * 1024;

/// A results file's tables, or the refusal text (`results_file.read`).
pub const read = run_entity.results_file.read;

/// What the table is ordered by: a column of the header.
pub const Column = union(enum(u8)) {
    job,
    key,
    state,
    /// An output's value column.
    output: u16,
    /// A spec's verdict column (fail, unknown, pass).
    spec: u16,
};

/// The log file tabs (`results.log.<word>`).
pub const Tab = enum(u8) {
    output,
    deck,
    decklog,
    netlist,

    /// The tab's label.
    pub fn label(t: Tab) []const u8 {
        return switch (t) {
            .output => "output",
            .deck => "SpiceRack script",
            .decklog => "deck.log",
            .netlist => "netlist.cir",
        };
    }
};

/// One earlier saved run: its directory and the line the panel shows.
pub const Entry = struct { dir: []const u8, label: []const u8 };

/// A run that went on without the window (`sim_keep.zig`): its directory, what takes it up again
/// (its bench and the words of `sim.simulate`), whether its keeper lives, and the line shown.
pub const Kept = struct {
    dir: []const u8,
    bench: []const u8,
    select: []const u8,
    alive: bool,
    label: []const u8,
    /// A Python script (`run/kept_script.zig`): `bench` is its file.
    script: bool = false,
};

/// A script whose end this window shows: its directory (`gpa`), and its keeper when it is a child
/// of this process.
pub const Watch = struct { dir: []u8, pid: ?i32 };

/// A saved run read back: its tables and where its job directories are.
pub const Loaded = struct { dir: []const u8, jobs: Jobs, results: Results };

/// The pane's tables: the live run's, or the loaded earlier one's.
pub const Tables = struct {
    jobs: *const Jobs,
    results: *const Results,
    dir: []const u8,
    live: bool,
};

/// The pane's own state.
pub const State = struct {
    sort: Column = .job,
    /// Largest first.
    desc: bool = false,
    /// Only failed jobs (state failed or a spec that failed).
    failed_only: bool = false,
    /// The filter field's text: every word must be in a row's text.
    filter: std.ArrayList(u8) = .empty,
    tab: Tab = .output,
    /// The log tail of job `log_job` for tab `tab`: the lines, one per `\n`; `log_fail` marks
    /// the lines from this byte on as the simulator's error stream.
    log: std.ArrayList(u8) = .empty,
    log_job: ?u32 = null,
    log_fail: u32 = 0,
    /// Earlier runs of the bench, newest first, and the one loaded (an index into it).
    history: std.ArrayList(Entry) = .empty,
    arena: std.heap.ArenaAllocator.State = .{},
    loaded: ?Loaded = null,
    loaded_ix: u32 = 0,
    /// The runs that go on without the window, when they were last looked for (null: never), and
    /// the one picked, which waits for its bench to open.
    runs: std.ArrayList(Kept) = .empty,
    runs_arena: std.heap.ArenaAllocator.State = .{},
    looked_ms: ?u64 = null,
    wanted: ?Kept = null,
    watched: std.ArrayList(Watch) = .empty,
    wanted_arena: std.heap.ArenaAllocator.State = .{},

    /// Whether one of `runs` still runs.
    pub fn goesOn(s: *const State) bool {
        for (s.runs.items) |r| if (r.alive) return true;
        return false;
    }

    /// Frees everything.
    pub fn deinit(s: *State, gpa: Allocator) void {
        s.dropLoaded(gpa);
        s.filter.deinit(gpa);
        s.log.deinit(gpa);
        s.history.deinit(gpa);
        s.runs.deinit(gpa);
        for (s.watched.items) |w| gpa.free(w.dir);
        s.watched.deinit(gpa);
        s.runs_arena.promote(gpa).deinit();
        s.wanted_arena.promote(gpa).deinit();
        s.arena.promote(gpa).deinit();
        s.* = undefined;
    }

    /// Frees the loaded earlier run, if any.
    pub fn dropLoaded(s: *State, gpa: Allocator) void {
        const l = &(s.loaded orelse return);
        l.jobs.deinit(gpa);
        l.results.deinit(gpa);
        gpa.free(l.dir);
        s.loaded = null;
        assert(s.loaded == null);
    }
};

/// The sort order of column `c` seen from the header node `results.head.<word>`: `job`,
/// `key`, `state`, `o<k>` or `s<k>`; null for another word.
pub fn columnOf(word: []const u8) ?Column {
    if (std.mem.eql(u8, word, "job")) return .job;
    if (std.mem.eql(u8, word, "key")) return .key;
    if (std.mem.eql(u8, word, "state")) return .state;
    if (word.len < 2) return null;
    const n = std.fmt.parseInt(u16, word[1..], 10) catch return null;
    return switch (word[0]) {
        'o' => .{ .output = n },
        's' => .{ .spec = n },
        else => null,
    };
}

test "header words name their column" {
    const t = std.testing;
    try t.expectEqual(Column.state, columnOf("state").?);
    try t.expectEqual(@as(u16, 3), columnOf("o3").?.output);
    try t.expectEqual(@as(u16, 0), columnOf("s0").?.spec);
    try t.expect(columnOf("x1") == null);
    try t.expect(columnOf("o") == null);
}
