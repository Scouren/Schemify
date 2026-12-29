//! The commands of the waves shown in the Results pane: which plot of the file (`waves.load.<a>`,
//! the Waves menu's analyses and the pane's plot buttons), which signals (`waves.signal`), how the
//! axes and cursors stand (`waves.view.<word>`, what the pointer over the plot asks too), the data
//! or the picture saved (`waves.save.csv`, `.svg`), and the file handed to the person's own
//! viewer (`waves.external_viewer`). `waves.zig` owns the plots.
//!
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const wave = @import("../../entity/wave/wave.zig");
const ed = @import("editor.zig");
const dialogs = @import("dialogs.zig");
const highlight_cmd = @import("highlight_cmd.zig");
const props_op = @import("props_op.zig");
const sim_follow = @import("sim_follow.zig");
const sim_state = @import("sim_state.zig");
const waves = @import("waves.zig");
const waves_state = @import("waves_state.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;

/// Runs waves command `cmd` (`net` family arms of `arms.run`).
pub fn run(e: *Editor, cmd: Cmd, arg: []const u8, node: []const u8) Allocator.Error!bool {
    assert(e.active() != null);
    switch (cmd) {
        .waves_load => try load(e, arg, node),
        .waves_signal => try signal(e, arg, node),
        .waves_view => try view(e, std.mem.trim(u8, arg, " \t\r\n")),
        .waves_save => try save(e, std.mem.trim(u8, arg, " \t\r\n")),
        .waves => try ownViewer(e),
        else => unreachable,
    }
    return true;
}

/// An analysis of the Waves menu: its name, and what the simulators call its plot.
const Analysis = struct { word: []const u8, name: []const u8, plots: []const []const u8 };
const ANALYSES = [_]Analysis{
    .{ .word = "op", .name = "operating point", .plots = &.{"operating point"} },
    .{ .word = "dc", .name = "DC sweep", .plots = &.{ "dc transfer", "dc sweep", "dc analysis" } },
    .{ .word = "ac", .name = "AC analysis", .plots = &.{"ac analysis"} },
    .{ .word = "tran", .name = "transient", .plots = &.{"transient"} },
    .{ .word = "noise", .name = "noise", .plots = &.{"noise"} },
    .{ .word = "sp", .name = "S-parameters", .plots = &.{ "sp analysis", "s-param" } },
    .{ .word = "spectrum", .name = "spectrum", .plots = &.{ "spectrum", "fourier", "fft" } },
};

/// `waves.load`: the file chooser. `waves.load.<a>`: analysis `a` of the waves shown, else of the
/// job picked. `waves.plot.<i>`: plot `i` of the file.
fn load(e: *Editor, arg: []const u8, node: []const u8) Allocator.Error!void {
    const s = &e.sim;
    const nth = "waves.plot.";
    if (std.mem.startsWith(u8, node, nth)) {
        const i = std.fmt.parseInt(usize, node[nth.len..], 10) catch return;
        if (i >= s.plots.items.len) return;
        return waves.pickPlot(e, i);
    }
    if (arg.len == 0) return dialogs.openChooser(e, .waves);
    const a = for (ANALYSES) |x| {
        if (std.mem.eql(u8, x.word, arg)) break x;
    } else return e.sayf("waves.load: no analysis is called {s}", .{arg});
    if (s.waves_job == null or s.plots.items.len == 0) {
        try waves.openJob(e);
        if (s.waves_job == null or s.plots.items.len == 0) return;
    }
    s.rv.tab = .waves;
    try waves.showResults(e);
    for (s.plots.items, 0..) |*p, i| for (a.plots) |w| {
        if (std.ascii.findIgnoreCase(p.name, w) == null) continue;
        try waves.pickPlot(e, i);
        return e.sayf("{s}", .{a.name});
    };
    try e.sayf("no {s} in these waves: the bench does not ask for one", .{a.name});
}

/// `waves.signal`: the trace of signal `arg`, or of the list's row (`waves.sig.<column>`), comes or
/// goes. From the list's field (`waves.find`) it is the filter.
fn signal(e: *Editor, arg: []const u8, node: []const u8) Allocator.Error!void {
    const s = &e.sim;
    const v = &s.wv;
    if (std.mem.eql(u8, node, "waves.find")) {
        const ctx = s.ctx orelse return;
        v.find.clearRetainingCapacity();
        try v.find.appendSlice(ctx.gpa, std.mem.trim(u8, arg, " \t\r\n"));
        return changed(e);
    }
    if (s.plots.items.len == 0) return e.say("no waves are open");
    const p = &s.plots.items[s.plot];
    if (p.n == 1) return e.say(NO_CURVES);
    const row = "waves.sig.";
    const col = if (std.mem.startsWith(u8, node, row))
        std.fmt.parseInt(usize, node[row.len..], 10) catch return
    else
        p.findVar(std.mem.trim(u8, arg, " \t\r\n")) orelse
            return e.sayf("no signal {s} in these waves", .{arg});
    if (col == 0 or col >= p.vars.len) return;
    try add(e, p.vars[col].name, true);
}

const NO_CURVES = "an operating point is one value of each signal: it has no curve to plot";

/// Adds signal `name` of the plot shown to the traces; `away`: takes it out when it has one.
pub fn add(e: *Editor, name: []const u8, away: bool) Allocator.Error!void {
    const s = &e.sim;
    const v = &s.wv;
    const gpa = s.ctx.?.gpa;
    const p = &s.plots.items[s.plot];
    // What shows is what the person changes: the traces nobody picked become picked ones.
    const before = try e.frame.allocator().dupe(u32, s.shown.items);
    v.forget(gpa);
    var there = false;
    for (before) |c| {
        there = there or std.ascii.eqlIgnoreCase(p.vars[c].name, name);
        _ = try v.toggle(gpa, p.vars[c].name);
    }
    if (!there or away) if (!try v.toggle(gpa, name)) {
        try e.sayf("{d} signals fit: take one out first", .{waves_state.SIGNALS_MAX});
    };
    try waves.resolve(e);
}

fn changed(e: *Editor) void {
    e.sim.epoch +%= 1;
    e.flags.ui_stale = true;
}

const Word = enum { fit, in, out, x, a, b, none, xlog, ylog };

/// `waves.view <word>`: `fit` (all of the x axis), `in`, `out`, `x <from> <to>`, `a <x>` and
/// `b <x>` (a cursor there), `none` (no cursors), `xlog`, `ylog` (the axis changes its kind).
fn view(e: *Editor, arg: []const u8) Allocator.Error!void {
    const s = &e.sim;
    const v = &s.wv;
    if (s.plots.items.len == 0) return e.say("no waves are open");
    const p = &s.plots.items[s.plot];
    var words = std.mem.tokenizeScalar(u8, arg, ' ');
    const word = std.meta.stringToEnum(Word, words.next() orelse "") orelse
        return e.say("waves.view: fit, in, out, x <from> <to>, a <x>, b <x>, none, xlog or ylog");
    const all = wave.span(p.col(0), .linear);
    switch (word) {
        .fit => v.x = null,
        .in, .out => {
            const now = axis(e, v.x orelse .{ all.min, all.max }) orelse return;
            const z = wave.zoom(now, 0.5, if (word == .in) 0.5 else 2);
            within(e, .{ z.lo, z.hi });
        },
        .x => {
            const lo = number(words.next()) orelse return;
            const hi = number(words.next()) orelse return;
            if (lo < hi) within(e, .{ lo, hi });
        },
        .a => v.at[0] = number(words.next()) orelse return,
        .b => v.at[1] = number(words.next()) orelse return,
        .none => v.at = .{ null, null },
        .xlog => {
            if (all.max <= 0) return e.say("the x axis has no value above 0 to show " ++
                "logarithmically");
            v.x_log = !xLog(e);
            if (v.x) |x| if (x[0] <= 0) {
                v.x = null;
            };
        },
        .ylog => v.is.y_log = !v.is.y_log,
    }
    changed(e);
}

/// Whether the x axis is logarithmic now.
pub fn xLog(e: *const Editor) bool {
    const s = &e.sim;
    assert(s.plots.items.len > 0);
    return s.wv.x_log orelse (s.plots.items[s.plot].vars[0].kind == .frequency);
}

fn axis(e: *const Editor, x: [2]f64) ?wave.Axis {
    const log = xLog(e);
    const xs = e.sim.plots.items[e.sim.plot].col(0);
    const lo = if (log and x[0] <= 0) wave.span(xs, .log).min else x[0];
    const a: wave.Axis = .{ .lo = lo, .hi = x[1], .scale = if (log) .log else .linear };
    return if (a.valid()) a else null;
}

/// The view moves to `x`, no further than the data goes: all of it is no zoom.
fn within(e: *Editor, x: [2]f64) void {
    const s = &e.sim;
    const all = wave.span(s.plots.items[s.plot].col(0), if (xLog(e)) .log else .linear);
    const lo = @max(x[0], all.min);
    const hi = @min(x[1], all.max);
    if (!(lo < hi)) return;
    s.wv.x = if (lo <= all.min and hi >= all.max) null else .{ lo, hi };
}

fn number(word: ?[]const u8) ?f64 {
    const v = std.fmt.parseFloat(f64, word orelse return null) catch return null;
    return if (std.math.isFinite(v)) v else null;
}

/// `waves.save.csv` writes the traces' samples in view (of an operating point every value),
/// `waves.save.svg` asks the window for their picture; both to `.schemify/export/`.
fn save(e: *Editor, kind: []const u8) Allocator.Error!void {
    const s = &e.sim;
    if (s.plots.items.len == 0) return e.say("no waves are open");
    const a = e.frame.allocator();
    const q = &e.saves.pending.exports;
    const p = &s.plots.items[s.plot];
    const csv = std.mem.eql(u8, kind, "csv");
    var cols = s.shown.items;
    if (p.n == 1) { // an operating point: every value of it is on screen
        if (!csv) return e.say("one point has no curve to draw: Save the data has its values");
        cols = try a.alloc(u32, p.vars.len - 1);
        for (cols, 1..) |*c, i| c.* = @intCast(i);
    } else if (cols.len == 0) return e.say("no signal is picked");
    if (!csv and !std.mem.eql(u8, kind, "svg")) return e.say("waves.save: csv or svg");
    const at = try e.gpa.dupe(u8, try exportPath(e, a, kind));
    errdefer e.gpa.free(at);
    if (!csv) {
        if (q.waves) |old| e.gpa.free(old);
        q.waves = at;
        return changed(e);
    }
    var out: std.Io.Writer.Allocating = .init(e.gpa);
    errdefer out.deinit();
    table(&out.writer, p, cols, s.wv.x) catch return error.OutOfMemory;
    try q.files.append(e.gpa, .{ .path = at, .bytes = try out.toOwnedSlice() });
}

/// `.schemify/export/<bench>-job<j>-<analysis>.<ext>`, or named after the file opened by hand.
fn exportPath(e: *const Editor, a: Allocator, ext: []const u8) Allocator.Error![]const u8 {
    const s = &e.sim;
    const file = s.wv.file.items;
    const what = if (file.len > 0) std.fs.path.stem(file) else try std.fmt.allocPrint(
        a,
        "{s}-job{d}",
        .{ std.fs.path.basename(sim_follow.short(s.front_name.items)), s.waves_job orelse 0 },
    );
    const plot = try std.ascii.allocLowerString(a, s.plots.items[s.plot].name);
    for (plot) |*c| if (!std.ascii.isAlphanumeric(c.*)) {
        c.* = '-';
    };
    const name = try std.fmt.allocPrint(a, "{s}-{s}.{s}", .{ what, plot, ext });
    return std.fs.path.join(a, &.{ e.session.root, ".schemify", "export", name });
}

/// The samples of columns `cols` of `p` with x in `range` as CSV: a complex column is its real and
/// imaginary part.
fn table(w: *std.Io.Writer, p: *const wave.RawPlot, cols: []const u32, range: ?[2]f64) !void {
    try quoted(w, p.vars[0].name, "");
    for (cols) |c| {
        try w.writeByte(',');
        try quoted(w, p.vars[c].name, if (p.complex) " re" else "");
        if (!p.complex) continue;
        try w.writeByte(',');
        try quoted(w, p.vars[c].name, " im");
    }
    try w.writeByte('\n');
    for (p.col(0), 0..) |x, k| {
        if (range) |r| if (x < r[0] or x > r[1]) continue;
        try w.print("{e}", .{x});
        for (cols) |c| {
            try w.print(",{e}", .{p.col(c)[k]});
            if (p.complex) try w.print(",{e}", .{p.colIm(c)[k]});
        }
        try w.writeByte('\n');
    }
}

fn quoted(w: *std.Io.Writer, name: []const u8, tail: []const u8) !void {
    const plain = std.mem.indexOfAny(u8, name, ",\"") == null;
    if (plain) return w.print("{s}{s}", .{ name, tail });
    try w.writeByte('"');
    for (name) |c| {
        if (c == '"') try w.writeByte('"');
        try w.writeByte(c);
    }
    try w.print("{s}\"", .{tail});
}

/// `Alt+G` and `Ctrl+Shift+X`: a trace for every selected net (`Alt+G`; with nothing selected the
/// one under the pointer), else for every highlighted one, in the waves of the job picked, opened
/// when none are.
pub fn plotNets(e: *Editor, selected: bool) Allocator.Error!bool {
    const s = &e.sim;
    const a = e.frame.allocator();
    const h, _ = e.active().?;
    try highlight_cmd.follow(e);
    var nets: []const []const u8 = &.{};
    if (selected) nets = try highlight_cmd.pointed(e, a, h);
    var names: std.ArrayList([]const u8) = .empty;
    if (nets.len == 0) if (sim_follow.bench(e) != null) { // of every level, by their full names
        for (e.hl.list()) |k| if (k[0] != '/') try names.append(a, k);
    } else {
        nets = try highlight_cmd.localNames(e, a);
    };
    for (nets) |n| try names.append(a, try props_op.netOf(e, a, n) orelse n);
    if (names.items.len == 0) {
        try e.say(if (selected) "select a net to plot" else "highlight a net to plot (K)");
        return true;
    }
    if (s.waves_job == null) try waves.openJob(e);
    if (s.plots.items.len == 0) return true; // said why
    s.rv.tab = .waves;
    try waves.showResults(e);
    const at = curvesOf(s, names.items) orelse {
        try e.say(NO_CURVES);
        return true;
    };
    if (at != s.plot) try waves.pickPlot(e, at);
    const p = &s.plots.items[s.plot];
    var done: std.ArrayList(u8) = .empty;
    var missing: std.ArrayList(u8) = .empty;
    for (names.items) |net| {
        const v = p.findSignal(.v, net);
        const to = if (v == null) &missing else &done;
        try to.print(a, "{s}{s}", .{ if (to.items.len > 0) ", " else "", net });
        if (v) |k| if (k > 0) try add(e, p.vars[k].name, false);
    }
    const lacks = "not in these waves: ";
    if (missing.items.len == 0) {
        try e.sayf("plotted {s}", .{done.items});
    } else if (done.items.len == 0) {
        try e.sayf(lacks ++ "{s}", .{missing.items});
    } else try e.sayf("plotted {s}; " ++ lacks ++ "{s}", .{ done.items, missing.items });
    return true;
}

/// The plot with curves that has the most of `nets`, the one shown when no other has more; null:
/// the file holds single points alone.
fn curvesOf(s: *const sim_state.Sim, nets: []const []const u8) ?usize {
    var best: ?usize = null;
    var most: usize = 0;
    for (s.plots.items, 0..) |*p, i| {
        if (p.n < 2) continue;
        var n: usize = 0;
        for (nets) |net| n += @intFromBool(p.findSignal(.v, net) != null);
        const better = best == null or n > most or (n == most and i == s.plot);
        if (better) best, most = .{ i, n };
    }
    return best;
}

/// `waves.external_viewer`: the raw file shown, or the picked job's, opens in the program the
/// desktop has for `.raw` files.
fn ownViewer(e: *Editor) Allocator.Error!void {
    if (e.sim.waves_job == null) try waves.openJob(e);
    const at = try waves.path(e, e.frame.allocator()) orelse return;
    var url: std.Io.Writer.Allocating = .init(e.gpa);
    errdefer url.deinit();
    const w = &url.writer;
    w.writeAll("file://") catch return error.OutOfMemory;
    std.Uri.Component.percentEncode(w, at, asIs) catch return error.OutOfMemory;
    try e.out.urls.append(e.gpa, try url.toOwnedSlice());
    try e.sayf("opening {s} with your desktop's program for .raw files; if nothing opens, give " ++
        "them one in the desktop's settings", .{std.fs.path.basename(at)});
}

/// What a file's URL holds as it is.
fn asIs(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "/-._~", c) != null;
}

test "the samples in view are saved, a name with a comma quoted" {
    const t = std.testing;
    const raw = "Title: t\nDate: d\nPlotname: Transient Analysis\nFlags: real\n" ++
        "No. Variables: 3\nNo. Points: 3\nVariables:\n\t0\ttime\ttime\n" ++
        "\t1\tv(a,b)\tvoltage\n\t2\tv(c)\tvoltage\nValues:\n 0\t0.0\n\t0.0\n\t1.0\n" ++
        " 1\t1.0e-3\n\t0.5\n\t2.0\n 2\t2.0e-3\n\t1.0\n\t3.0\n";
    var diag: wave.Diag = .init(t.allocator);
    var plots = try wave.parseRaw(t.allocator, raw, &diag);
    defer wave.freePlots(t.allocator, &plots);
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try table(&out.writer, &plots.items[0], &.{ 2, 1 }, .{ 0.5e-3, 1 });
    try t.expectEqualStrings("time,v(c),\"v(a,b)\"\n1e-3,2e0,5e-1\n2e-3,3e0,1e0\n", out.written());
}
