//! The frame-polled worker queue: `submit` writes the job's `deck.py`, `poll` starts queued jobs
//! while worker slots are free, runs the deck step (`deck.py`, through the plugin that provides
//! `netlist.emit`: `deck.zig`) then the simulator in the same slot, and records each finished job's
//! raw file. Never blocks; `wait` is the tests' and the CLI's loop. Owned by `gpa` (`deinit` kills
//! running children). Every failure is a job's error row.
//!
//! A job holds its worker slot from admission: first `waiting` while its sources compile
//! (`cache.zig`, one compiler per stale output), then `running`. With `Config.host` the
//! simulator runs over ssh (`remote.zig`, ≤ `REMOTE_WORKERS_MAX` at once), its whole output in
//! `stderr.log`, the model files packed first with `send_models` (`models.zig`).
//!
//! With `keep` the jobs are a keeper's (`kept.zig`): `submit` hands them over and `poll` reads what
//! it says, so the run outlives this process. The keeper runs them with a `Runner` of its own,
//! whose ends go to its journal (`Sink`).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("../platform/platform.zig");
const run_entity = @import("../../entity/run/run.zig");
const tools = @import("tools.zig");
const process = @import("process.zig");
const steps = @import("runner_steps.zig");
const Cache = @import("cache.zig").Cache;
const Source = @import("sources.zig").Source;
const deck_mod = @import("deck.zig");
const kept = @import("kept.zig");
const remote = @import("remote.zig");
const Keeper = @import("keeper.zig").Keeper;

const Jobs = run_entity.Jobs;
const Results = run_entity.Results;
const Plan = run_entity.Plan;
const L = run_entity.limits;
const Process = process.Process;

/// Where the ends of jobs go: the run's tables, or the journal of the keeper that runs them.
pub const Sink = union(enum) {
    tables: Tables,
    keeper: *Keeper,

    pub const Tables = struct {
        plan: *const Plan,
        jobs: *Jobs,
        results: *Results,
        finished: *std.ArrayList(u32),
    };

    /// Job `j`'s simulator started.
    fn running(s: Sink, gpa: Allocator, j: u32) !void {
        switch (s) {
            .tables => |t| try t.jobs.setState(gpa, j, .running),
            .keeper => |k| try k.say(.{ .running = j }),
        }
    }

    /// Job `j` waits for the compiler of what it needs.
    fn compiling(s: Sink, j: u32) !void {
        switch (s) {
            .tables => {}, // `progress` says it
            .keeper => |k| try k.say(.{ .compiling = j }),
        }
    }

    /// Job `j` never got to its simulator's end.
    fn failed(s: Sink, gpa: Allocator, j: u32, why: []const u8) !void {
        switch (s) {
            .tables => |t| {
                try t.results.fail(gpa, t.jobs, j, why);
                try t.finished.append(gpa, j);
            },
            .keeper => |k| try k.say(.{ .failed = .{ .job = j, .why = why } }),
        }
    }

    /// The simulator of `done.job` ended.
    fn ended(s: Sink, r: *const Runner, a: Allocator, done: steps.Done) !void {
        switch (s) {
            .tables => |t| {
                const both: steps.Tables = .{ .jobs = t.jobs, .results = t.results };
                try steps.finish(r, a, t.plan, both, done);
                try t.finished.append(r.ctx.gpa, done.job);
            },
            .keeper => |k| try k.say(.{ .done = switch (done.outcome) {
                .err => |e| .{ .job = done.job, .err = e },
                .status => |x| switch (x) {
                    .exited => |c| .{ .job = done.job, .exited = c },
                    .signal => |g| .{ .job = done.job, .signal = g },
                },
            } }),
        }
    }
};

const Queued = struct { job: u32, sources: []const Source };
/// A job's current child: the deck step's ticket at the plugin, then the simulator's process.
pub const Step = union(enum) { deck: Deck, sim: Process };
/// The deck step: its ticket and when it started (the run's timeout counts from there).
pub const Deck = struct { ticket: u32, started: Io.Timestamp };
const Running = struct { job: u32, step: Step, tail: process.Tail = .{} };

/// Deck steps in flight at once at most: the plugin holds 16 jobs and does them in turn.
const DECKS_MAX = 8;

/// What a job shows while it waits for its compiled sources.
pub const COMPILING = "compiling the device models";

/// One job holding a worker slot and what it shows: the simulator's last output line,
/// `writing the netlist` during the deck step, `COMPILING` while waiting.
pub const Progress = struct { job: u32, line: []const u8 };

/// The run's queue, waiting and running jobs, and its compile cache.
pub const Runner = struct {
    ctx: *const platform.Context,
    cfg: tools.Config,
    /// Run-lifetime copies of the queued jobs' sources.
    arena: std.heap.ArenaAllocator,
    cache: Cache,
    queue: std.ArrayList(Queued) = .empty,
    head: usize = 0,
    waiting: std.ArrayList(Queued) = .empty,
    running: std.ArrayList(Running) = .empty,
    /// Tickets of deck steps cancelled while the plugin still ran them: asked until answered.
    orphans: std.ArrayList(u32) = .empty,
    /// Calls that end jobs on the host, not yet back.
    stopping: std.ArrayList(Process) = .empty,
    /// The plugin host of the run's own when `cfg.deck` is null (no bridge: the CLI, tests).
    headless: ?*deck_mod.Headless = null,
    /// The keeper's side of a kept run; null: the jobs are this process's.
    kept: ?kept.Client = null,

    /// A runner over `cfg` (workers clamped to `1..=WORKERS_MAX`, `REMOTE_WORKERS_MAX` with a
    /// host).
    pub fn init(ctx: *const platform.Context, cfg: tools.Config) Runner {
        assert(cfg.dir.len > 0);
        var c = cfg;
        const cap = if (c.host != null) L.REMOTE_WORKERS_MAX else L.WORKERS_MAX;
        c.workers = std.math.clamp(c.workers, 1, cap);
        if (c.env == null) c.env = ctx.environ; // the compilers see the store's programs too
        assert(c.dir.len > 0);
        return .{ .ctx = ctx, .cfg = c, .arena = .init(ctx.gpa), .cache = .init(ctx.gpa) };
    }

    /// Kills every running child and compiler and frees the queues. A job on a host ends too,
    /// unless it `stays`.
    pub fn deinit(r: *Runner) void {
        assert(r.head <= r.queue.items.len);
        assert(r.slots() <= r.cfg.workers);
        const gpa = r.ctx.gpa;
        if (r.kept) |*c| c.deinit();
        steps.drain(r);
        for (r.running.items) |*x| {
            if (x.step == .sim) {
                x.step.sim.deinit();
                // tidy: allow(swallowed-error) out of memory leaves the job on the host
                if (!r.cfg.stays) steps.stopRemote(r, x.job) catch {};
            }
            x.tail.last.deinit(gpa);
        }
        r.running.deinit(gpa);
        // ponytail: the calls to the host go on by themselves (a minute at most) and are not reaped
        // before this process ends; keep a list of them if a window ever drops many such runs.
        r.stopping.deinit(gpa);
        r.orphans.deinit(gpa);
        if (r.headless) |h| h.deinit();
        r.waiting.deinit(gpa);
        r.queue.deinit(gpa);
        r.cache.deinit();
        r.arena.deinit();
        r.* = undefined;
    }

    fn slots(r: *const Runner) usize {
        return r.waiting.items.len + r.running.items.len;
    }

    /// `<dir>/<j>` in `a`.
    pub fn jobDir(r: *const Runner, a: Allocator, j: u32) Allocator.Error![]const u8 {
        assert(r.cfg.dir.len > 0);
        assert(j < L.JOBS_MAX);
        return std.fmt.allocPrint(a, "{s}/{d}", .{ r.cfg.dir, j });
    }

    /// Writes job `j`'s `deck.py` into its directory and queues it with the sources it
    /// needs (pending → queued), or fails it with `cannot write {dir}: {e}`.
    pub fn submit(
        r: *Runner,
        jobs: *Jobs,
        results: *Results,
        j: u32,
        deck_py: []const u8,
        srcs: []const Source,
    ) !void {
        assert(jobs.state.items[j] == .pending);
        assert(deck_py.len > 0);
        const gpa = r.ctx.gpa;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const dir = try r.jobDir(a, j);
        const io = r.ctx.io;
        const cwd = Io.Dir.cwd();
        const written = blk: {
            cwd.createDirPath(io, dir) catch |e| break :blk e;
            for ([_][]const u8{ L.RAW, L.NETLIST, remote.ID }) |f| cwd.deleteFile(
                io,
                try join(a, dir, f),
            ) catch |e| switch (e) {
                error.FileNotFound => {},
                else => break :blk e,
            };
            cwd.writeFile(
                io,
                .{ .sub_path = try join(a, dir, L.DECK), .data = deck_py },
            ) catch |e| break :blk e;
            break :blk {};
        };
        written catch |e| return results.fail(
            gpa,
            jobs,
            j,
            try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ dir, platform.osText(e) }),
        );
        if (r.kept) |*c| {
            if (try c.ask(a, .{ .job = .{ .job = j, .sources = srcs } })) |why| {
                return results.fail(gpa, jobs, j, why);
            }
            c.open += 1;
        } else try r.enqueue(j, srcs);
        try jobs.setState(gpa, j, .queued);
    }

    /// Queues job `j`, whose `deck.py` is in its directory, with the sources it needs.
    pub fn enqueue(r: *Runner, j: u32, srcs: []const Source) Allocator.Error!void {
        assert(r.kept == null);
        const gpa = r.ctx.gpa;
        const ra = r.arena.allocator();
        const own = try ra.alloc(Source, srcs.len);
        for (own, srcs) |*o, s| o.* = .{
            .tool = s.tool,
            .out = try ra.dupe(u8, s.out),
            .of = try ra.dupe(u8, s.of),
            .origin = switch (s.origin) {
                .body => |b| .{ .body = try ra.dupe(u8, b) },
                .file => |f| .{ .file = .{ .lib = f.lib, .path = try ra.dupe(u8, f.path) } },
            },
        };
        try r.queue.append(gpa, .{ .job = j, .sources = own });
    }

    /// True while a job is queued, waiting or running, or a compiler runs.
    pub fn busy(r: *const Runner) bool {
        assert(r.head <= r.queue.items.len);
        assert(r.slots() <= r.cfg.workers);
        if (r.kept) |c| if (c.open > 0) return true;
        return r.head < r.queue.items.len or r.slots() > 0 or r.cache.busy() or
            r.stopping.items.len > 0;
    }

    /// Appends the progress of the jobs holding a worker slot (running, then waiting) to
    /// `out`; the lines borrow the runner until its next `poll`.
    pub fn progress(r: *const Runner, gpa: Allocator, out: *std.ArrayList(Progress)) !void {
        assert(r.slots() <= r.cfg.workers);
        if (r.kept) |*c| for (c.running.items) |*x| {
            try out.append(gpa, .{ .job = x.job, .line = x.tail.last.items });
        };
        const before = out.items.len;
        for (r.running.items) |*x| try out.append(gpa, .{
            .job = x.job,
            .line = if (x.step == .deck) "writing the netlist" else x.tail.last.items,
        });
        for (r.waiting.items) |w|
            try out.append(gpa, .{ .job = w.job, .line = COMPILING });
        assert(out.items.len == before + r.slots());
    }

    /// One step: reaps finished children (deck step → simulator → record), then admits
    /// queued jobs into free slots. Finished jobs are appended to `finished`.
    pub fn poll(
        r: *Runner,
        plan: *const Plan,
        jobs: *Jobs,
        results: *Results,
        finished: *std.ArrayList(u32),
    ) !void {
        const t: Sink.Tables = .{
            .plan = plan,
            .jobs = jobs,
            .results = results,
            .finished = finished,
        };
        return if (r.kept != null) steps.hear(r, t) else r.step(.{ .tables = t });
    }

    /// `poll`, whose jobs' ends go to `sink`.
    pub fn step(r: *Runner, sink: Sink) !void {
        assert(r.head <= r.queue.items.len);
        assert(r.kept == null);
        const gpa = r.ctx.gpa;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        try r.cache.reap(r.ctx.io);
        try steps.dropOrphans(r, a);
        steps.reapStops(r);
        // A remote job's whole output streams into its stderr.log.
        const log = if (r.cfg.host != null) L.STDERR else L.STDOUT;
        var i: usize = 0;
        // Bounded by the running jobs: each pass keeps or removes one.
        while (i < r.running.items.len) {
            const x = &r.running.items[i];
            const dir = try r.jobDir(a, x.job);
            if (x.step == .deck) switch (try steps.pollDeck(r, a, dir, x.step.deck)) {
                .waiting => {
                    i += 1;
                    continue;
                },
                .sim => |p| {
                    x.step = .{ .sim = p };
                    i += 1;
                    continue;
                },
                .failed => |msg| {
                    try sink.failed(gpa, r.remove(i), msg);
                    continue;
                },
            };
            try process.tail(r.ctx.io, gpa, try join(a, dir, log), &x.tail);
            const outcome = (try process.reap(&x.step.sim, r.ctx.io, a, "simulator")) orelse {
                i += 1;
                continue;
            };
            const job = r.remove(i);
            if (outcome == .err) try steps.stopRemote(r, job); // over its time, it runs on there
            try sink.ended(r, a, .{ .job = job, .dir = dir, .outcome = outcome });
        }
        try r.admit(a, sink);
        assert(r.slots() <= r.cfg.workers);
    }

    /// Jobs in their deck step.
    fn decks(r: *const Runner) usize {
        var n: usize = 0;
        for (r.running.items) |x| n += @intFromBool(x.step == .deck);
        return n;
    }

    /// Removes running entry `i`; its job.
    fn remove(r: *Runner, i: usize) u32 {
        assert(i < r.running.items.len);
        var x = r.running.orderedRemove(i);
        x.tail.last.deinit(r.ctx.gpa);
        return x.job;
    }

    /// Admits queued jobs into free slots (starting their compiles) and starts every
    /// waiting job whose sources are ready; a start that fails frees its slot at once.
    fn admit(r: *Runner, a: Allocator, sink: Sink) !void {
        const gpa = r.ctx.gpa;
        const passes_max = r.queue.items.len - r.head + 1;
        var passes: usize = 0;
        var head = r.head;
        defer r.head = head;
        // Bounded: each pass admits a queued job or ends.
        while (true) {
            passes += 1;
            assert(passes <= passes_max);
            while (head < r.queue.items.len and r.slots() < r.cfg.workers) {
                const q = r.queue.items[head];
                head += 1;
                for (q.sources) |s| try r.cache.ensure(r.ctx.io, &r.cfg, s);
                if (r.cache.compilingAny(q.sources)) try sink.compiling(q.job);
                try r.waiting.append(gpa, q);
            }
            var k: usize = 0;
            while (k < r.waiting.items.len) {
                const w = r.waiting.items[k];
                const failed = r.cache.failure(w.sources);
                if (failed == null and (r.cache.compilingAny(w.sources) or r.decks() >= DECKS_MAX)) {
                    k += 1;
                    continue;
                }
                _ = r.waiting.orderedRemove(k);
                const msg = failed orelse (try r.start(a, w)) orelse {
                    try sink.running(gpa, w.job);
                    continue;
                };
                try sink.failed(gpa, w.job, msg);
            }
            if (head >= r.queue.items.len or r.slots() >= r.cfg.workers) break;
        }
    }

    /// Copies the job's compiled sources into its directory and starts its deck step; the
    /// failure text, else null.
    fn start(r: *Runner, a: Allocator, q: Queued) !?[]const u8 {
        assert(r.running.items.len < r.cfg.workers);
        const dir = try r.jobDir(a, q.job);
        if (try r.cache.place(r.ctx.io, a, q.sources, dir, r.cfg.host != null)) |e| return e;
        const d = switch (try steps.startDeck(r, a, dir)) {
            .ok => |d| d,
            .err => |msg| return msg,
        };
        try r.running.append(r.ctx.gpa, .{ .job = q.job, .step = .{ .deck = d } });
        return null;
    }

    /// Polls with a 5 ms sleep until idle.
    pub fn wait(
        r: *Runner,
        plan: *const Plan,
        jobs: *Jobs,
        results: *Results,
        finished: *std.ArrayList(u32),
    ) !void {
        assert(r.cfg.workers >= 1);
        // Bounded: the queue drains, as every child exits or times out (`timeout_ms`).
        while (true) {
            try r.poll(plan, jobs, results, finished);
            if (!r.busy()) break;
            try r.ctx.io.sleep(.fromMilliseconds(5), .awake);
        }
        assert(!r.busy());
    }

    /// Cancels job `j` if this runner holds it (a running child is killed; a shared
    /// compiler keeps running).
    pub fn cancel(r: *Runner, jobs: *Jobs, j: u32) !void {
        assert(j < jobs.len());
        if (r.kept) |*c| {
            if (jobs.state.items[j].finished()) return;
            try steps.tell(r, .{ .cancel = j });
            c.over(j);
            return jobs.setState(r.ctx.gpa, j, .cancelled);
        }
        if (try r.drop(j)) try jobs.setState(r.ctx.gpa, j, .cancelled);
    }

    /// A job this runner holds; null: none.
    pub fn held(r: *const Runner) ?u32 {
        if (r.head < r.queue.items.len) return r.queue.items[r.head].job;
        if (r.waiting.items.len > 0) return r.waiting.items[0].job;
        return if (r.running.items.len > 0) r.running.items[0].job else null;
    }

    /// Takes job `j` out, its child killed; whether this runner held it.
    pub fn drop(r: *Runner, j: u32) !bool {
        assert(r.head <= r.queue.items.len);
        for (r.queue.items[r.head..], r.head..) |q, k| if (q.job == j) {
            _ = r.queue.orderedRemove(k);
            return true;
        };
        for (r.waiting.items, 0..) |w, k| if (w.job == j) {
            _ = r.waiting.orderedRemove(k);
            return true;
        };
        for (r.running.items, 0..) |*x, k| if (x.job == j) {
            switch (x.step) {
                .sim => |*p| {
                    p.deinit();
                    try steps.stopRemote(r, j);
                },
                .deck => |d| try r.orphans.append(r.ctx.gpa, d.ticket),
            }
            _ = r.remove(k);
            return true;
        };
        return false;
    }

    /// Cancels every job this runner holds and kills every compiler.
    pub fn cancelAll(r: *Runner, jobs: *Jobs) !void {
        if (r.kept) |*c| {
            try steps.tell(r, .{ .stop = .{} });
            for (jobs.state.items, 0..) |st, j| if (st == .queued or st == .running) {
                c.over(@intCast(j));
                try jobs.setState(r.ctx.gpa, @intCast(j), .cancelled);
            };
        }
        // Bounded: each cancel removes one held job.
        while (r.held()) |j| try r.cancel(jobs, j);
        r.cache.killAll();
        assert(r.slots() == 0);
    }

    /// Writes `<dir>/results` atomically; the path (in `a`) or the error text.
    pub fn save(
        r: *const Runner,
        a: Allocator,
        jobs: *const Jobs,
        results: *const Results,
    ) !platform.Res([]const u8) {
        assert(r.cfg.dir.len > 0);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(r.ctx.gpa);
        try run_entity.results_file.write(r.ctx.gpa, jobs, results, &text);
        const path = try join(a, r.cfg.dir, L.RESULTS);
        if (try platform.fs.writeAtomic(r.ctx.io, a, path, text.items)) |e| return .{ .err = e };
        assert(path.len > r.cfg.dir.len);
        return .{ .ok = path };
    }
};

/// `{dir}/{name}` in `a`.
pub fn join(a: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    assert(dir.len > 0);
    assert(name.len > 0);
    return std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name });
}
