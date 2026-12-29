//! The operating point the properties form shows of a MOS instance: the device's values in the
//! selected job of the run the Results pane shows, as `waves.op` reads them (`run.op_point`). The
//! job's raw file is read once and kept until another run or job is selected. A saved run names
//! its devices by the design as it is now and the simulator its directory says it ran with.
//!
//! The paths in a job go through the bench's instances: the shown cell is found under the bench by
//! the tab's own stack, else by walking the bench's cells. Allocation failure is the only error; a
//! file that cannot be read or a design that no longer netlists shows nothing.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const platform = @import("../platform/platform.zig");
const router = @import("../../router/dialog.zig");
const run_entity = @import("../../entity/run/run.zig");
const run_mod = @import("../run/run.zig");
const wave = @import("../../entity/wave/wave.zig");
const ed = @import("editor.zig");
const elab_step = @import("elab_step.zig");
const eval_text = @import("eval_text.zig");
const highlight_cmd = @import("highlight_cmd.zig");
const net_elab = @import("net_elab.zig");
const Editor = ed.Editor;
const Line = router.form.Line;
const Key = router.form.OpKey;
const op_point = run_mod.op_point;

/// The largest raw file read.
const RAW_MAX = 64 << 20;
/// Places of a cell looked for under a bench, and instances looked at for them.
const PLACES_MAX = 256;
const WALK_MAX = 1 << 16;

/// The job last read.
pub const State = struct {
    arena: std.heap.ArenaAllocator.State = .{},
    key: Key = .{},
    job: ?op_point.Job = null,
    /// The job written on the schematic (`op_marks.zig`).
    drawn: Key = .{},

    /// Frees the job.
    pub fn deinit(s: *State, gpa: Allocator) void {
        s.arena.promote(gpa).deinit();
        s.* = undefined;
    }
};

/// What the form shows.
pub const Read = struct {
    /// Which device in which job ("" : there is no operating point of it).
    head: []const u8 = "",
    /// What to know of it: its cell stands in several places, or was edited since.
    note: []const u8 = "",
    lines: []const Line = &.{},
};

/// The job the operating point is of now.
pub fn keyOf(e: *const Editor) Key {
    const v = e.sim.view() orelse return .{};
    if (e.sim.selected >= v.jobs.len()) return .{};
    const done = v.jobs.state.items[e.sim.selected] == .done;
    return .{ .run = e.sim.runs, .job = e.sim.selected, .done = done };
}

/// The operating point of the job picked, read when it is another one; null when there is none.
pub fn jobOf(e: *Editor) Allocator.Error!?*const op_point.Job {
    const key = keyOf(e);
    if (!key.done) return null;
    if (!std.meta.eql(key, e.op.key)) try load(e, key);
    return if (e.op.job) |*j| j else null;
}

/// The operating point of instance `name` of the shown cell, in `s`.
pub fn read(e: *Editor, s: Allocator, name: []const u8) Allocator.Error!Read {
    if (name.len == 0) return .{};
    const job = try jobOf(e) orelse return .{};
    const at = try places(e, e.frame.allocator());
    var found: ?*const op_point.Row = null;
    var n: usize = 0;
    for (at) |place| {
        const row = rowAt(job, place, name) orelse continue;
        if (found == null) found = row;
        n += 1;
    }
    const row = found orelse return .{};
    assert(n > 0);
    assert(n <= at.len);
    var note: std.ArrayList(u8) = .empty;
    if (n > 1) try note.print(s, "The first of {d} places", .{n});
    if (e.generation != e.sim.generation) {
        const word = if (n > 1) ", before" else "Before";
        try note.print(s, "{s} the last edit", .{word});
    }
    const corner = if (row.corner) |c| try std.mem.concat(s, u8, &.{ c, ", " }) else "";
    return .{
        .head = try std.fmt.allocPrint(s, "{s}, {s}job {d}", .{ row.inst(), corner, row.job }),
        .note = note.items,
        .lines = try lines(s, &row.p),
    };
}

/// The device called `name` of the cell placed at `place` (`X1/X2`, "" the bench).
pub fn rowAt(job: *const op_point.Job, place: []const u8, name: []const u8) ?*const op_point.Row {
    assert(name.len > 0);
    for (job.rows) |*r| {
        const path = r.raw.path;
        const cell = if (place.len > 0) place.len + 1 else 0;
        if (path.len != cell + name.len) continue;
        if (cell > 0 and path[place.len] != '/') continue;
        if (!std.ascii.eqlIgnoreCase(path[0..place.len], place)) continue;
        if (std.ascii.eqlIgnoreCase(path[cell..], name)) return r;
    }
    return null;
}

/// Reads job `key` of the run shown.
fn load(e: *Editor, key: Key) Allocator.Error!void {
    assert(key.done);
    const st = &e.op;
    var kept = st.arena.promote(e.gpa);
    _ = kept.reset(.free_all);
    defer st.arena = kept.state;
    st.job = null;
    st.key = key;
    const ctx = e.sim.ctx orelse return;
    const v = e.sim.view() orelse return;
    var scratch: std.heap.ArenaAllocator = .init(e.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const dir = try std.fmt.allocPrint(a, "{s}/{d}", .{ v.dir, key.job });
    const sim: ?*const run_mod.SimDesc = if (v.live)
        e.sim.run.?.runner.cfg.sim
    else if (try run_mod.kept.readSpec(ctx.io, a, v.dir)) |spec| &spec.sim else null;
    const raws: []const []const u8 = if (sim) |x| x.raw else &.{run_entity.limits.RAW};
    const raw = for (raws) |name| {
        break try file(ctx, a, dir, name) orelse continue;
    } else return;
    var diag: wave.Diag = .init(a);
    var plots = wave.parseRaw(e.gpa, raw, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer wave.freePlots(e.gpa, &plots);
    const devices = if (sim) |x| try devicesOf(e, &scratch, v.jobs, key.job, x) else null;
    const k = kept.allocator();
    const corner = if (v.jobs.cornerOf(key.job)) |c| try k.dupe(u8, c) else null;
    const log = try file(ctx, a, dir, run_entity.limits.STDERR);
    const of: op_point.Job = .{ .job = key.job, .corner = corner };
    st.job = try op_point.collect(k, of, plots.items, if (devices) |*d| d else null, log);
}

/// File `name` of `dir`; null when it is not there or too large.
fn file(
    ctx: *const platform.Context,
    a: Allocator,
    dir: []const u8,
    name: []const u8,
) Allocator.Error!?[]const u8 {
    assert(dir.len > 0);
    const path = try std.fs.path.join(a, &.{ dir, name });
    const at = std.Io.Dir.cwd();
    return at.readFileAlloc(ctx.io, path, a, .limited(RAW_MAX)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

/// The run's devices by path, the job netlisted as it is now; null when it no longer is one.
fn devicesOf(
    e: *Editor,
    scratch: *std.heap.ArenaAllocator,
    jobs: *const run_entity.Jobs,
    job: u32,
    sim: *const run_mod.SimDesc,
) Allocator.Error!?run_mod.op_save.Devices {
    const bench = benchOf(e) orelse return null;
    if (e.project.doc(bench) == null) return null;
    const in: run_mod.prepare.Design = .{
        .project = &e.project,
        .top = bench,
        .env = e.sim.rig.env,
        .funcs = elab_step.funcsOf(e),
    };
    return run_mod.prepare.opDevices(e.gpa, scratch, in, jobs, job, sim) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return null;
    };
}

/// The bench of the results shown.
fn benchOf(e: *const Editor) ?doc.open.DocHandle {
    return if (e.sim.ownRun()) e.sim.bench else e.sim.front;
}

/// What the raw files of the bench call net `name` of the shown cell (its first place there), in
/// `a`; null when the bench does not hold the cell or has no such net.
pub fn netOf(e: *Editor, a: Allocator, name: []const u8) Allocator.Error!?[]const u8 {
    const bench = benchOf(e) orelse return null;
    const at = try places(e, a);
    if (at.len == 0) return null;
    const place = at[0];
    const path = try std.fmt.allocPrint(a, "{s}{s}/{s}", .{
        if (place.len > 0) "/" else "", place, name,
    });
    return highlight_cmd.emitted(e, a, bench, path);
}

/// Where the shown cell stands under the run's bench (`X1/X2`, "" the bench itself), the tab's own
/// place first when it was descended into from there.
pub fn places(e: *const Editor, a: Allocator) Allocator.Error![]const []const u8 {
    const bench = benchOf(e) orelse return &.{};
    const h, _ = e.active() orelse return &.{};
    if (h.eql(bench)) return a.dupe([]const u8, &.{""});
    const levels = net_elab.stack(e);
    if (levels.len > 1 and levels[0].doc.eql(bench)) {
        const path = try net_elab.levelPrefix(a, e);
        return a.dupe([]const u8, &.{path[1..]});
    }
    const d = e.project.doc(h) orelse return &.{};
    const row = elab.cells.rowOf(&e.project, d) orelse return &.{};
    return walk(a, &e.project, bench, row);
}

/// Every place of cell `row` under the open documents from `top` on, depth first.
fn walk(
    a: Allocator,
    p: *const doc.project.Project,
    top: doc.open.DocHandle,
    row: u32,
) Allocator.Error![]const []const u8 {
    const Level = struct { h: doc.open.DocHandle, path: []const u8, next: u32 = 0 };
    var stack: std.ArrayList(Level) = .empty;
    var out: std.ArrayList([]const u8) = .empty;
    try stack.append(a, .{ .h = top, .path = "" });
    var seen: usize = 0;
    while (stack.items.len > 0 and out.items.len < PLACES_MAX and seen < WALK_MAX) : (seen += 1) {
        const l = &stack.items[stack.items.len - 1];
        const d = p.doc(l.h) orelse return out.items;
        if (l.next >= d.instances.len) {
            _ = stack.pop();
            continue;
        }
        const i = l.next;
        l.next += 1;
        const ref = d.strings.get(d.instances.items(.cell)[i]);
        const cell = p.resolve(l.h, ref) catch continue;
        const name = d.strings.get(d.instances.items(.name)[i]);
        const path = if (l.path.len == 0) name else try std.mem.join(a, "/", &.{ l.path, name });
        if (cell == row) {
            try out.append(a, path);
            continue;
        }
        const below = p.openHandle(cell) orelse continue;
        if (stack.items.len < MAX_DEPTH) try stack.append(a, .{ .h = below, .path = path });
    }
    assert(out.items.len <= PLACES_MAX);
    return out.items;
}

/// Levels walked below a bench (xschem's, as a tab's).
const MAX_DEPTH = 40;

/// The values, three to a line of the form, then the region in words.
fn lines(s: Allocator, p: *const op_point.Point) Allocator.Error![]const Line {
    const shown = [_]struct { []const u8, ?f64, []const u8 }{
        .{ "id", p.get(.id), "A" },     .{ "gm", p.get(.gm), "S" },
        .{ "gm/id", p.gmId(), "" },     .{ "vgs", p.get(.vgs), "V" },
        .{ "vth", p.get(.vth), "V" },   .{ "vov", p.vov(), "V" },
        .{ "vds", p.get(.vds), "V" },   .{ "vdsat", p.get(.vdsat), "V" },
        .{ "margin", p.margin(), "V" },
    };
    comptime assert(shown.len % 3 == 0); // the region starts a line of its own
    const out = try s.alloc(Line, shown.len + 1);
    for (out[0..shown.len], shown) |*l, x| l.* = .{
        .name = x[0],
        .value = if (x[1]) |v| try eval_text.shown(s, .{ .num = v }, x[2]) else "-",
        // Out of saturation by this much: the one number a bias is wrong by.
        .tone = if (std.mem.eql(u8, x[0], "margin") and (x[1] orelse 0) < 0) .warn else null,
    };
    out[shown.len] = .{ .name = "region", .value = if (p.region()) |r| switch (r) {
        .sat => "saturation",
        .triode => "triode",
        .weak => "weak inversion",
        .cutoff => "cutoff",
    } else "-" };
    return out;
}
