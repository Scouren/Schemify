//! What the Results pane keeps beyond the run: the header sort, the filter text, a loaded earlier
//! run and the earlier runs' list, and the log tail of the selected job. `results_cmd.zig` writes
//! it, `presenter/editor/results.zig` reads it. Owned by `gpa` (`deinit`); a loaded run is
//! read-only: its table replaces the live run's in the pane until the next Simulate.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const run_entity = @import("../../entity/run/run.zig");
const wave = @import("../../entity/wave/wave.zig");

const Jobs = run_entity.Jobs;
const Results = run_entity.Results;

/// Earlier runs listed at most, and runs that go on without the window.
pub const HISTORY_MAX = 8;
pub const RUNS_MAX = 16;
/// Lines of a log file shown, and bytes read of it.
pub const LOG_LINES = 2000;
pub const LOG_BYTES = 1 << 20;

/// A results file's tables, or the refusal text (`results_file.read`).
pub const read = run_entity.results_file.read;

/// What tells the jobs apart.
pub const Key = enum(u8) { config, corner, sample, vars };

/// What the table is ordered by: a column of the header.
pub const Column = union(enum(u8)) {
    job,
    key: Key,
    state,
    /// An output's value column.
    output: u16,
    /// A spec's verdict column (fail, unknown, pass).
    spec: u16,
};

/// What the pane shows of the job picked (`results.log.<word>`): its waves or one of its files.
pub const Tab = enum(u8) {
    waves,
    output,
    deck,
    decklog,
    netlist,

    /// The tab's label.
    pub fn label(t: Tab) []const u8 {
        return switch (t) {
            .waves => "Waves",
            .output => "Output",
            .deck => "SpiceRack script",
            .decklog => "Script log",
            .netlist => "Netlist",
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

/// What job `j` of `t` has for `key` (its corner, its sample's number, its `name=value`s, each var
/// once and as the number it came to), in `a`; null for the bench's own.
// tidy: allow-fn(allocation-in-loop) a handful of vars, joined in the frame's arena
pub fn keyText(a: Allocator, t: Tables, j: u32, key: Key) Allocator.Error!?[]const u8 {
    const jobs = t.jobs;
    switch (key) {
        .config => return jobs.configOf(j),
        .corner => return jobs.cornerOf(j),
        .sample => {
            const n = jobs.sample.items[j];
            if (n == run_entity.limits.NO_SAMPLE) return null;
            return try std.fmt.allocPrint(a, "{d:>4}", .{n}); // so that they sort as numbers
        },
        .vars => {},
    }
    const from, const to = jobs.assignRange(j);
    if (from == to) return null;
    var out: std.ArrayList(u8) = .empty;
    for (from..to) |k| {
        const x = jobs.assignment(@intCast(k));
        const later = for (k + 1..to) |i| {
            if (std.mem.eql(u8, jobs.assignment(@intCast(i)).name, x.name)) break true;
        } else false;
        if (later) continue; // the last one counts
        var buf: [wave.si_max]u8 = undefined;
        const v = for (t.results.vars, 0..) |n, i| {
            if (std.mem.eql(u8, n, x.name)) break t.results.varValue(j, @intCast(i));
        } else null;
        const text = if (v) |y| wave.formatSi(&buf, y, 4) else x.value;
        try out.print(a, "{s}{s}={s}", .{ if (out.items.len > 0) " " else "", x.name, text });
    }
    return out.items;
}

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
    /// The log of job `log_job` for tab `tab`: the lines, one per `\n`; `log_fail` marks the
    /// lines from this byte on as the simulator's error stream.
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
/// a `Key`, `state`, `o<k>` or `s<k>`; null for another word.
pub fn columnOf(word: []const u8) ?Column {
    if (std.mem.eql(u8, word, "job")) return .job;
    if (std.meta.stringToEnum(Key, word)) |k| return .{ .key = k };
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
    try t.expectEqual(Key.corner, columnOf("corner").?.key);
    try t.expectEqual(@as(u16, 3), columnOf("o3").?.output);
    try t.expectEqual(@as(u16, 0), columnOf("s0").?.spec);
    try t.expect(columnOf("x1") == null);
    try t.expect(columnOf("o") == null);
}
