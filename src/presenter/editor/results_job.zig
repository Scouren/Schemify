//! The foot of the Results pane: what it shows of the job picked. A bar of tabs (`Waves` and the
//! job's files, `results.log.<tab>`) over the tab's content, which takes the room the table leaves
//! and scrolls in it.
//!
//! The waves are a row: the file's signals at the left (`waves.sig.<column>`, checked when they
//! have a trace, under a filter when there are many), and at the right a bar (the file's plots when
//! it has several, its axes, cursors and what is saved) over the plot itself (`results.dock`, a
//! `graph` node the view draws and whose pointer runs `waves.view`). One point (an operating point)
//! is a list of values instead. Pure: tables in, records out.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const wave = @import("../../entity/wave/wave.zig");
const rec = @import("records.zig");
const results = @import("results.zig");
const fmt = rec.fmt;
const rs = results.rs;
const Editor = results.Editor;
const Error = results.Error;

/// Signals of a file that are all listed without a filter, and those listed at most.
const FEW = 12;
const LISTED = 2000;

const PANE = "results.pane";

/// Appends what the pane shows of the job picked in run `t` (null: no run is shown, only a raw file
/// may be open).
pub fn contribute(w: *Writer, a: Allocator, e: *const Editor, t: ?rs.Tables) Error!void {
    const rv = &e.sim.rv;
    if (t != null) try tabs(w, a, e);
    if (rv.tab == .waves or t == null) return waves(w, a, e);
    try rec.node(w, "results.log", "scroll", PANE);
    try rec.attr(w, "style", "results-log");
    if (rv.log_job == null) return;
    assert(rv.log_fail <= rv.log.items.len);
    try text(w, "results.log", rv.log.items, "results-code");
    // Where the simulator's own errors begin: `gui/lines.zig` draws them so.
    if (rv.tab == .output and rv.log_fail > 0) {
        try rec.attr(w, "label", try fmt(a, "{d}", .{rv.log_fail}));
    }
}

/// `said` in pane `parent` as the view's lines, to mark and copy (`gui/lines.zig`).
pub fn text(w: *Writer, comptime parent: []const u8, said: []const u8, style: []const u8) !void {
    try rec.node(w, parent ++ ".text", "prose", parent);
    try rec.attr(w, "value", said);
    try rec.attr(w, "style", style);
}

fn tabs(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    try rec.panel(w, "results.logbar", PANE, "results-tools");
    const head = try fmt(a, "Job {d}:", .{e.sim.selected});
    try rec.label(w, "results.logbar.title", "results.logbar", head, "results-note");
    for (std.enums.values(rs.Tab)) |tab| {
        try rec.node(w, try fmt(a, "results.log.{t}", .{tab}), "button", "results.logbar");
        try rec.attr(w, "label", tab.label());
        try rec.attr(w, "command", "results.log");
        try rec.attr(w, "style", if (e.sim.rv.tab == tab) "results-tab-on" else "results-tab");
    }
}

fn waves(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    const s = &e.sim;
    assert(s.plots.items.len == 0 or s.waves_job != null);
    if (s.waves_job == null) return;
    if (s.waves_note.items.len > 0) {
        return rec.prose(w, a, "results.waves.note", PANE, s.waves_note.items, "results-why");
    }
    if (s.plots.items.len == 0) return;
    const p = &s.plots.items[s.plot];
    try rec.panel(w, "waves.pane", PANE, "waves");
    if (p.n > 1) try signals(w, a, e, p);
    try rec.panel(w, "waves.right", "waves.pane", "waves-right");
    try bar(w, a, e, p);
    if (p.n == 1) return values(w, a, p);
    if (s.shown.items.len == 0) {
        const none = "No signal is picked: tick one in the list.";
        return rec.label(w, "waves.none", "waves.right", none, "results-note");
    }
    try rec.node(w, "results.dock", "graph", "waves.right");
    try rec.attr(w, "command", "waves.view");
    try rec.attr(w, "style", "results-dock");
}

/// The signals of plot `p`: a box each, ticked while it has a trace, which it has the colour of.
fn signals(w: *Writer, a: Allocator, e: *const Editor, p: *const wave.RawPlot) Error!void {
    const s = &e.sim;
    const find = s.wv.find.items;
    try rec.panel(w, "waves.left", "waves.pane", "waves-left");
    if (p.vars.len > FEW or find.len > 0) {
        try rec.node(w, "waves.find", "text_input", "waves.left");
        try rec.attr(w, "label", "Find a signal");
        try rec.attr(w, "input", "waves.signal");
        try rec.attr(w, "value", find);
        try rec.attr(w, "style", "waves-find");
    }
    try rec.node(w, "waves.signals", "scroll", "waves.left");
    try rec.attr(w, "style", "waves-signals");
    var n: usize = 0;
    for (p.vars[1..], 1..) |v, col| {
        if (std.ascii.findIgnoreCase(v.name, find) == null or unknown(p, col)) continue;
        n += 1;
        if (n > LISTED) break;
        const on = std.mem.indexOfScalar(u32, s.shown.items, @intCast(col));
        try rec.node(w, try fmt(a, "waves.sig.{d}", .{col}), "checkbox", "waves.signals");
        try rec.attr(w, "label", v.name);
        try rec.attr(w, "command", "waves.signal");
        try rec.attr(w, "checked", if (on != null) "1" else "0");
        // A complex signal has two lanes, so two colours: its magnitude's is its own.
        const lane = if (on) |k| if (p.complex) 2 * k else k else null;
        try rec.attr(w, "style", if (lane) |k|
            if (k < TRACES.len) TRACES[k] else "waves-sig"
        else
            "waves-sig");
    }
}

/// Whether vector `col` is one the run asked the simulator for and it does not know: a device's
/// parameter (`v(@m1[vsb])`), which it then writes as nothing but 0.
// ponytail: three samples say so, for a list written at each click; the simulator's log knows.
fn unknown(p: *const wave.RawPlot, col: usize) bool {
    if (std.mem.indexOfScalar(u8, p.vars[col].name, '@') == null) return false;
    const y = p.col(col);
    return y[0] == 0 and y[y.len / 2] == 0 and y[y.len - 1] == 0;
}

/// The class of a signal by the lane it has (`theme_rows.TRACES`).
const TRACES = [_][]const u8{
    "wave-1", "wave-2", "wave-3", "wave-4", "wave-5", "wave-6", "wave-7", "wave-8",
};

/// What is shown, and how: the file or job, its plots, the axes, the cursors' distance, saving.
fn bar(w: *Writer, a: Allocator, e: *const Editor, p: *const wave.RawPlot) Error!void {
    const s = &e.sim;
    const v = &s.wv;
    try rec.node(w, "waves.bar", "tabs", "waves.right"); // it scrolls in a narrow pane
    try rec.attr(w, "style", "waves-bar");
    if (v.file.items.len > 0) {
        const name = std.fs.path.basename(v.file.items);
        try rec.label(w, "waves.file", "waves.bar", name, "waves-name");
    } else if (v.is.stale) {
        try rec.label(w, "waves.file", "waves.bar", "The run before:", "waves-name");
    }
    if (s.plots.items.len == 1) try rec.label(w, "waves.name", "waves.bar", p.name, "waves-name");
    if (s.plots.items.len > 1) for (s.plots.items, 0..) |*x, i| {
        try rec.node(w, try fmt(a, "waves.plot.{d}", .{i}), "button", "waves.bar");
        try rec.attr(w, "label", x.name);
        try rec.attr(w, "command", "waves.load");
        try rec.attr(w, "style", if (i == s.plot) "results-tab-on" else "results-tab");
    };
    if (p.n == 1) {
        try rec.node(w, "waves.bar.save.csv", "button", "waves.bar");
        try rec.attr(w, "label", "Save data");
        try rec.attr(w, "command", "waves.save.csv");
        return rec.attr(w, "style", "results-tab");
    }
    const cursors = v.at[0] != null or v.at[1] != null;
    const buttons = [_]struct { []const u8, []const u8, bool, []const u8 }{
        .{ "view.xlog", "Log x", xLog(e, p), "A logarithmic x axis" },
        .{ "view.ylog", "Log y", v.is.y_log, "A logarithmic y axis, of magnitudes" },
        .{ "save.csv", "Save data", false, "The curves in view as a table (CSV)" },
        .{ "save.svg", "Save picture", false, "The plot as it is, as a picture (SVG)" },
        .{ "view.fit", "Show all", false, "The whole x axis again (double click)" },
        .{ "view.none", "No cursors", false, "Take the cursors away" },
    };
    // What comes and goes is last: a button stays where it was.
    const n = buttons.len;
    for (buttons, 0..) |b, i| {
        if ((i == n - 2 and v.x == null) or (i == n - 1 and !cursors)) continue;
        try rec.node(w, try fmt(a, "waves.bar.{s}", .{b[0]}), "button", "waves.bar");
        try rec.attr(w, "label", b[1]);
        try rec.attr(w, "tooltip", b[3]);
        try rec.attr(w, "command", try fmt(a, "waves.{s}", .{b[0]}));
        try rec.attr(w, "style", if (b[2]) "results-tab-on" else "results-tab");
    }
    if (v.at[0]) |x0| if (v.at[1]) |x1| if (x0 != x1) {
        const unit = p.vars[0].kind.unit();
        var apart: []const u8 = try fmt(a, "B-A {s}", .{try results.value(a, x1 - x0, unit)});
        if (p.vars[0].kind == .time) apart = try fmt(a, "{s}, {s}", .{
            apart, try results.value(a, 1 / @abs(x1 - x0), "Hz"),
        });
        try rec.label(w, "waves.apart", "waves.bar", apart, "waves-name");
    };
}

fn xLog(e: *const Editor, p: *const wave.RawPlot) bool {
    return e.sim.wv.x_log orelse (p.vars[0].kind == .frequency);
}

/// The one point of `p`, a line per vector.
fn values(w: *Writer, a: Allocator, p: *const wave.RawPlot) Error!void {
    try rec.node(w, "waves.values", "scroll", "waves.right");
    try rec.attr(w, "style", "results-log");
    var n: usize = 0;
    var out: std.ArrayList(u8) = .empty;
    for (p.vars, 0..) |v, col| {
        if (n == LISTED) break;
        if (unknown(p, col)) continue;
        n += 1;
        const x = try results.value(a, p.col(col)[0], v.kind.unit());
        try out.print(a, "{s:<24} {s}\n", .{ v.name, x });
    }
    try text(w, "waves.values", out.items, "results-code");
}
