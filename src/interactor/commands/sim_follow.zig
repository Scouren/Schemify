//! Whose results the pane shows: the bench's in front, at the bottom of the open hierarchy. When
//! another bench comes to the front the run, the job and the waves last looked at of it show again
//! (`Sim.looks`), else its run of this session, else its newest saved run (`.schemify/runs/<hex>/`
//! with a matching `bench` sidecar), so a project opened tomorrow reads what was simulated today. A
//! cell opened on its own leaves the pane as it is: it may be one of
//! the bench's. `results.history` lists the saved runs, `results.hist.<i>` loads one.
//!
//! Disk reads happen when the bench in front changes, a run ends or the person asks, never in an
//! idle frame. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const platform = @import("../platform/platform.zig");
const run_entity = @import("../../entity/run/run.zig");
const spines = @import("../spines/spines.zig");
const ed = @import("editor.zig");
const net_elab = @import("net_elab.zig");
const node_id = @import("node_id.zig");
const results_cmd = @import("results_cmd.zig");
const sim_keep = @import("sim_keep.zig");
const waves = @import("waves.zig");
const rs = @import("results_state.zig");
const Editor = ed.Editor;
const DocHandle = doc.open.DocHandle;
const L = run_entity.limits;
const fs = platform.fs;

/// The bench at the bottom of the tab in front, whatever level is shown; null for a cell's tab.
pub fn bench(e: *const Editor) ?DocHandle {
    const levels = net_elab.stack(e);
    if (levels.len == 0) return null;
    const h = levels[0].doc;
    const d = e.project.doc(h) orelse return null;
    return if (d.kind == .shbench) h else null;
}

/// One frame: another bench in front brings its results. Whether anything shown changed.
pub fn step(e: *Editor) Allocator.Error!bool {
    const s = &e.sim;
    const h = bench(e) orelse return false;
    const ctx = s.ctx orelse return false;
    if (s.front) |f| if (f.eql(h)) return false;
    try keepLook(e, ctx.gpa);
    s.front = h;
    s.runs +%= 1; // other tables are shown
    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena.deinit();
    s.front_name.clearRetainingCapacity();
    try s.front_name.appendSlice(ctx.gpa, try nameOf(e, arena.allocator(), h));
    s.rv.dropLoaded(ctx.gpa);
    waves.clear(s, ctx.gpa);
    s.wv.whole();
    s.selected = 0;
    s.note = "";
    try refresh(e);
    if (!try lookAgain(e, ctx.gpa, h)) {
        if (!s.ownRun() and s.rv.history.items.len > 0) _ = try load(e, 0);
    }
    try show(e);
    return true;
}

/// Keeps how the results shown are looked at, for when their bench is in front again.
fn keepLook(e: *Editor, gpa: Allocator) Allocator.Error!void {
    const s = &e.sim;
    var i = s.looks.items.len;
    while (i > 0) { // those of closed benches go
        i -= 1;
        if (e.project.doc(s.looks.items[i].bench) != null) continue;
        s.looks.items[i].deinit(gpa);
        _ = s.looks.swapRemove(i);
    }
    const front = s.front orelse return;
    const t = s.view() orelse return;
    if (e.project.doc(front) == null) return;
    try s.looks.ensureUnusedCapacity(gpa, 1);
    var wv = try s.wv.copy(gpa);
    errdefer wv.deinit(gpa);
    const dir = try gpa.dupe(u8, t.dir);
    s.looks.appendAssumeCapacity(.{ .bench = front, .dir = dir, .job = s.selected, .wv = wv });
}

/// Shows the run and the job of bench `h` that were last looked at, as they were; false when they
/// were not or that run is gone.
fn lookAgain(e: *Editor, gpa: Allocator, h: DocHandle) Allocator.Error!bool {
    const s = &e.sim;
    const i = for (s.looks.items, 0..) |l, i| {
        if (l.bench.eql(h)) break i;
    } else return false;
    var look = s.looks.swapRemove(i);
    defer look.deinit(gpa);
    s.selected = look.job;
    const own = s.ownRun() and std.mem.eql(u8, s.run.?.runner.cfg.dir, look.dir);
    const found = own or for (s.rv.history.items, 0..) |r, k| {
        if (std.mem.eql(u8, r.dir, look.dir)) break try load(e, @intCast(k));
    } else false;
    if (!found or s.selected >= s.view().?.jobs.len()) s.selected = 0;
    if (found) std.mem.swap(@TypeOf(s.wv), &s.wv, &look.wv);
    return found;
}

/// The name the runs of bench `h` are saved under: `lib:dir/stem`, else the file's stem.
pub fn nameOf(e: *Editor, a: Allocator, h: DocHandle) Allocator.Error![]const u8 {
    const path = e.session.docs.pathOf(h) orelse return "bench";
    const dirs = try a.dupe(?[]const u8, e.session.lib_dir.items);
    if (try spines.open.benchName(a, &e.project, dirs, path)) |n| return n;
    return a.dupe(u8, std.fs.path.stem(path));
}

/// Another run or job is shown: what the pane reads of it, and the values on the schematic.
fn show(e: *Editor) Allocator.Error!void {
    e.sim.epoch +%= 1;
    e.flags.ui_stale = true;
    try results_cmd.readJob(e);
}

/// `results.history` lists the earlier runs; `results.hist.<i>` loads one; `results.hist.now`
/// goes back to this session's run.
pub fn history(e: *Editor, node: []const u8) Allocator.Error!void {
    const s = &e.sim;
    const word = node_id.afterLast(node, '.');
    for ([_][]const u8{ "results.hist.kept.", "results.hist.stop." }, 0..) |head, k| {
        if (!std.mem.startsWith(u8, node, head)) continue;
        const i = std.fmt.parseInt(usize, word, 10) catch return;
        return if (k == 0) sim_keep.pick(e, i) else sim_keep.stop(e, i);
    }
    if (std.mem.eql(u8, word, "now")) {
        const ctx = s.ctx orelse return;
        if (s.rv.loaded != null) s.runs +%= 1;
        s.rv.dropLoaded(ctx.gpa);
        waves.clear(s, ctx.gpa);
        s.selected = 0;
    } else if (std.fmt.parseInt(u32, word, 10)) |i| {
        if (i >= s.rv.history.items.len) return e.say("results.history: no such run");
        if (!try load(e, i)) return;
        try e.sayf("results of {s}", .{s.rv.history.items[i].label});
    } else |_| {
        try refresh(e);
        try sim_keep.refresh(e);
        const n = s.rv.history.items.len;
        if (s.front == null) return e.say("open a bench to see its runs");
        const name = short(s.front_name.items);
        if (n == 0) return e.sayf("{s} has no earlier run", .{name});
        return e.sayf("{d} earlier run{s} of {s}", .{ n, if (n == 1) "" else "s", name });
    }
    try show(e);
}

/// Bench `name` as a person says it: without its library.
pub fn short(name: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, name, ':')) |i| name[i + 1 ..] else name;
}

/// Whether runs saved as `x` and as `y` are of one bench. The name has the library only while the
/// index knows it, which is not from the start: a name without one is any library's.
fn sameBench(x: []const u8, y: []const u8) bool {
    if (std.mem.eql(u8, x, y)) return true;
    const both = std.mem.indexOfScalar(u8, x, ':') != null and
        std.mem.indexOfScalar(u8, y, ':') != null;
    return !both and std.mem.eql(u8, short(x), short(y));
}

/// Lists the earlier saved runs of the bench in front (newest first, at most `HISTORY_MAX`, not
/// this session's own).
pub fn refresh(e: *Editor) Allocator.Error!void {
    const s = &e.sim;
    const ctx = s.ctx orelse return;
    const rv = &s.rv;
    assert(rv.history.items.len <= rs.HISTORY_MAX);
    rv.history.clearRetainingCapacity();
    var keep = rv.arena.promote(ctx.gpa);
    _ = keep.reset(.retain_capacity);
    defer rv.arena = keep.state;
    if (s.front_name.items.len == 0) return;
    var scratch: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const runs = try std.fmt.allocPrint(a, "{s}/.schemify/runs", .{e.session.root});
    const Found = struct { dir: []const u8, time: u64 };
    var found: std.ArrayList(Found) = .empty;
    const own = if (s.ownRun()) s.run.?.runner.cfg.dir else "";
    for (try fs.children(ctx.io, a, runs)) |name| {
        const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ runs, name });
        const res = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, L.RESULTS });
        const time = fs.mtimeUnixS(ctx.io, res) orelse continue; // running, or not read yet
        if (std.mem.eql(u8, dir, own)) continue;
        const side = try std.fmt.allocPrint(a, "{s}/bench", .{dir});
        const of = switch (try fs.read(ctx.io, a, side)) {
            .ok => |b| std.mem.trim(u8, b, " \t\r\n"),
            .err => continue,
        };
        if (sameBench(of, s.front_name.items)) try found.append(a, .{ .dir = dir, .time = time });
    }
    std.mem.sort(Found, found.items, {}, struct {
        fn newer(_: void, x: Found, y: Found) bool {
            return x.time > y.time;
        }
    }.newer);
    const zone: platform.local_time.Zone = .read(ctx.io, a, ctx.environ);
    const ka = keep.allocator();
    for (found.items[0..@min(found.items.len, rs.HISTORY_MAX)]) |f| {
        const when = try zone.stamp(a, f.time);
        const staged = if (std.mem.endsWith(u8, f.dir, L.STAGED_DIR)) " (staged edits)" else "";
        const label = try std.fmt.allocPrint(ka, "{s}{s}", .{ when, staged });
        try rv.history.append(ctx.gpa, .{ .dir = try ka.dupe(u8, f.dir), .label = label });
    }
    const l = &(rv.loaded orelse return);
    for (rv.history.items, 0..) |h, i| {
        if (std.mem.eql(u8, h.dir, l.dir)) rv.loaded_ix = @intCast(i);
    }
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
            try e.sayf("results: {s}", .{m});
            return false;
        },
    };
    const got = switch (try rs.read(ctx.gpa, a, bytes)) {
        .ok => |x| x,
        .err => |m| {
            try e.sayf("results: {s}: {s}", .{ path, m });
            return false;
        },
    };
    s.rv.dropLoaded(ctx.gpa);
    s.rv.loaded = .{ .dir = try ctx.gpa.dupe(u8, dir), .jobs = got.jobs, .results = got.results };
    s.rv.loaded_ix = i;
    s.runs +%= 1;
    s.generation = e.generation;
    s.selected = if (s.selected < got.jobs.len()) s.selected else 0;
    waves.clear(s, ctx.gpa);
    return true;
}

test "a run saved before the index knew the library is still its bench's" {
    const t = std.testing;
    try t.expect(sameBench("tb", "cells:tb") and sameBench("cells:tb", "cells:tb"));
    try t.expect(!sameBench("a:tb", "b:tb") and !sameBench("tb", "cells:tb2"));
    try t.expectEqualStrings("dir/tb", short("cells:dir/tb"));
}
