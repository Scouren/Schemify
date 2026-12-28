//! The Results pane as ui records: a bar with the run summary and the Waves, History and (while
//! it runs) Stop buttons; for several jobs the filter field and failed-only toggle; the earlier
//! runs; a header whose buttons sort (`results.head.<col>`), one row per listed job (its pick
//! button, key, state, each output's value and each spec's verdict); the first error messages
//! (each once, with its jobs); the waves dock
//! (`results.dock`, a `graph` node the view draws from the shown plot) and the selected job's run
//! log under a bar of tabs. Rows are the shown run's tables (`Sim.view`: a loaded earlier run, else
//! this session's) read as they are, listed in `results_order`'s order; the frame composes it when
//! `ui_stale` is set, which the run's step and every Results command set.
//!
//! Commands: `results.pick` (`results.row.<j>`), `results.waves`, `results.sort`,
//! `results.filter`, `results.history` (`results.hist.<i>`, `.now`), `results.log.<tab>`,
//! `sim.cancel`. Up to `ROWS_MAX` listed jobs are rows of `results.jobs`, a windowed
//! scroll pane (`gui.ui.WINDOWED`): the view builds the rows on screen.
//! ponytail: no Monte Carlo yield row, no `results.log.open` text tab.
//! Pure: tables in, records out; `a` (the frame's scratch arena) holds the labels.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const wave = @import("../../entity/wave/wave.zig");
const waves = @import("../waves/waves.zig");
const editor = @import("../../interactor/commands/editor.zig");
const rec = @import("records.zig");
const fmt = rec.fmt;
const order = @import("results_order.zig");
const Editor = editor.Editor;

const rs = editor.sim_state.results;

/// A presenter's error: the writer's or the scratch arena's.
pub const Error = Writer.Error || Allocator.Error;
/// Job rows listed at most: the UI's record tables hold 65,534 nodes in all, a job's row is
/// several.
pub const ROWS_MAX = 5_000;
/// Error rows listed at most.
const ERRORS_MAX = 8;

/// Appends `results.pane`.
pub fn contribute(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    const s = &e.sim;
    const start = w.end;
    try rec.panel(w, "results.pane", "dock.bottom", "dock-pane");
    try bar(w, a, e);
    try goneOn(w, a, e);
    const t = s.view() orelse {
        try rec.node(w, "results.list", "scroll", "results.pane");
        try rec.attr(w, "style", "bottom-list");
        if (s.note.len > 0) {
            try rec.label(w, "results.note", "results.list", s.note, "results-fail");
        }
        return plots(w, a, e);
    };
    // One job is neither filtered nor sorted, and with nothing measured has no row to read.
    const many = t.jobs.len() > 1;
    if (many) try tools(w, e);
    try history(w, a, e);
    try rec.node(w, "results.list", "scroll", "results.pane");
    try rec.attr(w, "style", "bottom-list");
    if (s.running and s.progress.items.len > 0) {
        try rec.label(w, "results.progress", "results.list", s.progress.items, "results-code");
    }
    try plots(w, a, e);
    if (many or t.results.outputs.len > 0) try jobRows(w, a, e, t);
    try errors(w, a, t.results);
    try logView(w, a, e);
    assert(w.end > start);
}

/// The table of jobs: its header, the optimizer's best, a row for each job listed.
fn jobRows(w: *Writer, a: Allocator, e: *const Editor, t: rs.Tables) Error!void {
    const s = &e.sim;
    try header(w, a, t, &s.rv);
    const listed = try order.order(a, t, &s.rv);
    if (t.live) try bestRow(w, a, e, t);
    try rec.node(w, "results.jobs", "scroll", "results.list");
    try rec.attr(w, "style", "bottom-list");
    const shown = @min(listed.len, ROWS_MAX);
    for (listed[0..shown]) |j| try row(w, a, t, j, j == s.selected);
    if (shown < listed.len or listed.len < t.jobs.len()) {
        const more = try fmt(a, "{d} of {d} job(s) listed", .{ shown, t.jobs.len() });
        try rec.label(w, "results.more", "results.list", more, "results-dim");
    }
}

/// The first `ERRORS_MAX` different messages, each once with the jobs it belongs to.
// tidy: allow-fn(allocation-in-loop) how many jobs share a message depends on the run
fn errors(w: *Writer, a: Allocator, res: anytype) Error!void {
    var said: [ERRORS_MAX]struct { msg: []const u8, jobs: std.ArrayList(u32) = .empty } = undefined;
    var n: usize = 0;
    for (res.error_job.items, res.error_message.items) |j, msg| {
        const at = for (said[0..n], 0..) |s, i| {
            if (std.mem.eql(u8, s.msg, msg)) break i;
        } else n;
        if (at == ERRORS_MAX) continue;
        if (at == n) {
            said[n] = .{ .msg = msg };
            n += 1;
        }
        try said[at].jobs.append(a, j);
    }
    assert(n <= ERRORS_MAX);
    for (said[0..n], 0..) |s, i| {
        const text = try fmt(a, "{s}: {s}", .{ try jobList(a, s.jobs.items), s.msg });
        const id = try fmt(a, "results.err.{d}", .{i});
        try rec.label(w, id, "results.list", text, "check-error");
    }
}

/// Runs of jobs a list names; the rest is counted.
const SPANS_MAX = 6;

/// `job 4`, `jobs 0-2, 7, 9`, and how many more when there are many runs. Sorts `jobs`.
fn jobList(a: Allocator, jobs: []u32) Allocator.Error![]const u8 {
    assert(jobs.len > 0);
    std.mem.sortUnstable(u32, jobs, {}, std.sort.asc(u32));
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, if (jobs[0] == jobs[jobs.len - 1]) "job " else "jobs ");
    var i: usize = 0;
    var spans: usize = 0;
    var more: usize = 0;
    while (i < jobs.len) : (spans += 1) {
        const from = jobs[i];
        var to = from;
        i += 1;
        while (i < jobs.len and jobs[i] <= to + 1) : (i += 1) to = jobs[i];
        if (spans >= SPANS_MAX) {
            more += to - from + 1;
            continue;
        }
        const sep = if (spans > 0) ", " else "";
        try out.print(a, "{s}{d}", .{ sep, from });
        if (to > from) try out.print(a, "{s}{d}", .{ if (to == from + 1) ", " else "-", to });
    }
    if (more > 0) try out.print(a, " and {d} more", .{more});
    assert(spans > 0);
    return out.items;
}

/// The bar: the title and the Waves, History and Cancel buttons.
fn bar(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    try rec.panel(w, "results.bar", "results.pane", "bottom-bar");
    try rec.node(w, "results.title", "label", "results.bar");
    try rec.attr(w, "label", try title(a, e));
    try rec.attr(w, "style", "bottom-title");
    for ([_][3][]const u8{
        .{ "results.waves", "Waves", "results.waves" },
        .{ "results.history", "History", "results.history" },
        .{ "results.cancel", "Stop", "sim.cancel" },
    }, 0..) |b, i| {
        if (i == 2 and !e.sim.running) break;
        try rec.node(w, b[0], "button", "results.bar");
        try rec.attr(w, "label", b[1]);
        try rec.attr(w, "command", b[2]);
    }
}

/// The filter field and the failed-only toggle.
fn tools(w: *Writer, e: *const Editor) Error!void {
    const rv = &e.sim.rv;
    try rec.panel(w, "results.tools", "results.pane", "results-tools");
    try rec.node(w, "results.filter", "text_input", "results.tools");
    try rec.attr(w, "label", "Filter the jobs");
    try rec.attr(w, "input", "results.filter");
    try rec.attr(w, "value", rv.filter.items);
    try rec.attr(w, "style", "results-filter");
    try rec.node(w, "results.filter.failed", "button", "results.tools");
    try rec.attr(w, "label", "Failed only");
    try rec.attr(w, "command", "results.filter");
    try rec.attr(w, "style", if (rv.failed_only) "results-tab-on" else "results-tab");
}

/// The runs that went on without the window: a button that takes each up, and Stop beside one that
/// still runs.
fn goneOn(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    const runs = e.sim.rv.runs.items;
    assert(runs.len <= rs.RUNS_MAX);
    if (runs.len == 0) return;
    try rec.panel(w, "results.kept", "results.pane", "results-tools");
    try rec.node(w, "results.kept.title", "label", "results.kept");
    try rec.attr(w, "label", "Background:");
    try rec.attr(w, "style", "results-dim");
    for (runs, 0..) |r, i| {
        try rec.node(w, try fmt(a, "results.hist.kept.{d}", .{i}), "button", "results.kept");
        try rec.attr(w, "label", r.label);
        try rec.attr(w, "tooltip", "Open its bench, and read its results and logs");
        try rec.attr(w, "command", "results.history");
        try rec.attr(w, "style", "results-tab");
        if (!r.alive) continue;
        try rec.node(w, try fmt(a, "results.hist.stop.{d}", .{i}), "button", "results.kept");
        try rec.attr(w, "label", "Stop");
        try rec.attr(w, "command", "results.history");
        try rec.attr(w, "style", "results-tab");
    }
}

/// The earlier runs of the bench: a button each, and one back to this session's run.
fn history(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    const rv = &e.sim.rv;
    assert(rv.history.items.len <= rs.HISTORY_MAX);
    if (rv.history.items.len == 0 and rv.loaded == null) return;
    try rec.panel(w, "results.hist", "results.pane", "results-tools");
    try rec.node(w, "results.hist.title", "label", "results.hist");
    try rec.attr(w, "label", "Runs:");
    try rec.attr(w, "style", "results-dim");
    try rec.node(w, "results.hist.now", "button", "results.hist");
    try rec.attr(w, "label", "this session");
    try rec.attr(w, "command", "results.history");
    try rec.attr(w, "style", if (rv.loaded == null) "results-tab-on" else "results-tab");
    for (rv.history.items, 0..) |h, i| {
        try rec.node(w, try fmt(a, "results.hist.{d}", .{i}), "button", "results.hist");
        try rec.attr(w, "label", h.label);
        try rec.attr(w, "command", "results.history");
        const on = rv.loaded != null and rv.loaded_ix == i;
        try rec.attr(w, "style", if (on) "results-tab-on" else "results-tab");
    }
}

/// The raw file `results.waves` read: its head line and the dock node, or why it did not
/// read.
fn plots(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    const s = &e.sim;
    assert(s.plots.items.len == 0 or s.waves_job != null);
    const job = s.waves_job orelse return;
    if (s.waves_note.items.len > 0) {
        const text = try fmt(a, "waves: job {d}: {s}", .{ job, s.waves_note.items });
        return rec.label(w, "results.waves.note", "results.list", text, "results-fail");
    }
    if (s.plots.items.len == 0) return;
    const p = &s.plots.items[@min(s.plot, s.plots.items.len - 1)];
    var head: std.ArrayList(u8) = .empty;
    try head.print(a, "waves: job {d}  {s}: {d} points, {d} vectors", .{
        job, p.name, p.n, p.vars.len,
    });
    if (s.shown.items.len > 0) try head.appendSlice(a, "  showing");
    for (s.shown.items) |v| if (v < p.vars.len) try head.print(a, " {s}", .{p.vars[v].name});
    try rec.label(w, "results.waves.head", "results.list", head.items, "results-code");
    try rec.node(w, "results.dock", "graph", "results.list");
    try rec.attr(w, "style", "results-dock");
}

/// `Results: <bench>  simulate: 3/6 done, 1 failed, 2 running`, or the earlier run loaded.
fn title(a: Allocator, e: *const Editor) Allocator.Error![]const u8 {
    const s = &e.sim;
    if (s.run == null and s.rv.loaded == null) {
        return "Results: nothing simulated yet (S simulates the open bench)";
    }
    if (s.rv.loaded != null) {
        const hist = s.rv.history.items;
        const label = if (s.rv.loaded_ix < hist.len) hist[s.rv.loaded_ix].label else "";
        return fmt(a, "Results: {s}  earlier run {s}", .{ s.name, label });
    }
    const buf = try a.alloc(u8, 160);
    return fmt(a, "Results: {s}  {s}", .{ s.name, s.summary(buf) });
}

/// The header: job, key, state, one sort button per output and per spec; the sorted one
/// carries `^` (ascending) or `v`.
fn header(w: *Writer, a: Allocator, t: rs.Tables, rv: *const rs.State) Error!void {
    const res = t.results;
    assert(t.jobs.len() <= 1 << 20);
    try rec.panel(w, "results.head", "results.list", "results-row");
    try sorter(w, a, .{ "results.head.job", "job", "results-key" }, rv, .job);
    const key_cols = "config corner sample vars";
    try sorter(w, a, .{ "results.head.key", key_cols, "results-wide" }, rv, .key);
    try sorter(w, a, .{ "results.head.state", "state", "results-cell" }, rv, .state);
    for (res.outputs, 0..) |name, o| {
        const id = try fmt(a, "results.head.o{d}", .{o});
        try sorter(w, a, .{ id, name, "results-cell" }, rv, .{ .output = @intCast(o) });
    }
    for (res.specs, 0..) |out, k| {
        const text = try fmt(a, "spec {s}", .{res.outputs[out]});
        const id = try fmt(a, "results.head.s{d}", .{k});
        try sorter(w, a, .{ id, text, "results-cell" }, rv, .{ .spec = @intCast(k) });
    }
}

/// One header button `{ id, label, style }`, its label marked when it is the sort column.
fn sorter(w: *Writer, a: Allocator, b: [3][]const u8, rv: *const rs.State, c: rs.Column) !void {
    assert(b[0].len > 0);
    try rec.node(w, b[0], "button", "results.head");
    const mark = if (!std.meta.eql(rv.sort, c)) "" else if (rv.desc) " v" else " ^";
    try rec.attr(w, "label", try fmt(a, "{s}{s}", .{ b[1][0..@min(b[1].len, 80)], mark }));
    try rec.attr(w, "command", "results.sort");
    try rec.attr(w, "style", b[2]);
}

/// Job `j`'s row.
fn row(w: *Writer, a: Allocator, t: rs.Tables, j: u32, sel: bool) Error!void {
    assert(j < t.jobs.len());
    const rid = try fmt(a, "results.r.{d}", .{j});
    try rec.panel(w, rid, "results.jobs", "results-row");
    try rec.node(w, try fmt(a, "results.row.{d}", .{j}), "button", rid);
    try rec.attr(w, "label", try fmt(a, "{d}", .{j}));
    try rec.attr(w, "command", "results.pick");
    try rec.attr(w, "style", if (sel) "results-pick-sel" else "results-pick");
    var key: std.ArrayList(u8) = .empty;
    try t.jobs.writeKey(a, j, &key);
    try rec.label(w, try fmt(a, "{s}.key", .{rid}), rid, key.items, "results-wide");
    try jobCells(w, a, t, j, rid);
}

/// The optimizer's best point: its first job's cells, the varied values in the key cell; its pick
/// button selects that job. Nothing without an optimizer or before a candidate was told.
fn bestRow(w: *Writer, a: Allocator, e: *const Editor, t: rs.Tables) Error!void {
    const buf = try a.alloc(u8, 512);
    const b = editor.sim_optimize.best(&e.sim, buf) orelse return;
    assert(b.job < t.jobs.len());
    const rid = "results.best";
    try rec.panel(w, rid, "results.list", "results-row");
    try rec.node(w, try fmt(a, "results.best.{d}", .{b.job}), "button", rid);
    try rec.attr(w, "label", "best");
    try rec.attr(w, "command", "results.pick");
    try rec.attr(w, "style", "results-pick");
    try rec.label(w, "results.best.key", rid, b.key, "results-yield");
    try jobCells(w, a, t, b.job, rid);
}

/// Job `j`'s state, each output's value and each spec's verdict, in row `rid`.
fn jobCells(w: *Writer, a: Allocator, t: rs.Tables, j: u32, rid: []const u8) Error!void {
    assert(j < t.jobs.len());
    const st = t.jobs.state.items[j];
    const st_style = switch (st) {
        .done => "results-cell",
        .failed => "results-fail",
        else => "results-dim",
    };
    try rec.label(w, try fmt(a, "{s}.state", .{rid}), rid, st.asStr(), st_style);
    const res = t.results;
    for (0..res.outputs.len) |o| {
        var buf: [wave.si_max]u8 = undefined;
        const text = if (res.valueOf(j, @intCast(o))) |x| wave.formatSi(&buf, x, 4) else "-";
        try rec.label(w, try fmt(a, "{s}.o{d}", .{ rid, o }), rid, text, "results-cell");
    }
    for (0..res.specs.len) |k| {
        const text, const style = switch (res.passOf(j, @intCast(k))) {
            .pass => .{ "pass", "results-pass" },
            .fail => .{ "fail", "results-fail" },
            .unknown => .{ "-", "results-dim" },
        };
        try rec.label(w, try fmt(a, "{s}.s{d}", .{ rid, k }), rid, text, style);
    }
}

/// The selected job's log: a bar of tabs, then the tail's lines (the simulator's error
/// stream in the failure style).
fn logView(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    const rv = &e.sim.rv;
    assert(rv.log_fail <= rv.log.items.len);
    try rec.panel(w, "results.logbar", "results.list", "results-row");
    const head = try fmt(a, "job {d} log:", .{e.sim.selected});
    try rec.label(w, "results.logbar.title", "results.logbar", head, "results-dim");
    for (std.enums.values(rs.Tab)) |tab| {
        const id = try fmt(a, "results.log.{s}", .{@tagName(tab)});
        try rec.node(w, id, "button", "results.logbar");
        try rec.attr(w, "label", tab.label());
        try rec.attr(w, "command", "results.log");
        try rec.attr(w, "style", if (rv.tab == tab) "results-tab-on" else "results-tab");
    }
    if (rv.log_job == null) return;
    var at: usize = 0;
    var n: usize = 0;
    while (at < rv.log.items.len and n < rs.LOG_LINES * 3) : (n += 1) {
        const end = std.mem.indexOfScalarPos(u8, rv.log.items, at, '\n') orelse rv.log.items.len;
        const style = if (isErr(rv, at)) "results-logerr" else "results-code";
        const id = try fmt(a, "results.logline.{d}", .{n});
        try rec.label(w, id, "results.list", rv.log.items[at..end], style);
        at = end + 1;
    }
}

/// Whether the byte at `at` is in the error stream's lines of the output tab.
fn isErr(rv: *const rs.State, at: usize) bool {
    return rv.tab == .output and rv.log_fail > 0 and at >= rv.log_fail;
}

const RAW = "Title: t\nDate: d\nPlotname: Transient Analysis\nFlags: real\n" ++
    "No. Variables: 3\nNo. Points: 2\nVariables:\n\t0\ttime\ttime\n" ++
    "\t1\tv(a)\tvoltage\n\t2\tv(b)\tvoltage\nValues:\n 0\t0.0\n\t0.0\n\t1.0\n" ++
    " 1\t1.0e-3\n\t0.5\n\t2.0\n";

const T = struct {
    const t = std.testing;
    const doc = @import("../../entity/doc/doc.zig");
    const format = @import("../../entity/format/format.zig");
    const session = @import("../../entity/session/session.zig");

    fn editorOf(diags: *std.ArrayList(format.Diagnostic)) !Editor {
        const p = try doc.project.Project.init(t.allocator, null, null, 7, diags);
        return .init(t.allocator, p, try session.Session.init(t.allocator, "/p", &.{"/p"}));
    }
};

fn pane(e: *const Editor, arena: *std.heap.ArenaAllocator, buf: []u8) ![]const u8 {
    var w: Writer = .fixed(buf);
    try contribute(&w, arena.allocator(), e);
    return w.buffered();
}

test "the shown plot is a dock node under a head line naming its job and vectors" {
    const t = std.testing;
    var diags: std.ArrayList(T.format.Diagnostic) = .empty;
    defer diags.deinit(t.allocator);
    var e = try T.editorOf(&diags);
    defer e.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var diag: wave.Diag = .init(arena.allocator());
    e.sim.plots = try wave.parseRaw(t.allocator, RAW, &diag);
    defer wave.freePlots(t.allocator, &e.sim.plots); // the sim owner has no I/O lent here
    e.sim.waves_job = 3;
    var buf: [1 << 14]u8 = undefined;
    const out = try pane(&e, &arena, &buf);
    const head = "waves: job 3  Transient Analysis: 2 points, 3 vectors";
    try t.expect(std.mem.indexOf(u8, out, head) != null);
    try t.expect(std.mem.indexOf(u8, out, "node results.dock graph\n") != null);
    try t.expect(std.mem.indexOf(u8, out, "results.waves.1.r") == null); // no text chart rows
}

test "the traces waves.show named are listed in the head" {
    const t = std.testing;
    var diags: std.ArrayList(T.format.Diagnostic) = .empty;
    defer diags.deinit(t.allocator);
    var e = try T.editorOf(&diags);
    defer e.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var diag: wave.Diag = .init(arena.allocator());
    e.sim.plots = try wave.parseRaw(t.allocator, RAW, &diag);
    defer wave.freePlots(t.allocator, &e.sim.plots);
    defer e.sim.shown.deinit(t.allocator);
    e.sim.waves_job = 0;
    try e.sim.shown.append(t.allocator, 2);
    var buf: [1 << 14]u8 = undefined;
    const out = try pane(&e, &arena, &buf);
    try t.expect(std.mem.indexOf(u8, out, "showing v(b)") != null);
    try t.expect(std.mem.indexOf(u8, out, "showing v(b) v(a)") == null);
}

test "with nothing simulated the pane says so and lists no rows" {
    const t = std.testing;
    var diags: std.ArrayList(T.format.Diagnostic) = .empty;
    defer diags.deinit(t.allocator);
    var e = try T.editorOf(&diags);
    defer e.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var buf: [2048]u8 = undefined;
    const out = try pane(&e, &arena, &buf);
    try t.expect(std.mem.indexOf(u8, out, "nothing simulated yet") != null);
    try t.expect(std.mem.indexOf(u8, out, "results.row.") == null);
    try t.expect(std.mem.indexOf(u8, out, "command \"sim.cancel\"") == null); // nothing to stop
}

const RESULTS = "schemify 1 results\n" ++
    "  design 5d831cdb18bf264157494273abea3b87b7c81c49bd20d5068478ea49c03d6920\n\n" ++
    "output tau\noutput v1m\n\nspec v1m\n\nvar R\n\n" ++
    "job 0 done\n  corner ff\n  value tau 5e-4\n  value v1m 0.9\n  pass v1m pass\n\n" ++
    "job 1 failed\n  corner ff\n  pass v1m fail\n\n" ++
    "job 2 done\n  corner tt\n  value tau 1e-3\n  value v1m 0.2\n  pass v1m fail\n\n" ++
    "job 3 done\n  corner tt\n  value tau 2e-4\n  value v1m 0.5\n  pass v1m pass\n";

/// A run read from `RESULTS` as the pane's loaded run.
fn loaded(e: *Editor) !void {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const got = switch (try rs.read(std.testing.allocator, scratch.allocator(), RESULTS)) {
        .ok => |x| x,
        .err => |m| {
            std.debug.print("{s}\n", .{m});
            return error.BadFixture;
        },
    };
    e.sim.rv.loaded = .{
        .dir = try std.testing.allocator.dupe(u8, "/p/.schemify/runs/aa"),
        .jobs = got.jobs,
        .results = got.results,
    };
}

fn inOrder(out: []const u8, jobs: []const u8) !bool {
    var at: usize = 0;
    for (jobs) |j| {
        var pat: [24]u8 = undefined;
        const p = try std.fmt.bufPrint(&pat, "node results.row.{c} ", .{j});
        const k = std.mem.indexOfPos(u8, out, at, p) orelse return false;
        at = k + 1;
    }
    return true;
}

test "the table sorts by a column and again reversed, filters by text and failures" {
    const t = std.testing;
    var diags: std.ArrayList(T.format.Diagnostic) = .empty;
    defer diags.deinit(t.allocator);
    var e = try T.editorOf(&diags);
    defer e.deinit();
    try loaded(&e);
    defer e.sim.rv.dropLoaded(t.allocator);
    defer e.sim.rv.filter.deinit(t.allocator);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var buf: [1 << 15]u8 = undefined;
    try t.expect(try inOrder(try pane(&e, &arena, &buf), "0123"));
    e.sim.rv.sort = .{ .output = 0 }; // tau ascending: 3 (2e-4), 0, 2, and 1 has none: last
    try t.expect(try inOrder(try pane(&e, &arena, &buf), "3021"));
    e.sim.rv.desc = true;
    try t.expect(try inOrder(try pane(&e, &arena, &buf), "1203"));
    e.sim.rv.sort = .state; // done < failed, ties by job
    e.sim.rv.desc = false;
    try t.expect(try inOrder(try pane(&e, &arena, &buf), "0231"));
    e.sim.rv.sort = .job;
    e.sim.rv.failed_only = true; // job 1 failed, job 2 misses its spec
    const out = try pane(&e, &arena, &buf);
    try t.expect(try inOrder(out, "12"));
    try t.expect(std.mem.indexOf(u8, out, "node results.row.0 ") == null);
    e.sim.rv.failed_only = false;
    try e.sim.rv.filter.appendSlice(t.allocator, "TT PASS");
    const tt = try pane(&e, &arena, &buf);
    try t.expect(try inOrder(tt, "3"));
    try t.expect(std.mem.indexOf(u8, tt, "node results.row.2 ") == null);
}

test "jobs that failed for one reason are one line, in the theme's error colour" {
    const t = std.testing;
    var diags: std.ArrayList(T.format.Diagnostic) = .empty;
    defer diags.deinit(t.allocator);
    var e = try T.editorOf(&diags);
    defer e.deinit();
    try loaded(&e);
    defer e.sim.rv.dropLoaded(t.allocator);
    const got = &e.sim.rv.loaded.?;
    // As they end: not in order. Job 1 has two messages, and one of them twice.
    const why = "x.va:7: 'gmm' was not found";
    for ([_]struct { u32, []const u8 }{
        .{ 3, why }, .{ 1, "no raw file" }, .{ 0, why }, .{ 2, why }, .{ 1, why }, .{ 1, why },
    }) |f| try got.results.addError(t.allocator, f[0], std.math.maxInt(u16), f[1]);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var buf: [1 << 15]u8 = undefined;
    const out = try pane(&e, &arena, &buf);
    try t.expectEqual(1, std.mem.count(u8, out, why));
    try t.expect(std.mem.indexOf(u8, out, "\"jobs 0-3: " ++ why ++ "\"") != null);
    try t.expect(std.mem.indexOf(u8, out, "\"job 1: no raw file\"") != null);
    const line = "node results.err.0 label\n  parent results.list\n";
    const at = std.mem.indexOf(u8, out, line) orelse return error.NoLine;
    const end = std.mem.indexOfPos(u8, out, at + line.len, "node ") orelse out.len;
    try t.expect(std.mem.indexOf(u8, out[at..end], "style \"check-error\"\n") != null);
}

test "a list of jobs: runs, alone, and no longer than a line" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { []const u32, []const u8 }{
        .{ &.{4}, "job 4" },
        .{ &.{ 4, 4 }, "job 4" },
        .{ &.{ 2, 1 }, "jobs 1, 2" },
        .{ &.{ 9, 0, 2, 1, 7 }, "jobs 0-2, 7, 9" },
        .{ &.{ 0, 2, 4, 6, 8, 10, 12, 14 }, "jobs 0, 2, 4, 6, 8, 10 and 2 more" },
        .{ &.{ 0, 2, 4, 6, 8, 10, 11, 12, 14 }, "jobs 0, 2, 4, 6, 8, 10-12 and 1 more" },
    }) |c| try t.expectEqualStrings(c[1], try jobList(a, try a.dupe(u32, c[0])));
}
