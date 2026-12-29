//! `sim.optimize [<record>]`: the bench's `optimize` record on the frame-polled runner
//! `sim_cmd.zig` drives for Simulate. The run starts with no jobs; each frame the optimizer
//! (`run_entity.OptRun`, ask -> jobs -> tell) pushes one candidate's jobs when the last one
//! finished, and the run is done when the budget is spent. The best point becomes one staged edit
//! on the bench, `set_field var <name> 1 <value>` per varied var, for the person to accept or
//! reject.
//!
//! the Zig bench has none. The `results.best.<j>` row of the Results pane is not wired to the
//! optimizer yet. Allocation failure is the only error; a refusal is the status line.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const run_entity = @import("../../entity/run/run.zig");
const wave = @import("../../entity/wave/wave.zig");
const ed = @import("editor.zig");
const apply = @import("apply.zig");
const stage_port = @import("stage_port.zig");
const sim_state = @import("sim_state.zig");
const Editor = ed.Editor;
const Sim = sim_state.Sim;

/// Frees the optimizer; call it before the run it borrows names from.
pub fn clear(s: *Sim, gpa: Allocator) void {
    if (s.opt) |*o| o.deinit(gpa);
    s.opt = null;
    s.opt_name = "";
    assert(s.opt == null);
}

/// Binds record `arg` (empty: the bench's first) of the started run's plan to an optimizer.
/// Null when bound, else why not (in `a`, the run's arena, which also keeps the record's name).
pub fn begin(e: *Editor, a: Allocator, arg: []const u8) Allocator.Error!?[]const u8 {
    const s = &e.sim;
    const r = &s.run.?;
    const word = std.mem.trim(u8, arg, " \t\r\n");
    const name = if (word.len > 0) word else if (r.plan.optimizes.len > 0)
        r.plan.optimizes[0].name
    else
        return "this bench has no optimizer: its Settings add one";
    var perr: run_entity.PlanError = .{};
    const gpa = s.ctx.?.gpa;
    const o = run_entity.OptRun.init(gpa, a, &r.plan, name, .{}, &perr) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Plan => return try std.fmt.allocPrint(a, "{s}: {s}", .{ perr.record, perr.detail }),
    };
    s.opt = o;
    s.opt_name = name;
    assert(s.opt != null);
    return null;
}

/// Whether the optimizer is spent (true with none): the run is done only when its jobs are
/// and this is.
pub fn done(s: *const Sim) bool {
    const o = s.opt orelse return true;
    return o.done();
}

/// Frame step 17's optimizer part: tells the finished candidate and pushes the next one's
/// jobs, returned for the caller to prepare at once. A failure ends the search (`abandon`).
pub fn step(e: *Editor) Allocator.Error!?[2]u32 {
    assert(e.sim.running);
    const s = &e.sim;
    const o = &(s.opt orelse return null);
    const r = &s.run.?;
    const gpa = s.ctx.?.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var perr: run_entity.PlanError = .{};
    const told = o.opt.evaluationCount();
    const c = o.step(.{
        .gpa = gpa,
        .a = arena.allocator(),
        .plan = &r.plan,
        .jobs = &r.jobs,
        .err = &perr,
    }, &r.results) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Plan => {
            try e.sayf("optimize: {s}: {s}", .{ perr.record, perr.detail });
            try abandon(e);
            return null;
        },
    };
    if (o.opt.evaluationCount() != told) {
        var buf: [160]u8 = undefined;
        try e.say(summary(s, &buf).?);
    }
    return c;
}

/// The search stops (a cancel, or a failure): nothing is staged, the optimizer goes, and the
/// run's own cancel ends its jobs.
pub fn abandon(e: *Editor) Allocator.Error!void {
    const s = &e.sim;
    if (s.opt == null) return;
    clear(s, s.ctx.?.gpa);
    s.cancel = true;
    assert(s.opt == null);
}

/// `optimize <name>: <n> evaluation(s), best score <x>` while an optimizer is bound, else null.
pub fn summary(s: *const Sim, buf: []u8) ?[]const u8 {
    const o = s.opt orelse return null;
    var si: [wave.si_max]u8 = undefined;
    const top = if (o.opt.best()) |b| wave.formatSi(&si, b.score, 4) else "-";
    return std.fmt.bufPrint(buf, "optimize {s}: {d} evaluation(s), best score {s}", .{
        s.opt_name, o.opt.evaluationCount(), top,
    }) catch buf[0..0];
}

/// Stages the best point on the bench: one `set_field var` per varied var, labelled
/// `optimize <name>: best of <n> evaluations`; the status says how it went.
pub fn stageBest(e: *Editor) Allocator.Error!void {
    assert(!e.sim.running);
    const s = &e.sim;
    const o = &(s.opt orelse return);
    const b = o.opt.best() orelse return;
    if (b.score >= std.math.floatMax(f64)) return e.say("optimize: no candidate measured");
    const bench = s.bench orelse return;
    const path = e.session.docs.pathOf(bench) orelse return;
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var ops: std.Io.Writer.Allocating = .init(a);
    var msg: std.Io.Writer.Allocating = .init(a);
    for (o.opt.params, b.params) |p, v| {
        const text = try run_entity.num.numText(a, v);
        ops.writer.print("set_field var {s} 1 {s}\n", .{ p.name, text }) catch
            return error.OutOfMemory;
        msg.writer.print(" {s}={s}", .{ p.name, text }) catch return error.OutOfMemory;
    }
    const label = try std.fmt.allocPrint(a, "optimize {s}: best of {d} evaluations", .{
        s.opt_name, o.opt.evaluationCount(),
    });
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(e.gpa);
    if (try stage_port.stage(e, &reqs, a, path, ops.written(), label)) |why| {
        return e.sayf("{s}: nothing staged: {s}", .{ label, why });
    }
    try e.sayf("{s}: staged{s} (accept or reject it)", .{ label, msg.written() });
}

/// The best point's row for the Results pane: its first job and the key text
/// `<name>: score <x> at <var>=<value>...` in `buf` (null when `buf` is short). Null without an
/// optimizer, before a candidate was told, or when its job is not in the run.
pub const Best = struct { job: u32, key: []const u8 };

/// See `Best`.
pub fn best(s: *const Sim, buf: []u8) ?Best {
    const o = &(s.opt orelse return null);
    const b = o.opt.best() orelse return null;
    const job = o.bestJob() orelse return null;
    if (s.jobs() == null or job >= s.jobs().?.len()) return null;
    var w: std.Io.Writer = .fixed(buf);
    var si: [wave.si_max]u8 = undefined;
    w.print("{s}: score {s} at", .{ s.opt_name, wave.formatSi(&si, b.score, 4) }) catch return null;
    for (o.opt.params, b.params) |p, v| {
        w.print(" {s}={s}", .{ p.name, wave.formatSi(&si, v, 4) }) catch return null;
    }
    return .{ .job = job, .key = w.buffered() };
}
