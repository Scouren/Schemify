//! The Results pane as ui records: a bar with the run in words and the Waves, History and (while
//! it runs) Stop buttons; why the last start was refused; for more than a few jobs the filter
//! field and failed-only toggle; the bench's earlier runs; the table of jobs, a column for each
//! thing that tells them apart, each output's value with its unit and each spec's verdict; the
//! first error messages (each once, with its jobs); then the job picked (`results_job.zig`): its
//! waves or one of its files. Rows are the shown run's tables (`Sim.view`) read as they are,
//! listed in `results_order`'s order; the frame composes it when `ui_stale` is set, which the
//! run's step and every Results command set.
//!
//! Commands: `results.pick` (`results.row.<j>`), `results.waves`, `results.sort`,
//! `results.filter`, `results.history` (`results.hist.<i>`, `.now`), `results.log.<tab>`,
//! `sim.cancel`. Up to `ROWS_MAX` listed jobs are rows of `results.jobs`, a windowed
//! scroll pane (`gui.ui.WINDOWED`): the view builds the rows on screen.
//! ponytail: no Monte Carlo yield row.
//! Pure: tables in, records out; `a` (the frame's scratch arena) holds the labels.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const expr = @import("../../entity/expr/expr.zig");
const run_entity = @import("../../entity/run/run.zig");
const wave = @import("../../entity/wave/wave.zig");
const waves = @import("../waves/waves.zig");
pub const editor = @import("../../interactor/commands/editor.zig");
const rec = @import("records.zig");
const fmt = rec.fmt;
const order = @import("results_order.zig");
const job_view = @import("results_job.zig");
pub const Editor = editor.Editor;

pub const rs = editor.sim_state.results;

/// A presenter's error: the writer's or the scratch arena's.
pub const Error = Writer.Error || Allocator.Error;
/// Job rows listed at most: the UI's record tables hold 65,534 nodes in all, a job's row is
/// several.
pub const ROWS_MAX = 5_000;
/// Error rows listed at most.
const ERRORS_MAX = 4;
/// Jobs that are all on screen: more scroll in a part of the pane, and can be filtered.
const FEW = 6;

/// Appends `results.pane`.
pub fn contribute(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    const s = &e.sim;
    const start = w.end;
    try rec.panel(w, "results.pane", "dock.bottom", "dock-pane");
    try bar(w, a, e);
    if (s.note.len > 0) try rec.prose(w, a, "results.note", "results.pane", s.note, "results-why");
    try goneOn(w, a, e);
    const t = s.view() orelse {
        try history(w, a, e);
        return job_view.contribute(w, a, e, null);
    };
    // One job is neither filtered nor sorted, and with nothing measured has no row to read.
    const n = t.jobs.len();
    if (n > FEW or s.rv.failed_only or s.rv.filter.items.len > 0) try tools(w, e);
    try history(w, a, e);
    if (n > 1 or t.results.outputs.len > 0) try jobRows(w, a, e, t);
    try errors(w, a, t.results);
    try job_view.contribute(w, a, e, t);
    assert(w.end > start);
}

/// What the table's rows are made of: the keys the jobs have, and per column its class.
const Columns = struct {
    keys: []const Key,
    outputs: []const Out,
    /// Per spec, whether its heading needs the wide class.
    specs: []const bool,

    const Key = struct { of: rs.Key, wide: bool };
    const Out = struct { unit: []const u8, wide: bool };
};

/// Characters a narrow cell shows.
const NARROW = 12;

/// The columns of run `t`, in `a`.
fn columns(a: Allocator, e: *const Editor, t: rs.Tables) Error!Columns {
    var keys: std.ArrayList(Columns.Key) = .empty;
    for (std.enums.values(rs.Key)) |k| {
        var len: usize = 0;
        for (0..@min(t.jobs.len(), ROWS_MAX)) |j| {
            const text = try order.keyText(a, t, @intCast(j), k) orelse continue;
            len = @max(len, text.len);
        }
        if (len > 0) try keys.append(a, .{ .of = k, .wide = len > NARROW });
    }
    const outs = try a.alloc(Columns.Out, t.results.outputs.len);
    for (outs, t.results.outputs, t.results.units) |*o, name, u| {
        const unit = try unitOf(a, e, name, u);
        o.* = .{ .unit = unit, .wide = name.len > NARROW - 2 or unit.len > 5 };
    }
    const specs = try a.alloc(bool, t.results.specs.len);
    for (specs, t.results.specs) |*x, o| x.* = t.results.outputs[o].len + 5 > NARROW;
    return .{ .keys = keys.items, .outputs = outs, .specs = specs };
}

/// The unit of output `name`: the one the bench declares, else the one its expression has.
fn unitOf(a: Allocator, e: *const Editor, name: []const u8, u: expr.unit.Unit) Error![]const u8 {
    const h = e.sim.front orelse e.sim.bench;
    if (h) |x| if (e.project.doc(x)) |d| {
        const rows = d.outputs.slice();
        for (rows.items(.fields), rows.items(.attrs)) |f, attrs| {
            if (!std.mem.eql(u8, d.strings.get(f[0]), name)) continue;
            const vals = d.pool.findAttr(&d.strings, attrs, "unit") orelse break;
            if (vals.len > 0) return d.strings.get(vals[0]);
            break;
        }
    };
    var buf: [expr.unit.text_max]u8 = undefined;
    return a.dupe(u8, u.text(&buf) orelse "");
}

/// The table of jobs: its header, the optimizer's best, a row for each job listed.
fn jobRows(w: *Writer, a: Allocator, e: *const Editor, t: rs.Tables) Error!void {
    const s = &e.sim;
    const many = t.jobs.len() > FEW;
    const list = "results.list";
    try rec.panel(w, list, "results.pane", if (many) "results-many" else "results-few");
    const c = try columns(a, e, t);
    try header(w, a, t, &s.rv, c);
    const listed = try order.order(a, t, &s.rv);
    if (t.live) try bestRow(w, a, e, t, c);
    try rec.node(w, "results.jobs", if (many) "scroll" else "panel", list);
    try rec.attr(w, "style", if (many) "results-rows" else "results-few-rows");
    const shown = @min(listed.len, ROWS_MAX);
    for (listed[0..shown]) |j| try row(w, a, t, c, j, j == s.selected);
    if (shown < listed.len or listed.len < t.jobs.len()) {
        const more = try fmt(a, "{d} of {d} jobs listed", .{ shown, t.jobs.len() });
        try rec.label(w, "results.more", list, more, "results-note");
    }
}

/// The first `ERRORS_MAX` different messages, each once with the jobs it belongs to.
// tidy: allow-fn(allocation-in-loop) how many jobs share a message depends on the run
fn errors(w: *Writer, a: Allocator, res: anytype) Error!void {
    var said: [ERRORS_MAX]struct { msg: []const u8, jobs: std.ArrayList(u32) = .empty } = undefined;
    var n: usize = 0;
    for (res.error_job.items, res.error_message.items) |j, whole| {
        // Where its files are: they are under the tabs below, and each job's are elsewhere.
        const see = std.mem.lastIndexOf(u8, whole, " (see ") orelse whole.len;
        const ours = std.mem.indexOfPos(u8, whole, see, "/runs/") != null;
        const msg = if (ours) whole[0..see] else whole;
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
        try rec.prose(w, a, id, "results.pane", text, "results-why");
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
        if (i == 2 and !(e.sim.running and e.sim.ownRun())) break;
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

/// The runs that are not of the bench in front, or went on without the window: a button that takes
/// each up, and Stop beside one that still runs.
fn goneOn(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    const s = &e.sim;
    const runs = s.rv.runs.items;
    assert(runs.len <= rs.RUNS_MAX);
    const other = s.running and !s.ownRun();
    if (runs.len == 0 and !other) return;
    try rec.panel(w, "results.kept", "results.pane", "results-tools");
    try rec.label(w, "results.kept.title", "results.kept", "Background:", "results-note");
    if (other) {
        const text = try fmt(a, "{s}: running, {d}/{d} jobs", .{
            editor.sim_follow.short(s.name), s.counts()[0], s.jobs().?.len(),
        });
        try rec.label(w, "results.kept.own", "results.kept", text, "results-note");
        try rec.node(w, "results.kept.cancel", "button", "results.kept");
        try rec.attr(w, "label", "Stop");
        try rec.attr(w, "command", "sim.cancel");
        try rec.attr(w, "style", "results-tab");
    }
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

/// The runs of the bench: this session's when there is one, and a button for each saved one.
fn history(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    const rv = &e.sim.rv;
    assert(rv.history.items.len <= rs.HISTORY_MAX);
    if (rv.history.items.len == 0 and rv.loaded == null) return;
    try rec.panel(w, "results.hist", "results.pane", "results-tools");
    try rec.label(w, "results.hist.title", "results.hist", "Runs:", "results-note");
    if (e.sim.ownRun()) {
        try rec.node(w, "results.hist.now", "button", "results.hist");
        try rec.attr(w, "label", "this session");
        try rec.attr(w, "command", "results.history");
        try rec.attr(w, "style", if (rv.loaded == null) "results-tab-on" else "results-tab");
    }
    for (rv.history.items, 0..) |h, i| {
        try rec.node(w, try fmt(a, "results.hist.{d}", .{i}), "button", "results.hist");
        try rec.attr(w, "label", h.label);
        try rec.attr(w, "command", "results.history");
        const on = rv.loaded != null and rv.loaded_ix == i;
        try rec.attr(w, "style", if (on) "results-tab-on" else "results-tab");
    }
}

/// `ota5t_dc: 3 jobs done`, `ota5t_dc: 1 of 3 jobs done, 1 failed, 1 running`, or what to do first.
fn title(a: Allocator, e: *const Editor) Allocator.Error![]const u8 {
    const s = &e.sim;
    const named = if (s.front_name.items.len > 0) s.front_name.items else s.name;
    const name = editor.sim_follow.short(named);
    const t = s.view() orelse return if (named.len == 0)
        "Results: open a bench and simulate it (S)"
    else
        fmt(a, "{s}: not simulated yet (S simulates it)", .{name});
    var n: std.EnumArray(run_entity.State, u32) = .initFill(0);
    for (t.jobs.state.items) |st| n.getPtr(st).* += 1;
    const all = t.jobs.len();
    const done = n.get(.done);
    const jobs = if (all == 1) "job" else "jobs";
    var out: std.ArrayList(u8) = .empty;
    if (done == all) try out.print(a, "{s}: {d} {s} done", .{ name, all, jobs }) else {
        try out.print(a, "{s}: {d} of {d} {s} done", .{ name, done, all, jobs });
    }
    for ([_]run_entity.State{ .failed, .running, .queued, .cancelled }) |st| {
        if (n.get(st) > 0) try out.print(a, ", {d} {s}", .{ n.get(st), st.asStr() });
    }
    if (t.live and s.running and s.progress.items.len > 0) {
        try out.print(a, "   {s}", .{s.progress.items});
    }
    const hist = s.rv.history.items;
    if (!t.live and s.rv.loaded_ix < hist.len) {
        try out.print(a, "; run of {s}", .{hist[s.rv.loaded_ix].label});
    }
    return out.items;
}

/// The header: job, a column per key the jobs have, state, one sort button per output and per
/// spec; the sorted one carries `^` (ascending) or `v`.
fn header(w: *Writer, a: Allocator, t: rs.Tables, rv: *const rs.State, c: Columns) Error!void {
    const res = t.results;
    assert(t.jobs.len() <= 1 << 20);
    try rec.panel(w, "results.head", "results.list", "results-row");
    try sorter(w, a, .{ "results.head.job", "job", "results-key" }, rv, .job);
    for (c.keys) |k| {
        const word = @tagName(k.of);
        const id = try fmt(a, "results.head.{s}", .{word});
        try sorter(w, a, .{ id, word, cell(k.wide) }, rv, .{ .key = k.of });
    }
    try sorter(w, a, .{ "results.head.state", "state", "results-cell" }, rv, .state);
    for (res.outputs, c.outputs, 0..) |name, col, o| {
        const id = try fmt(a, "results.head.o{d}", .{o});
        try sorter(w, a, .{ id, name, cell(col.wide) }, rv, .{ .output = @intCast(o) });
    }
    for (res.specs, c.specs, 0..) |out, wide, k| {
        const text = try fmt(a, "spec {s}", .{res.outputs[out]});
        const id = try fmt(a, "results.head.s{d}", .{k});
        try sorter(w, a, .{ id, text, cell(wide) }, rv, .{ .spec = @intCast(k) });
    }
}

fn cell(wide: bool) []const u8 {
    return if (wide) "results-wide" else "results-cell";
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
fn row(w: *Writer, a: Allocator, t: rs.Tables, c: Columns, j: u32, sel: bool) Error!void {
    assert(j < t.jobs.len());
    const rid = try fmt(a, "results.r.{d}", .{j});
    try rec.panel(w, rid, "results.jobs", if (sel) "results-row-on" else "results-row");
    try rec.attr(w, "command", "results.pick"); // a click anywhere in the row
    try rec.node(w, try fmt(a, "results.row.{d}", .{j}), "button", rid);
    try rec.attr(w, "label", try fmt(a, "{d}", .{j}));
    try rec.attr(w, "command", "results.pick");
    try rec.attr(w, "style", if (sel) "results-pick-sel" else "results-pick");
    for (c.keys) |k| {
        const text = try order.keyText(a, t, j, k.of) orelse "-";
        const id = try fmt(a, "{s}.{s}", .{ rid, @tagName(k.of) });
        try rec.label(w, id, rid, std.mem.trimStart(u8, text, " "), cell(k.wide));
    }
    try jobCells(w, a, t, c, j, rid);
}

/// The optimizer's best point: the varied values, then its first job's cells; its pick button
/// selects that job. Nothing without an optimizer or before a candidate was told.
fn bestRow(w: *Writer, a: Allocator, e: *const Editor, t: rs.Tables, c: Columns) Error!void {
    const buf = try a.alloc(u8, 512);
    const b = editor.sim_optimize.best(&e.sim, buf) orelse return;
    assert(b.job < t.jobs.len());
    const rid = "results.best";
    try rec.label(w, "results.best.key", "results.list", b.key, "results-yield");
    try rec.panel(w, rid, "results.list", "results-row");
    try rec.node(w, try fmt(a, "results.best.{d}", .{b.job}), "button", rid);
    try rec.attr(w, "label", "best");
    try rec.attr(w, "command", "results.pick");
    try rec.attr(w, "style", "results-pick");
    for (c.keys) |k| {
        const text = try order.keyText(a, t, b.job, k.of) orelse "-";
        try rec.label(w, try fmt(a, "{s}.{t}", .{ rid, k.of }), rid, text, cell(k.wide));
    }
    try jobCells(w, a, t, c, b.job, rid);
}

/// Job `j`'s state, each output's value and each spec's verdict, in row `rid`.
fn jobCells(
    w: *Writer,
    a: Allocator,
    t: rs.Tables,
    c: Columns,
    j: u32,
    rid: []const u8,
) Error!void {
    assert(j < t.jobs.len());
    const st = t.jobs.state.items[j];
    const st_style = switch (st) {
        .done => "results-cell",
        .failed => "results-fail",
        else => "results-dim",
    };
    try rec.label(w, try fmt(a, "{s}.state", .{rid}), rid, st.asStr(), st_style);
    const res = t.results;
    for (c.outputs, 0..) |col, o| {
        const id = try fmt(a, "{s}.o{d}", .{ rid, o });
        const text = if (res.valueOf(j, @intCast(o))) |x| try value(a, x, col.unit) else "-";
        try rec.label(w, id, rid, text, cell(col.wide));
    }
    for (c.specs, 0..) |wide, k| {
        const text, const style = switch (res.passOf(j, @intCast(k))) {
            .pass => .{ "pass", if (wide) "results-pass-wide" else "results-pass" },
            .fail => .{ "fail", if (wide) "results-fail-wide" else "results-fail" },
            .unknown => .{ "-", if (wide) "results-wide" else "results-dim" },
        };
        try rec.label(w, try fmt(a, "{s}.s{d}", .{ rid, k }), rid, text, style);
    }
}

/// `x` with its unit, as an engineer writes it: `4.936GHz`, but a ratio or a gain (`dB`, `deg`,
/// `V/V`) as the plain number it is.
pub fn value(a: Allocator, x: f64, unit: []const u8) Allocator.Error![]const u8 {
    var buf: [wave.si_max]u8 = undefined;
    const s = wave.formatSi(&buf, x, 4);
    const prefixed = s.len > 0 and !std.ascii.isDigit(s[s.len - 1]);
    const plain = for ([_][]const u8{ "", "dB", "deg", "%", "V/V", "A/A" }) |u| {
        if (std.mem.eql(u8, u, unit)) break unit.len > 0;
    } else false;
    if (plain and prefixed) return fmt(a, "{d:.4} {s}", .{ x, unit });
    return fmt(a, "{s}{s}{s}", .{ s, if (plain) " " else "", unit });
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

test "the waves are the plot's signals, ticked when they have a trace, beside the dock" {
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
    defer e.sim.shown.deinit(t.allocator);
    e.sim.waves_job = 3;
    e.sim.wv.at = .{ 0, 1e-3 };
    try e.sim.shown.append(t.allocator, 2);
    var buf: [1 << 14]u8 = undefined;
    const out = try pane(&e, &arena, &buf);
    for ([_][]const u8{
        "node waves.sig.1 checkbox\n  parent waves.signals\n  label \"v(a)\"\n" ++
            "  command \"waves.signal\"\n  checked \"0\"\n",
        "node waves.sig.2 checkbox\n  parent waves.signals\n  label \"v(b)\"\n" ++
            "  command \"waves.signal\"\n  checked \"1\"\n  style \"wave-1\"\n",
        "node results.dock graph\n",
        "\"Transient Analysis\"",
        "\"B-A 1ms, 1kHz\"",
    }) |x| try t.expect(std.mem.indexOf(u8, out, x) != null);
    try t.expect(std.mem.indexOf(u8, out, "waves.find") == null); // two signals need no filter
    e.sim.shown.clearRetainingCapacity();
    const none = try pane(&e, &arena, &buf);
    try t.expect(std.mem.indexOf(u8, none, "node results.dock") == null);
    try t.expect(std.mem.indexOf(u8, none, "No signal is picked") != null);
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
    try t.expect(std.mem.indexOf(u8, out, "open a bench and simulate it") != null);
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
        .{ 3, why ++ " (see /p/.schemify/runs/aa/3)" }, .{ 1, "no raw file" }, .{ 0, why },
        .{ 2, why },                                    .{ 1, why },           .{ 1, why },
    }) |f| try got.results.addError(t.allocator, f[0], std.math.maxInt(u16), f[1]);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var buf: [1 << 15]u8 = undefined;
    const out = try pane(&e, &arena, &buf);
    try t.expectEqual(1, std.mem.count(u8, out, "was not found"));
    try t.expect(std.mem.indexOf(u8, out, "jobs 0\\\\-3\\\\: x\\\\.va\\\\:7") != null);
    try t.expect(std.mem.indexOf(u8, out, "job 1\\\\: no raw file") != null);
    const line = "node results.err.0 prose\n  parent results.pane\n";
    const at = std.mem.indexOf(u8, out, line) orelse return error.NoLine;
    const end = std.mem.indexOfPos(u8, out, at + line.len, "node ") orelse out.len;
    try t.expect(std.mem.indexOf(u8, out[at..end], "style \"results-why\"\n") != null);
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

test "a value has its unit: a prefix before one that takes it, none before a gain" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { f64, []const u8, []const u8 }{
        .{ 32.9e9, "Hz", "32.9GHz" },
        .{ 3.04e-12, "s", "3.04ps" },
        .{ 25.594, "dB", "25.59 dB" },
        .{ 0.0123, "dB", "0.0123 dB" },
        .{ 89.71, "deg", "89.71 deg" },
        .{ 2.381e9, "", "2.381G" },
    }) |c| try t.expectEqualStrings(c[2], try value(a, c[0], c[1]));
}
