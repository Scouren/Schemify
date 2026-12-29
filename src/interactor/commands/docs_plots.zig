//! The graphs of the docs page: each ```` ```plot ```` fence of the shown cell's page holds one
//! calculator expression (`db(v(out))`), evaluated here over the results the Results pane shows, a
//! curve per finished job, named by what tells the jobs apart. The page's presenter splits its text
//! with the same `splitPlots`, so graph `i` of the page is `State.plots[i]`; the window draws them
//! as it draws the waves.
//!
//! Built again when the page, its text, or the run shown changed, never while a run goes on.
//! Allocation failure is the only error; what cannot be drawn says why (`Plot.why`).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const expr = @import("../../entity/expr/expr.zig");
const platform = @import("../platform/platform.zig");
const run_entity = @import("../../entity/run/run.zig");
const wave = @import("../../entity/wave/wave.zig");
const ed = @import("editor.zig");
const docs_cmd = @import("docs_cmd.zig");
const props_op = @import("props_op.zig");
const rs = @import("results_state.zig");
const work_cmd = @import("work_cmd.zig");
const Editor = ed.Editor;

/// Graphs a page draws at most (as many as the window has pictures for), and jobs in one.
pub const PLOTS_MAX = 8;
const JOBS_MAX = 16;

/// Shown for a graph with no results to draw.
pub const NO_RESULTS = "no results yet: simulate the bench to fill this graph";

/// One graph: its data, a column of x and one of y, a sweep step per job, and the jobs when there
/// are several; or why it has none.
pub const Plot = struct {
    data: ?wave.RawPlot = null,
    runs: []const wave.Run = &.{},
    why: []const u8 = "",
};

const Key = struct { doc: doc.open.DocHandle, text: u32, run: u32, done: u32 };

pub const State = struct {
    plots: std.ArrayList(Plot) = .empty,
    /// The plots' reasons, and what the plots were built from.
    arena: std.heap.ArenaAllocator.State = .{},
    key: ?Key = null,
    /// Counts the builds: the window draws a picture once for each.
    epoch: u32 = 0,

    /// Frees the graphs.
    pub fn deinit(s: *State, gpa: Allocator) void {
        s.drop(gpa);
        s.plots.deinit(gpa);
        s.arena.promote(gpa).deinit();
        s.* = undefined;
    }

    fn drop(s: *State, gpa: Allocator) void {
        for (s.plots.items) |*p| if (p.data) |*d| d.deinit(gpa);
        s.plots.clearRetainingCapacity();
    }
};

/// One piece of a prose source after `splitPlots`.
pub const Segment = union(enum) { prose: []const u8, plot: []const u8 };

/// Builds the graphs of the page on screen again when something they show changed.
pub fn step(e: *Editor) Allocator.Error!void {
    const s = &e.plots;
    const h, _ = e.active() orelse return;
    if (!work_cmd.onScreen(e, .docs) or e.sim.running) return;
    var done: u32 = 0;
    if (e.sim.view()) |v| for (v.jobs.state.items) |st| {
        done += @intFromBool(st == .done);
    };
    const key: Key = .{ .doc = h, .text = e.generation, .run = e.sim.runs, .done = done };
    if (s.key != null and std.meta.eql(s.key.?, key)) return;
    s.key = key;
    s.drop(e.gpa);
    const d = e.project.doc(h) orelse return;
    var kept = s.arena.promote(e.gpa);
    _ = kept.reset(.retain_capacity);
    defer s.arena = kept.state;
    var scratch: std.heap.ArenaAllocator = .init(e.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var files: ?Files = null;
    defer if (files) |*f| wave.freePlots(e.gpa, &f.plots);
    for (d.doc_blocks.items(.kind), 0..) |kind, row| {
        if (kind != .prose) continue;
        for (try splitPlots(a, try docs_cmd.proseText(a, d, @intCast(row)))) |part| {
            if (part != .plot or s.plots.items.len == PLOTS_MAX) continue;
            if (files == null) files = try read(e, a);
            const p = try plotOf(e.gpa, kept.allocator(), a, part.plot, &files.?);
            s.plots.append(e.gpa, p) catch |err| {
                if (p.data) |x| {
                    var own = x;
                    own.deinit(e.gpa);
                }
                return err;
            };
        }
    }
    s.epoch +%= 1;
    e.flags.ui_stale = true;
}

/// The plots of raw files, one after the other: file `i` ends before `ends[i]` and is of the job
/// `names[i]` (none: there is one).
const Files = struct {
    plots: std.ArrayList(wave.RawPlot) = .empty,
    ends: std.ArrayList(u32) = .empty,
    names: []const []const u8 = &.{},

    /// Adds raw file `bytes`; false when it does not read. The ends are in `a`.
    fn add(f: *Files, gpa: Allocator, a: Allocator, bytes: []const u8) Allocator.Error!bool {
        var diag: wave.Diag = .init(a);
        var plots = wave.parseRaw(gpa, bytes, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        errdefer wave.freePlots(gpa, &plots);
        try f.ends.ensureUnusedCapacity(a, 1);
        try f.plots.appendSlice(gpa, plots.items);
        plots.clearAndFree(gpa); // the plots are `f`'s now
        f.ends.appendAssumeCapacity(@intCast(f.plots.items.len));
        return true;
    }
};

/// The raw files of the finished jobs shown, the picked job's among them; none when the page's
/// cell is not of their bench. The plots are in `e.gpa`.
fn read(e: *Editor, a: Allocator) Allocator.Error!Files {
    var out: Files = .{};
    const v = e.sim.view() orelse return out;
    const ctx = e.sim.ctx orelse return out;
    if ((try props_op.places(e, a)).len == 0) return out;
    errdefer wave.freePlots(e.gpa, &out.plots);
    const names: []const []const u8 = if (v.live)
        e.sim.run.?.runner.cfg.sim.raw
    else
        &.{run_entity.limits.RAW};
    const n = v.jobs.len();
    var jobs: std.ArrayList(u32) = .empty;
    for (0..n) |j| {
        const room = JOBS_MAX - out.ends.items.len;
        if (room == 0) break;
        if (room == 1 and j < e.sim.selected) continue; // the picked one's
        if (v.jobs.state.items[j] != .done) continue;
        for (names) |name| {
            const path = try std.fmt.allocPrint(a, "{s}/{d}/{s}", .{ v.dir, j, name });
            switch (try platform.fs.read(ctx.io, a, path)) {
                .ok => |bytes| if (try out.add(e.gpa, a, bytes)) {
                    try jobs.append(a, @intCast(j));
                    break;
                },
                .err => {},
            }
        }
    }
    if (jobs.items.len > 1) out.names = try namesOf(a, v, jobs.items);
    return out;
}

/// What tells each of `jobs` of `t` from the others (`ff`, `sch tt`, `r=1k`), in `a`.
// tidy: allow-fn(allocation-in-loop) a few words for each of at most `JOBS_MAX` jobs
fn namesOf(a: Allocator, t: rs.Tables, jobs: []const u32) Allocator.Error![]const []const u8 {
    assert(jobs.len > 1);
    const out = try a.alloc([]const u8, jobs.len);
    @memset(out, "");
    const texts = try a.alloc([]const u8, jobs.len);
    for (std.enums.values(rs.Key)) |key| {
        var differ = false;
        for (texts, jobs) |*x, j| {
            x.* = std.mem.trimStart(u8, try rs.keyText(a, t, j, key) orelse "-", " ");
            differ = differ or !std.mem.eql(u8, x.*, texts[0]);
        }
        if (differ) for (out, texts) |*o, x| {
            o.* = try std.mem.join(a, if (o.len > 0) " " else "", &.{ o.*, x });
        };
    }
    return out;
}

/// The curves of one graph, one after the other: their x starts again with each job.
const Curves = struct {
    a: Allocator,
    x: std.ArrayList(f64) = .empty,
    re: std.ArrayList(f64) = .empty,
    im: std.ArrayList(f64) = .empty,
    runs: std.ArrayList(wave.Run) = .empty,
    axis: wave.Variable = .{ .name = "", .kind = .other },
    why: []const u8 = "",

    /// Adds what `prog` is over `p` of the run `name`; false when that is no curve, and why.
    fn add(
        c: *Curves,
        prog: *const expr.Program,
        p: *const wave.RawPlot,
        name: []const u8,
        diag: *expr.Diag,
    ) Allocator.Error!bool {
        var s: expr.Scratch = .init(c.a);
        const r = wave.calc.eval(prog, p, null, wave.calc.NoIdents{}, &s, diag) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Expr => {
                    c.why = diag.msg;
                    return false;
                },
            };
        if (r != .column or r.column.re.len < 2) {
            c.why = "a number, not a curve: a var or an output shows it";
            return false;
        }
        const y = r.column;
        const x = if (y.axis) |own| own.x else p.col(0);
        const mixed = c.x.items.len > 0 and (y.im.len > 0) != (c.im.items.len > 0);
        if (x.len != y.re.len or mixed) return false;
        if (y.axis == null) c.axis = p.vars[0];
        try c.runs.append(c.a, .{ .name = name, .from = @intCast(c.x.items.len) });
        try c.x.appendSlice(c.a, x);
        try c.re.appendSlice(c.a, y.re);
        try c.im.appendSlice(c.a, y.im);
        return true;
    }

    /// The curves as a plot of `name` over their axis.
    fn plot(c: *Curves, gpa: Allocator, name: []const u8) Allocator.Error!Plot {
        const vars = [2]wave.Variable{ c.axis, .{ .name = name, .kind = .other } };
        const both = try std.mem.concat(gpa, f64, &.{ c.x.items, c.re.items });
        const zero = try c.a.alloc(f64, c.im.items.len);
        @memset(zero, 0);
        const im = std.mem.concat(gpa, f64, &.{ zero, c.im.items }) catch |err| {
            gpa.free(both);
            return err;
        };
        var wd: wave.Diag = .init(c.a);
        const data = wave.RawPlot.fromColumns(gpa, "", &vars, both, im, &wd) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .why = "the results do not read" },
            };
        return .{ .data = data };
    }
};

/// Expression `src` over each of `files`, on its last plot that has the signals; the reason lives
/// in `kept`.
fn plotOf(
    gpa: Allocator,
    kept: Allocator,
    a: Allocator,
    src: []const u8,
    files: *const Files,
) Allocator.Error!Plot {
    if (files.ends.items.len == 0) return .{ .why = NO_RESULTS };
    var diag: expr.Diag = .init(a);
    var prog = expr.Program.compile(gpa, src, .calc, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Expr => return .{ .why = try kept.dupe(u8, diag.msg) },
    };
    defer prog.deinit(gpa);
    var c: Curves = .{ .a = a };
    var from: u32 = 0;
    for (files.ends.items, 0..) |end, i| {
        const name = if (files.names.len > 0) try kept.dupe(u8, files.names[i]) else "";
        var k = end;
        while (k > from) : (k -= 1) {
            if (try c.add(&prog, &files.plots.items[k - 1], name, &diag)) break;
        }
        from = end;
    }
    if (c.x.items.len == 0) return .{ .why = try kept.dupe(u8, c.why) };
    const runs = if (files.names.len > 0) try kept.dupe(wave.Run, c.runs.items) else &.{};
    var out = try c.plot(gpa, src);
    out.runs = runs;
    return out;
}

/// Splits `src` at ```` ```plot ```` fences, so the page puts a graph where the fence is and
/// renders the text around it as prose. An unclosed fence runs to the end; whitespace-only prose
/// between fences is dropped.
pub fn splitPlots(a: Allocator, src: []const u8) Allocator.Error![]const Segment {
    assert(src.len < 1 << 24);
    var out: std.ArrayList(Segment) = .empty;
    var from: usize = 0;
    var at: usize = 0;
    var fence: ?struct { plot: bool, body: usize } = null;
    while (at < src.len) {
        const start = at;
        const nl = std.mem.indexOfScalarPos(u8, src, at, '\n');
        at = if (nl) |i| i + 1 else src.len;
        const t = std.mem.trim(u8, src[start..at], " \t\r\n");
        const is_fence = std.mem.startsWith(u8, t, "```") or std.mem.startsWith(u8, t, "~~~");
        if (fence) |f| {
            if (!is_fence) continue;
            if (f.plot) {
                try out.append(a, .{ .plot = std.mem.trim(u8, src[f.body..start], " \t\r\n") });
                from = at;
            }
            fence = null;
        } else if (is_fence) {
            const plot = std.mem.eql(u8, std.mem.trim(u8, t[3..], " \t"), "plot");
            if (plot) try pushProse(a, &out, src[from..start]);
            fence = .{ .plot = plot, .body = at };
        }
    }
    if (fence) |f| if (f.plot) {
        try out.append(a, .{ .plot = std.mem.trim(u8, src[f.body..], " \t\r\n") });
        from = src.len;
    };
    try pushProse(a, &out, src[from..]);
    return out.items;
}

fn pushProse(a: Allocator, out: *std.ArrayList(Segment), s: []const u8) Allocator.Error!void {
    if (std.mem.trim(u8, s, " \t\r\n").len > 0) try out.append(a, .{ .prose = s });
}

test "plots split the prose around them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const parts = try splitPlots(arena.allocator(), "# T\n\n```plot\nv(out)\n```\nafter\n");
    try std.testing.expectEqual(@as(usize, 3), parts.len);
    try std.testing.expectEqualStrings("v(out)", parts[1].plot);
    try std.testing.expectEqualStrings("after\n", parts[2].prose);
    const open = try splitPlots(arena.allocator(), "x\n```plot\nv(a)");
    try std.testing.expectEqualStrings("v(a)", open[1].plot);
    try std.testing.expectEqual(@as(usize, 0), (try splitPlots(arena.allocator(), "  \n")).len);
}

test "a graph is a curve per job; an unknown signal says so" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "Title: t\nDate: d\nPlotname: Transient Analysis\nFlags: real\n" ++
        "No. Variables: 2\nNo. Points: 3\nVariables:\n\t0\ttime\ttime\n" ++
        "\t1\tv(out)\tvoltage\nValues:\n 0\t0.0\n\t0.0\n 1\t1.0\n\t0.5\n 2\t2.0\n\t1.0\n";
    var files: Files = .{};
    defer wave.freePlots(t.allocator, &files.plots);
    for (0..2) |_| try t.expect(try files.add(t.allocator, a, raw));
    var p = try plotOf(t.allocator, a, a, "2*v(out)", &files);
    defer p.data.?.deinit(t.allocator);
    try t.expectEqual(2, p.data.?.steps.len);
    try t.expectEqual(6, p.data.?.n);
    try t.expectEqual(1, p.data.?.col(1)[1]);
    try t.expectEqual(0, p.runs.len); // nothing tells the two apart
    files.names = &.{ "ff", "tt" };
    var q = try plotOf(t.allocator, a, a, "v(out)", &files);
    defer q.data.?.deinit(t.allocator);
    try t.expectEqualDeep(wave.Run{ .name = "tt", .from = 3 }, q.runs[1]);
    const none = try plotOf(t.allocator, a, a, "v(nope)", &files);
    try t.expect(none.data == null and std.mem.indexOf(u8, none.why, "nope") != null);
}
