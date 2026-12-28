//! The run a wave read starts when the bench's own runs do not have what it reads: an operating
//! point (`waves.op` of a bench without `.op`) or the noise of each device (`waves.noise` of a
//! `.noise` without a point count). It simulates the run's design with that one card more, in the
//! bench as it is read, never in its file: a bench may be frozen. As every probe (`sim_probe.zig`)
//! it runs in a directory of its own, marked as a staged run's, and saves no results: no read and
//! no gate takes it for a run of the bench.
//!
//! Contents: Ask, allowed, start, result.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const elab = @import("../../../entity/elab/elab.zig");
const platform = @import("../../platform/platform.zig");
const run_entity = @import("../../../entity/run/run.zig");
const run_mod = @import("../../run/run.zig");
const spines = @import("../../spines/spines.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const intents = @import("intents.zig");
const jobs = @import("jobs.zig");
const op_region = @import("op_region.zig");
const recompute = @import("recompute/recompute.zig");
const ports = @import("ports.zig");
const reads = @import("reads.zig");
const reply = @import("reply.zig");
const run_record = @import("run_record.zig");
const runs = @import("recompute/runs.zig");
const sim_probe = @import("sim_probe.zig");
const waves_noise = @import("waves_noise.zig");
const waves_op = @import("waves_op.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Assignment = run_entity.plan.Assignment;

/// What is read of the probe (texts in the job's arena).
pub const Ask = struct {
    what: union(enum) {
        op: struct { wanted: []const []const u8, offset: usize },
        noise: waves_noise.Ask,
    },
    /// The run it stands beside, and the first of its jobs that was asked for.
    run: []const u8 = "",
    job: u32 = 0,

    fn tool(q: *const Ask) []const u8 {
        return switch (q.what) {
            .op => "waves.op",
            .noise => "waves.noise",
        };
    }
};

/// Whether the agent may start a simulation here: a wave read starts none that `sim.run` may not.
fn allowed(h: *const Harness) bool {
    const row = toolcenter.table.lookup("sim.run").?;
    var p = h.policy;
    p.ask_mode = h.ports.ask_mode;
    return toolcenter.policy.decide(&row, .agent, &p, .{}).verdict == .allow;
}

/// Starts the probe of jobs `which` of run `r`; `{task, state: running, runs}`, or why not.
pub fn start(
    h: *Harness,
    a: Allocator,
    rel: []const u8,
    r: *const runs.Saved,
    which: []const u32,
    asked: Ask,
) Allocator.Error!Reply {
    assert(which.len > 0);
    const name = asked.tool();
    const rc = recompute.ofBench(h, a, rel);
    const id = try runs.idOf(&rc, r.dir);
    const lacks = if (asked.what == .op) "operating point" else "contributors";
    const sim = h.ports.sim orelse return err(a, "{s}: {s} has no {s}, and no simulator is set " ++
        "up in this run", .{ name, id, lacks });
    if (!allowed(h)) return err(a, "{s}: {s} has no {s}, and a simulation of it (sim.run) needs " ++
        "the person here", .{ name, id, lacks });
    const staged = try runs.stagedView(&rc, r.dir) != null;
    if (!staged and try runs.isStale(&rc, rel, r.dir)) {
        const f = "{s}: {s} has no {s} and is older than the design: run it again (sim.run)";
        return err(a, f, .{ name, id, lacks });
    }
    const text = switch (try runs.benchText(&rc, rel, r.dir)) {
        .ok => |x| x,
        .err => |e| return err(a, "{s}: {s}", .{ name, e }),
    };
    const abs = switch (try reads.resolve(h, a, rel)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    const seats: u16 = @intFromBool(jobs.licensed(sim.desc.name));
    const job = switch (try jobs.open(h, a, name, .run, std.hash.Wyhash.hash(0, abs), seats)) {
        .job => |j| j,
        .refused => |refusal| return refusal,
    };
    const ja = job.arena.allocator();
    const asks = if (asked.what == .op) try withOp(ja, text) else try withInterval(ja, text);
    const bench = asks orelse return jobs.abandon(h, job, a, "{s}: the bench has no {s} card to " ++
        "add to", .{ name, if (asked.what == .op) "code" else ".noise" });
    const extra = try over(h, ja, rel, r.dir, bench);
    const ctx = h.ports.ctx.?;
    const opened = switch (try spines.open.openFileOver(ctx, ja, h.ports.root, abs, 0, extra)) {
        .ok => |o| o,
        .io, .design => |e| return jobs.abandon(h, job, a, "{s}: {s}", .{ rel, e }),
    };
    job.work = .{ .sim = .{
        .opened = opened,
        .run = undefined,
        .design = undefined,
        .name = "",
        .abs = try ja.dupe(u8, abs),
        .rel = try ja.dupe(u8, rel),
    } };
    return begin(h, a, job, r, which, asked, sim, id);
}

/// The second half of `start`: the job has its bench.
// tidy: allow(too-many-parameters) one start, cut in two
fn begin(
    h: *Harness,
    a: Allocator,
    job: *jobs.Job,
    r: *const runs.Saved,
    which: []const u32,
    asked: Ask,
    sim: ports.Sim,
    id: []const u8,
) Allocator.Error!Reply {
    const name = asked.tool();
    const ja = job.arena.allocator();
    const s = &job.work.sim;
    var configs: std.ArrayList([]const u8) = .empty;
    for (which) |j| if (r.jobs.configOf(j)) |c| {
        for (configs.items) |x| {
            if (std.mem.eql(u8, x, c)) break;
        } else try configs.append(ja, try ja.dupe(u8, c));
    };
    if (try jobs.openConfigs(h, ja, s, configs.items, sim)) |e| {
        return jobs.abandonOpened(h, job, a, "{s}: {s}", .{ s.rel, e });
    }
    s.design = .{
        .project = &s.opened.project,
        .top = s.opened.top,
        .env = sim.env,
        .funcs = h.ports.funcs orelse elab.no_funcs,
        .dirs = .ofBench(s.abs, h.ports.root),
    };
    s.run = switch (try run_mod.Run.start(h.ports.ctx.?, ja, .{
        .design = s.design,
        .select = null,
        .cfg = jobs.configOf(sim),
        .root = h.ports.root,
    })) {
        .ok => |x| x,
        .err => |e| return jobs.abandonOpened(h, job, a, "{s}: {s}", .{ name, e }),
    };
    var perr: run_entity.PlanError = .{};
    for (which) |j| push(h, ja, s, r, j, &perr) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Plan => {
            s.run.deinit(h.gpa);
            const why = .{ name, perr.record, perr.detail };
            return jobs.abandonOpened(h, job, a, "{s}: {s}: {s}", why);
        },
    };
    const cfg = &s.run.runner.cfg;
    const kind = if (asked.what == .op) "-op" else "-noise";
    cfg.dir = try std.mem.concat(ja, u8, &.{ cfg.dir, kind, run_record.STAGED });
    var q = asked;
    q.run = try ja.dupe(u8, id);
    q.job = which[0];
    if (q.what == .op) {
        const wanted = try ja.alloc([]const u8, q.what.op.wanted.len);
        for (wanted, q.what.op.wanted) |*w, x| w.* = try ja.dupe(u8, x);
        q.what.op.wanted = wanted;
    }
    s.probe = .{ .waves = q };
    const n = s.run.jobs.len();
    assert(n == which.len);
    const got = try jobs.begin(h, job, a, name, "{}");
    return if (got != .done) got else .{ .done = try sim_probe.started(a, got.done, n) };
}

/// Job `j` of run `r`, as the probe's next job.
fn push(
    h: *Harness,
    ja: Allocator,
    s: *jobs.Sim,
    r: *const runs.Saved,
    j: u32,
    perr: *run_entity.PlanError,
) !void {
    const from, const to = r.jobs.assignRange(j);
    const assigns = try ja.alloc(Assignment, to - from);
    for (assigns, from..) |*x, k| x.* = r.jobs.assignment(@intCast(k));
    _ = try s.run.jobs.push(h.gpa, .{
        .config = r.jobs.configOf(j),
        .corner = r.jobs.cornerOf(j),
        .assigns = assigns,
    }, perr);
}

/// The documents the probe simulates in place of the disk's: the run's own, the bench `text`.
fn over(
    h: *const Harness,
    ja: Allocator,
    rel: []const u8,
    dir: []const u8,
    text: []const u8,
) Allocator.Error![]const spines.load.Extra {
    const io = h.ports.ctx.?.io;
    const root = std.Io.Dir.cwd().realPathFileAlloc(io, h.ports.root, ja) catch h.ports.root;
    const path = try platform.paths.absolute(ja, root, rel);
    var out: std.ArrayList(spines.load.Extra) = .empty;
    try out.append(ja, .{ .path = path, .bytes = text });
    const kept = try run_record.cells(io, ja, root, try std.fs.path.join(ja, &.{ root, dir }));
    for (kept) |x| if (platform.paths.order(x.path, path) != .eq) try out.append(ja, x);
    return out.items;
}

/// Bench `text` with an `.op` after its first spice code; null without one.
fn withOp(a: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    var at: ?usize = null;
    var inside = false;
    var from: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        const end = @min(from + l.len + 1, text.len);
        from = end;
        if (l.len > 0 and l[0] != ' ') {
            if (at != null) break;
            inside = std.mem.startsWith(u8, l, "code ") and std.mem.endsWith(u8, l, " spice");
        } else if (inside and std.mem.startsWith(u8, std.mem.trimStart(u8, l, " "), "|")) at = end;
    }
    const cut = at orelse return null;
    const gap = if (text[cut - 1] == '\n') "" else "\n";
    return try std.mem.concat(a, u8, &.{ text[0..cut], gap, "  | .op\n", text[cut..] });
}

/// Bench `text` with a point count at the end of each `.noise` that has none; null without one.
fn withInterval(a: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        try out.appendSlice(a, l);
        const card = std.mem.trimStart(u8, std.mem.trimStart(u8, l, " "), "| \t");
        const noise = std.ascii.startsWithIgnoreCase(card, ".noise ") and
            std.mem.indexOf(u8, card, "interval=") == null and
            std.mem.startsWith(u8, std.mem.trimStart(u8, l, " "), "|");
        if (noise) {
            try out.appendSlice(a, " interval=1");
            n += 1;
        }
        if (lines.index != null) try out.append(a, '\n');
    }
    return if (n > 0) out.items else null;
}

/// The settled probe's answer, as the read gives it.
pub fn result(h: *Harness, a: Allocator, s: *jobs.Sim) Allocator.Error!Reply {
    const q = &s.probe.?.waves;
    const rc = recompute.ofBench(h, a, s.rel);
    const dir = std.mem.trimStart(u8, s.run.runner.cfg.dir[h.ports.root.len..], "/");
    const sim = h.ports.sim orelse return err(a, "{s}: no simulator is set up", .{q.tool()});
    const got: Reply = switch (q.what) {
        .op => |x| blk: {
            const which = try a.alloc(u32, @min(s.run.jobs.len(), op_region.JOBS_MAX));
            for (which, 0..) |*w, k| w.* = @intCast(k);
            const points = try op_region.collect(&rc, .{
                .rel = s.rel,
                .jobs = &s.run.jobs,
                .dir = dir,
                .design = s.design,
            }, which);
            const declared = try intents.Intents.read(&rc, s.rel);
            break :blk try waves_op.reply(a, points, .{
                .wanted = x.wanted,
                .offset = x.offset,
                .intents = &declared,
                .sim = sim.desc.name,
                .saves = run_mod.op_save.supports(sim.desc),
            });
        },
        .noise => |x| blk: {
            const plots = try runs.rawOf(&rc, dir, 0) orelse return err(a, "waves.noise: the " ++
                "probe did not simulate: {s}", .{s.run.jobs.state.items[0].asStr()});
            var scratch: std.heap.ArenaAllocator = .init(a); // its texts are the answer's
            const devices =
                try run_mod.prepare.opDevices(a, &scratch, s.design, &s.run.jobs, 0, sim.desc);
            const head: waves_noise.Head = .{ .bench = s.rel, .run = q.run, .job = q.job };
            const d = if (devices) |*y| y else null;
            break :blk try waves_noise.answer(a, plots, d, head, x) orelse
                return err(a, "waves.noise: the simulator gives no contributors", .{});
        },
    };
    if (got != .done) return got;
    assert(got.done[got.done.len - 1] == '}');
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, got.done[0 .. got.done.len - 1]);
    const f = "simulated beside {s}, which has none; the bench is unchanged; no gate evidence";
    try reply.field(a, &out, "probe", try std.fmt.allocPrint(a, f, .{q.run}));
    try out.append(a, '}');
    return .{ .done = out.items };
}

fn err(a: Allocator, comptime f: []const u8, args: anytype) Allocator.Error!Reply {
    return .{ .err = try std.fmt.allocPrint(a, f, args) };
}

test "the one card more: after the first spice code, at the end of each .noise without a count" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = "schemify 1 shbench\n\ncode dc spice\n  | V1 a 0 1\n  | .dc V1 0 1 1\n";
    const tail = "\ncode x spice\n  | R1 a 0 1\n";
    try t.expectEqualStrings(head ++ "  | .op\n" ++ tail, (try withOp(a, head ++ tail)).?);
    const cut = head[0 .. head.len - 1]; // a file that does not end its last line
    try t.expectEqualStrings(head ++ "  | .op\n", (try withOp(a, cut)).?);
    try t.expect(try withOp(a, "schemify 1 shbench\n\nspec a\n  max 1\n") == null);
    const card = "code n spice\n  | .noise v(o) V1 dec 10 1 1g";
    const own = "\n  | .noise v(o) V1 dec 1 1 1g interval=2\n";
    const with = (try withInterval(a, card ++ own)).?;
    try t.expectEqualStrings(card ++ " interval=1" ++ own, with);
    try t.expect(try withInterval(a, "doc \".noise x\"\n") == null);
}
