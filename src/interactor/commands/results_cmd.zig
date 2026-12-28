//! The Results pane's own commands: `results.sort` orders the table by a header column (again:
//! reversed), `results.filter` takes the field's text or toggles failed-only, `results.history`
//! lists the earlier saved runs of the bench (`.schemify/runs/<hex>/` with a matching `bench`
//! sidecar) and `results.hist.<i>` loads one, `results.log.<word>` picks the log file shown for the
//! selected job. Disk reads happen here, never in the frame path: a log tail is read when a job is
//! picked, a tab chosen, a run loaded or finished. ponytail: no `results.log.open` text tab, no
//! Monte Carlo yield row; the history list is built from the bench name of this session's run.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const platform = @import("../platform/platform.zig");
const run_entity = @import("../../entity/run/run.zig");
const op_save = @import("../run/run.zig").op_save;
const ed = @import("editor.zig");
const node_id = @import("node_id.zig");
const waves = @import("waves.zig");
const sim_keep = @import("sim_keep.zig");
const rs = @import("results_state.zig");

const Editor = ed.Editor;
const Cmd = commands.Cmd;
const L = run_entity.limits;
const fs = platform.fs;

/// The four commands (`net` family arms of `arms.run`).
pub fn run(e: *Editor, cmd: Cmd, arg: []const u8, node: []const u8) Allocator.Error!bool {
    assert(e.active() != null);
    switch (cmd) {
        .results_sort => try sort(e, node),
        .results_filter => try filter(e, arg, node),
        .results_history => try history(e, node),
        .results_log => try log(e, node),
        .waves_clear => try clearWaves(e),
        else => unreachable,
    }
    return true;
}

fn changed(e: *Editor) void {
    e.sim.epoch +%= 1;
    e.flags.ui_stale = true;
}

/// `results.head.<col>`: sorts by the column; the same column again reverses.
fn sort(e: *Editor, node: []const u8) Allocator.Error!void {
    const col_word = node_id.afterLast(node, '.');
    const col = rs.columnOf(col_word) orelse return e.say("results.sort: no such column");
    const rv = &e.sim.rv;
    if (std.meta.eql(col, rv.sort)) rv.desc = !rv.desc else {
        rv.sort = col;
        rv.desc = false;
    }
    changed(e);
    const t = e.sim.view();
    const outs = if (t) |x| x.results.outputs else &.{};
    const word = switch (col) {
        .output => |k| if (k < outs.len) outs[k] else "value",
        else => node_id.afterLast(node, '.'),
    };
    try e.sayf("results sorted by {s}{s}", .{ word, if (rv.desc) " (reversed)" else "" });
}

/// `results.filter`: the field's text (every word must be in a row), or the failed-only button.
fn filter(e: *Editor, arg: []const u8, node: []const u8) Allocator.Error!void {
    const rv = &e.sim.rv;
    if (std.mem.endsWith(u8, node, ".failed")) {
        rv.failed_only = !rv.failed_only;
        try e.sayf("results: {s}", .{if (rv.failed_only) "failed jobs only" else "every job"});
    } else {
        rv.filter.clearRetainingCapacity();
        try rv.filter.appendSlice(e.gpa, std.mem.trim(u8, arg, " \t\r\n"));
    }
    changed(e);
}

/// `results.log.<word>`: the log file tab of the selected job.
fn log(e: *Editor, node: []const u8) Allocator.Error!void {
    const word = node_id.afterLast(node, '.');
    const tab = std.meta.stringToEnum(rs.Tab, word) orelse
        return e.sayf("results.log: `{s}` is not a log tab", .{word});
    e.sim.rv.tab = tab;
    try readLog(e);
    changed(e);
}

/// `results.history` lists the earlier runs; `results.hist.<i>` loads one; `results.hist.now`
/// goes back to this session's run.
fn history(e: *Editor, node: []const u8) Allocator.Error!void {
    const s = &e.sim;
    const word = node_id.afterLast(node, '.');
    for ([_][]const u8{ "results.hist.kept.", "results.hist.stop." }, 0..) |head, k| {
        if (!std.mem.startsWith(u8, node, head)) continue;
        const i = std.fmt.parseInt(usize, word, 10) catch return;
        return if (k == 0) sim_keep.pick(e, i) else sim_keep.stop(e, i);
    }
    if (std.mem.eql(u8, word, "now")) {
        if (s.ctx) |c| s.rv.dropLoaded(c.gpa);
        s.selected = 0;
    } else if (std.fmt.parseInt(u32, word, 10)) |i| {
        if (i >= s.rv.history.items.len) return e.say("results.history: no such run");
        if (!try load(e, i)) return;
    } else |_| {
        try refreshHistory(e);
        try sim_keep.refresh(e);
        return e.sayf("results: {d} earlier run(s) of {s}", .{ s.rv.history.items.len, s.name });
    }
    try readLog(e);
    changed(e);
}

/// Lists the earlier saved runs of the bench (newest first, at most `HISTORY_MAX`, not the
/// shown run's own directory). Empty before the first Simulate of the session.
pub fn refreshHistory(e: *Editor) Allocator.Error!void {
    const s = &e.sim;
    const ctx = s.ctx orelse return;
    const rv = &s.rv;
    assert(rv.history.items.len <= rs.HISTORY_MAX);
    rv.history.clearRetainingCapacity();
    var keep = rv.arena.promote(ctx.gpa);
    _ = keep.reset(.retain_capacity);
    defer rv.arena = keep.state;
    if (s.name.len == 0) return;
    var scratch: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const runs = try std.fmt.allocPrint(a, "{s}/.schemify/runs", .{e.session.root});
    const Found = struct { dir: []const u8, time: u64 };
    var found: std.ArrayList(Found) = .empty;
    const own = if (s.run) |*r| r.runner.cfg.dir else "";
    for (try fs.children(ctx.io, a, runs)) |name| {
        const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ runs, name });
        const res = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, L.RESULTS });
        const time = fs.mtimeUnixS(ctx.io, res) orelse continue; // running, or not read yet
        if (std.mem.eql(u8, dir, own)) continue;
        const side = try std.fmt.allocPrint(a, "{s}/bench", .{dir});
        const bench = switch (try fs.read(ctx.io, a, side)) {
            .ok => |b| std.mem.trim(u8, b, " \t\r\n"),
            .err => continue,
        };
        if (std.mem.eql(u8, bench, s.name)) try found.append(a, .{ .dir = dir, .time = time });
    }
    std.mem.sort(Found, found.items, {}, struct {
        fn newer(_: void, x: Found, y: Found) bool {
            return x.time > y.time;
        }
    }.newer);
    const ka = keep.allocator();
    for (found.items[0..@min(found.items.len, rs.HISTORY_MAX)]) |f| {
        const hex = std.fs.path.basename(f.dir);
        const when = try stamp(a, f.time);
        const staged = if (std.mem.endsWith(u8, hex, L.STAGED_DIR)) " (staged edits)" else "";
        const what = .{ hex[0..@min(hex.len, 8)], when, staged };
        const label = try std.fmt.allocPrint(ka, "{s} {s}{s}", what);
        try rv.history.append(ctx.gpa, .{ .dir = try ka.dupe(u8, f.dir), .label = label });
    }
}

/// `YYYY-MM-DD HH:MM` (UTC) of Unix seconds `t`, in `a`.
fn stamp(a: Allocator, t: u64) Allocator.Error![]const u8 {
    const secs: std.time.epoch.EpochSeconds = .{ .secs = t };
    const day = secs.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = secs.getDaySeconds();
    const y = day.year;
    const mo = md.month.numeric();
    const d = md.day_index + 1;
    const h = ds.getHoursIntoDay();
    const mi = ds.getMinutesIntoHour();
    return std.fmt.allocPrint(a, "{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ y, mo, d, h, mi });
}

/// Reads history run `i`'s results file into the pane (true), or says why not (false).
fn load(e: *Editor, i: u32) Allocator.Error!bool {
    const s = &e.sim;
    const ctx = s.ctx orelse return false;
    assert(i < s.rv.history.items.len);
    const dir = s.rv.history.items[i].dir;
    var scratch: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, L.RESULTS });
    const bytes = switch (try fs.read(ctx.io, a, path)) {
        .ok => |b| b,
        .err => |m| {
            try e.sayf("results.history: {s}", .{m});
            return false;
        },
    };
    const got = switch (try rs.read(ctx.gpa, a, bytes)) {
        .ok => |x| x,
        .err => |m| {
            try e.sayf("results.history: {s}: {s}", .{ path, m });
            return false;
        },
    };
    s.rv.dropLoaded(ctx.gpa);
    s.rv.loaded = .{ .dir = try ctx.gpa.dupe(u8, dir), .jobs = got.jobs, .results = got.results };
    s.rv.loaded_ix = i;
    s.selected = 0;
    waves.clear(s, ctx.gpa);
    try e.sayf("results: loaded run {s}", .{s.rv.history.items[i].label});
    return true;
}

/// `waves.clear`: closes the waves dock, unloading the raw file it showed.
fn clearWaves(e: *Editor) Allocator.Error!void {
    if (e.sim.waves_job == null) return e.say("waves.clear: no waves are open");
    if (e.sim.ctx) |ctx| waves.clear(&e.sim, ctx.gpa);
    changed(e);
    try e.say("waves closed");
}

/// Reads the shown tab's log tail of the selected job into `rv.log`.
pub fn readLog(e: *Editor) Allocator.Error!void {
    const s = &e.sim;
    const rv = &s.rv;
    const ctx = s.ctx orelse return;
    rv.log.clearRetainingCapacity();
    rv.log_job = null;
    rv.log_fail = 0;
    const t = s.view() orelse return;
    assert(rv.log.items.len == 0);
    if (s.selected >= t.jobs.len()) return;
    var scratch: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const dir = try std.fmt.allocPrint(a, "{s}/{d}", .{ t.dir, s.selected });
    const out = &rv.log;
    switch (rv.tab) {
        .output => {
            try command(e, a, dir);
            const head = out.items.len;
            try tail(e, a, dir, L.STDOUT);
            // A host sends one log, what the job says and its errors: only a failed job's is red.
            const one = out.items.len == head and t.jobs.state.items[s.selected] != .failed;
            rv.log_fail = if (one) 0 else @intCast(out.items.len);
            try tail(e, a, dir, L.STDERR);
        },
        .deck => try tail(e, a, dir, L.DECK),
        .decklog => try tail(e, a, dir, L.DECK_LOG),
        .netlist => try tail(e, a, dir, L.NETLIST),
    }
    rv.log_job = s.selected;
}

/// `$ <command line>`: the first non-blank line of `command.log`.
fn command(e: *Editor, a: Allocator, dir: []const u8) Allocator.Error!void {
    const ctx = e.sim.ctx.?;
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, L.COMMAND });
    const text = switch (try fs.readTail(ctx.io, a, path, rs.LOG_BYTES)) {
        .ok => |t| t.bytes,
        .err => return,
    };
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    const first = lines.next() orelse return;
    const out = &e.sim.rv.log;
    if (!std.mem.startsWith(u8, first, "$")) try out.appendSlice(ctx.gpa, "$ ");
    try appendClean(ctx.gpa, out, first);
}

/// The last `LOG_LINES` lines of `name` in `dir` that say something, or a note when it is missing.
fn tail(e: *Editor, a: Allocator, dir: []const u8, name: []const u8) Allocator.Error!void {
    const ctx = e.sim.ctx.?;
    const out = &e.sim.rv.log;
    assert(name.len > 0);
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name });
    const got = try fs.readTail(ctx.io, a, path, rs.LOG_BYTES);
    const text = switch (got) {
        .ok => |t| t.bytes,
        .err => {
            const note = "(no such file in this job)\n";
            if (e.sim.rv.tab != .output) try out.appendSlice(ctx.gpa, note);
            return;
        },
    };
    var all: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const blank = std.mem.trim(u8, line, " \t").len == 0;
        if (!blank and !op_save.asked(line)) try all.append(a, line);
    }
    for (all.items[all.items.len -| rs.LOG_LINES..]) |line| try appendClean(ctx.gpa, out, line);
}

/// `line` and a newline, with bytes the bundled font cannot draw as `?` and at most 200 bytes.
fn appendClean(gpa: Allocator, out: *std.ArrayList(u8), line: []const u8) Allocator.Error!void {
    const n = @min(line.len, 200);
    for (line[0..n]) |c| {
        const ok = c >= 0x20 and c < 0x7f;
        try out.append(gpa, if (ok) c else if (c == '\t') ' ' else '?');
    }
    try out.append(gpa, '\n');
}

test "a stamp is a UTC date and time" {
    const s = try stamp(std.testing.allocator, 1_700_000_000);
    defer std.testing.allocator.free(s);
    try std.testing.expectEqualStrings("2023-11-14 22:13", s);
}
