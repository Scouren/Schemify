//! The runner's per-job steps: each returns a child or the job's failure text (in the poll's
//! arena).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("../platform/platform.zig");
const run_entity = @import("../../entity/run/run.zig");
const process = @import("process.zig");
const runner = @import("runner.zig");
const remote = @import("remote.zig");
const models = @import("models.zig");
const deck = @import("deck.zig");
const kept = @import("kept.zig");

const Runner = runner.Runner;
const Process = process.Process;
const L = run_entity.limits;
const join = runner.join;

/// The run's tables (see `prepare.Tables`).
pub const Tables = @import("prepare.zig").Tables;

/// A job whose simulator exited: its directory and outcome.
pub const Done = struct { job: u32, dir: []const u8, outcome: process.Outcome };

/// The door to the plugin that provides `netlist.emit`: the config's (the app's bridge), else
/// a plugin host of the run's own (`deck.Headless`, started on first use); the refusal text.
fn door(r: *Runner, a: Allocator) !platform.Res(deck.Door) {
    if (r.cfg.deck) |d| return .{ .ok = d };
    if (r.headless == null) {
        // The project root is above `<root>/.schemify/runs/<hash>`; a bare run directory is its
        // own.
        const at = std.mem.indexOf(u8, r.cfg.dir, "/.schemify/runs/");
        const root = if (at) |k| r.cfg.dir[0..k] else r.cfg.dir;
        // A user simulator's grammar may lie outside the project: its sandbox reads it.
        const grammar = [_][]const u8{r.cfg.sim.grammar};
        const n: usize = @intFromBool(std.fs.path.isAbsolute(grammar[0]));
        switch (try deck.Headless.start(r.ctx, root, r.cfg.python_path, grammar[0..n])) {
            .ok => |h| r.headless = h,
            .err => |e| return .{ .err = try std.fmt.allocPrint(a, "deck step: {s}", .{e}) },
        }
    }
    return .{ .ok = r.headless.?.door() };
}

/// Starts the deck step of the job in `dir`: `deck.py` run by the plugin that provides
/// `netlist.emit`, its ticket, or the job's failure text.
pub fn startDeck(r: *Runner, a: Allocator, dir: []const u8) !platform.Res(runner.Deck) {
    assert(dir.len > 0);
    const d = switch (try door(r, a)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    const args = try deck.request(a, dir, r.cfg.python_path);
    const ticket = switch (try d.start(d.ctx, a, deck.CAPABILITY, args)) {
        .ok => |t| t,
        .err => |e| return .{ .err = try std.fmt.allocPrint(a, "deck step: {s}", .{e}) },
    };
    return .{ .ok = .{ .ticket = ticket, .started = Io.Timestamp.now(r.ctx.io, .awake) } };
}

/// What a frame's look at a deck step found.
const DeckPoll = union(enum) { waiting, sim: Process, failed: []const u8 };

/// One look at the deck step `d` of the job in `dir`: its failure, else the simulator started
/// in the same slot once the plugin answered, else still waiting (past `timeout_ms`: failed).
pub fn pollDeck(r: *Runner, a: Allocator, dir: []const u8, d: runner.Deck) !DeckPoll {
    assert(dir.len > 0);
    const gone = "deck step: the plugin host is gone";
    const door_ = switch (try door(r, a)) {
        .ok => |x| x,
        .err => |e| return .{ .failed = e },
    };
    const got = (try door_.poll(door_.ctx, a, deck.CAPABILITY, d.ticket)) orelse {
        const ms = d.started.durationTo(Io.Timestamp.now(r.ctx.io, .awake)).toMilliseconds();
        if (ms < 0 or @as(u64, @intCast(ms)) < r.cfg.timeout_ms) return .waiting;
        // ponytail: the plugin keeps running the deck; a hung one holds the plugin until it ends.
        try r.orphans.append(r.ctx.gpa, d.ticket);
        return .{ .failed = try process.timedOut(a, r.cfg.timeout_ms) };
    };
    const text = switch (got) {
        .ok => |t| t,
        .err => |e| return .{ .failed = try std.fmt.allocPrint(a, "deck step: {s}", .{e}) },
    };
    const ans = (try deck.answer(a, text)) orelse return .{ .failed = gone };
    return switch (try afterDeck(r, a, dir, ans)) {
        .ok => |p| .{ .sim = p },
        .err => |msg| .{ .failed = msg },
    };
}

/// Asks the plugin for the answers of cancelled deck steps and forgets them.
pub fn dropOrphans(r: *Runner, a: Allocator) !void {
    if (r.orphans.items.len == 0) return;
    const d = switch (try door(r, a)) {
        .ok => |x| x,
        .err => return r.orphans.clearRetainingCapacity(),
    };
    var i: usize = 0;
    // Bounded by the tickets: each pass keeps or removes one.
    while (i < r.orphans.items.len) {
        if (try d.poll(d.ctx, a, deck.CAPABILITY, r.orphans.items[i]) == null) {
            i += 1;
        } else _ = r.orphans.swapRemove(i);
    }
}

/// Gives the answers of the deck steps still out (running or cancelled) a moment to come, then
/// forgets them, so the plugin host's job slots are not left taken by a runner that is gone.
/// ponytail: 200 ms; a deck slower than that leaves its slot taken until the host restarts the
/// plugin (upgrade: a `Host.abandon(ticket)` in the process ABI).
pub fn drain(r: *Runner) void {
    if (r.cfg.deck == null) return; // a plugin host of the runner's own dies with it
    for (r.running.items) |x| {
        if (x.step == .deck) r.orphans.append(r.ctx.gpa, x.step.deck.ticket) catch return;
    }
    var look: u32 = 0;
    while (look < 40 and r.orphans.items.len > 0) : (look += 1) {
        var arena: std.heap.ArenaAllocator = .init(r.ctx.gpa);
        defer arena.deinit();
        dropOrphans(r, arena.allocator()) catch return;
        if (r.orphans.items.len == 0) return;
        // tidy: allow(swallowed-error) a cancelled sleep only shortens the pause
        r.ctx.io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
}

/// After the deck step: its failure (`deck.py exited with …`, `deck.py wrote no
/// netlist.cir`), else the simulator started in the same slot.
fn afterDeck(
    r: *const Runner,
    a: Allocator,
    dir: []const u8,
    ans: deck.Answer,
) !platform.Res(Process) {
    assert(dir.len > 0);
    assert(r.running.items.len <= r.cfg.workers);
    const io = r.ctx.io;
    if (ans.exit != 0) return .{ .err = try std.fmt.allocPrint(
        a,
        "{s} exited with exit status: {d}: {s} (see {s})",
        .{ L.DECK, ans.exit, ans.why, dir },
    ) };
    const netlist = try join(a, dir, L.NETLIST);
    Io.Dir.cwd().access(io, netlist, .{}) catch return .{ .err = try std.fmt.allocPrint(
        a,
        "{s} wrote no {s}: {s} (see {s})",
        .{ L.DECK, L.NETLIST, ans.why, dir },
    ) };
    if (r.cfg.sim.post.len > 0) if (try post(
        io,
        a,
        netlist,
        r.cfg.sim.post,
    )) |e| return .{ .err = e };
    return spawnSim(r, a, dir);
}

/// Inserts `lines` at the start of the last non-blank line (`.end`) of `path`.
fn post(io: Io, a: Allocator, path: []const u8, lines: []const []const u8) !?[]const u8 {
    assert(lines.len > 0);
    const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 30)) catch |e|
        return try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ path, platform.osText(e) });
    var end = std.mem.trimEnd(u8, text, " \t\r\n").len;
    while (end > 0 and text[end - 1] != '\n') end -= 1;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, text[0..end]);
    for (lines) |l| try out.print(a, "{s}\n", .{l});
    try out.appendSlice(a, text[end..]);
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.items }) catch |e|
        return try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ path, platform.osText(e) });
    assert(out.items.len > text.len);
    return null;
}

/// The simulator on `netlist.cir`: `command.log` holds its command line, stdout/stderr go
/// to their logs, `{netlist}` `{raw}` `{dir}` replaced in every argument.
fn spawnSim(r: *const Runner, a: Allocator, dir: []const u8) !platform.Res(Process) {
    assert(dir.len > 0);
    const io = r.ctx.io;
    const cwd = Io.Dir.cwd();
    const prog = r.cfg.program();
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, prog);
    for (r.cfg.args()) |t| {
        const s1 = try std.mem.replaceOwned(u8, a, t, "{netlist}", L.NETLIST);
        const s2 = try std.mem.replaceOwned(u8, a, s1, "{raw}", L.RAW);
        try argv.append(a, try std.mem.replaceOwned(u8, a, s2, "{dir}", dir));
    }
    const line = try std.mem.join(a, " ", argv.items);
    const shown = if (r.cfg.host) |h|
        try std.fmt.allocPrint(a, "ssh {s} {s}\n", .{ h, line })
    else
        try std.fmt.allocPrint(a, "{s}\n", .{line});
    cwd.writeFile(io, .{ .sub_path = try join(a, dir, L.COMMAND), .data = shown }) catch |e|
        return .{ .err = try platform.fail(a, "cannot create " ++ L.COMMAND, e) };
    const out = cwd.createFile(io, try join(a, dir, L.STDOUT), .{}) catch |e|
        return .{ .err = try platform.fail(a, "cannot create " ++ L.STDOUT, e) };
    // A job that is on a host already goes on with the log it has here (`remote.zig`).
    const err = cwd.createFile(io, try join(a, dir, L.STDERR), .{
        .truncate = r.cfg.host == null,
    }) catch |e| {
        out.close(io);
        return .{ .err = try platform.fail(a, "cannot create " ++ L.STDERR, e) };
    };
    if (r.cfg.host) |host| return spawnRemote(r, a, .{
        .dir = dir,
        .host = host,
        .argv = argv.items,
        .out = out,
        .err = err,
    });
    var env = try r.ctx.environ.clone(a);
    for (r.cfg.sim.env) |kv| try env.put(kv[0], kv[1]);
    for (r.cfg.command.env) |kv| try env.put(kv[0], kv[1]);
    const p = Process.start(io, .{
        .argv = argv.items,
        .cwd = dir,
        .env = &env,
        .out = out,
        .err = err,
        .timeout_ms = r.cfg.timeout_ms,
    }) catch |e|
        return .{ .err = try process.spawnError(
            a,
            prog,
            "simulator",
            "the user config `sim` entry",
            e,
        ) };
    assert(argv.items.len >= 1);
    return .{ .ok = p };
}

const RemoteJob = struct {
    dir: []const u8,
    host: []const u8,
    argv: []const []const u8,
    out: Io.File,
    err: Io.File,
};

/// The simulator over ssh on `host`: its output comes into `stderr.log` (closed here: the loop of
/// `remote.zig` opens it again for each connection), the model files packed first with
/// `send_models`; the `sim` row's env (the user's wins per key).
fn spawnRemote(r: *const Runner, a: Allocator, job: RemoteJob) !platform.Res(Process) {
    const dir = job.dir;
    const host = job.host;
    assert(host.len > 0);
    assert(dir.len > 0);
    const argv = job.argv;
    const out = job.out;
    const err = job.err;
    assert(argv.len > 0);
    const io = r.ctx.io;
    err.close(io);
    if (r.cfg.send_models) switch (try models.pack(io, a, dir, models.MODELS_BYTES_MAX)) {
        .ok => {},
        .err => |m| {
            out.close(io);
            return .{ .err = m };
        },
    };
    var env: std.ArrayList([2][]const u8) = .empty;
    for ([_][]const [2][]const u8{ r.cfg.sim.env, r.cfg.command.env }) |rows| for (rows) |kv| {
        for (env.items) |*e| if (std.mem.eql(u8, e[0], kv[0])) {
            e[1] = kv[1];
            break;
        } else try env.append(a, kv);
    };
    return remote.spawn(io, a, .{
        .ssh = r.cfg.ssh,
        .host = host,
        .dir = dir,
        .argv = argv,
        .env = env.items,
        .timeout_ms = r.cfg.timeout_ms,
        .osdi = r.cfg.sim.veriloga == .osdi and holds(io, dir, ".osdi"),
        .stays = r.cfg.stays,
    }, out);
}

/// Says `word` to the run's keeper: a word that cannot be written changes nothing there, and the
/// keeper's life is looked at anyway.
pub fn tell(r: *Runner, word: kept.Ask) !void {
    var arena: std.heap.ArenaAllocator = .init(r.ctx.gpa);
    defer arena.deinit();
    if (try r.kept.?.ask(arena.allocator(), word)) |why| std.log.err("{s}", .{why});
}

/// `Runner.poll` of a kept run: what its keeper said since, into the run's tables. A job that was
/// cancelled here meanwhile stays cancelled.
pub fn hear(r: *Runner, t: runner.Sink.Tables) !void {
    const c = &r.kept.?;
    const gpa = r.ctx.gpa;
    const io = r.ctx.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for (try c.hears(a)) |w| {
        const j = switch (w) {
            .compiling, .running, .cancelled => |x| x,
            .done => |x| x.job,
            .failed => |x| x.job,
            .up, .over => continue,
        };
        if (j >= t.jobs.len() or t.jobs.state.items[j].finished()) continue;
        if (t.jobs.state.items[j] == .pending) continue; // of a run with more jobs than were asked
        if (w == .running or w == .compiling) {
            try c.runs(j, if (w == .compiling) runner.COMPILING else "");
            if (w == .running) try t.jobs.setState(gpa, j, .running);
            continue;
        }
        c.over(j);
        switch (w) {
            .cancelled => try t.jobs.setState(gpa, j, .cancelled),
            .failed => |x| try t.results.fail(gpa, t.jobs, j, x.why),
            .done => |x| try finish(r, a, t.plan, .{ .jobs = t.jobs, .results = t.results }, .{
                .job = j,
                .dir = try r.jobDir(a, j),
                .outcome = if (x.err) |e|
                    .{ .err = e }
                else if (x.signal) |g|
                    .{ .status = .{ .signal = g } }
                else
                    .{ .status = .{ .exited = x.exited orelse 0 } },
            }),
            .compiling, .running, .up, .over => unreachable, // above
        }
        try t.finished.append(gpa, j);
    }
    const log = if (r.cfg.host != null) L.STDERR else L.STDOUT;
    for (c.running.items) |*x| {
        if (t.jobs.state.items[x.job] != .running) continue; // its log is an earlier run's
        try process.tail(io, gpa, try join(a, try r.jobDir(a, x.job), log), &x.tail);
    }
    const why = try c.look(a) orelse return;
    for (t.jobs.state.items, 0..) |st, j| if (st == .queued or st == .running) {
        c.over(@intCast(j));
        try t.results.fail(gpa, t.jobs, @intCast(j), why);
        try t.finished.append(gpa, @intCast(j));
    };
}

/// Ends job `j` on the host, where it goes on without the connection just killed.
pub fn stopRemote(r: *Runner, j: u32) !void {
    const host = r.cfg.host orelse return;
    var arena: std.heap.ArenaAllocator = .init(r.ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try remote.stop(r.ctx.io, a, r.cfg.ssh, host, try r.jobDir(a, j)) orelse return;
    try r.stopping.append(r.ctx.gpa, p);
}

/// Reaps the calls that ended jobs on the host.
pub fn reapStops(r: *Runner) void {
    var i: usize = 0;
    while (i < r.stopping.items.len) {
        // ponytail: one that failed (no connection) leaves its job on the host until it ends
        if (r.stopping.items[i].poll(r.ctx.io) == null) i += 1 else _ = r.stopping.swapRemove(i);
    }
}

/// Whether directory `dir` has a file whose name ends in `ext`. One that cannot be read has none:
/// the upload, which reads it next, says why.
fn holds(io: Io, dir: []const u8, ext: []const u8) bool {
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return false;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| if (std.mem.endsWith(u8, e.name, ext)) return true;
    return false;
}

/// Records a finished simulator: its failure (`` `{sim}` exited with …``, `no raw file
/// (…)`) or the raw file's values.
pub fn finish(
    r: *const Runner,
    a: Allocator,
    plan: *const run_entity.Plan,
    t: Tables,
    done: Done,
) !void {
    assert(done.job < t.jobs.len());
    const jobs = t.jobs;
    const results = t.results;
    const j = done.job;
    const dir = done.dir;
    const outcome = done.outcome;
    const gpa = r.ctx.gpa;
    const io = r.ctx.io;
    if (r.cfg.host != null) try remote.tidy(io, a, dir);
    const s = switch (outcome) {
        .err => |e| return results.fail(gpa, jobs, j, e),
        .status => |s| s,
    };
    if (!s.success()) {
        // A simulator that compiles Verilog-A itself has the compiler's words in its own output.
        const logs = [_][]const u8{ try join(a, dir, L.STDERR), try join(a, dir, L.STDOUT) };
        const why = try process.reason(io, a, .simulator, &logs);
        return results.fail(gpa, jobs, j, if (r.cfg.host) |h|
            try remote.failure(a, h, r.cfg.program(), s, why, dir)
        else
            try std.fmt.allocPrint(
                a,
                "`{s}` exited with {f}: {s} (see {s})",
                .{ r.cfg.program(), s, why, dir },
            ));
    }
    // A host sends every waveform file back as one (`remote.script`).
    const names: []const []const u8 = if (r.cfg.host != null) &.{L.RAW} else r.cfg.sim.raw;
    switch (try readRaw(io, a, dir, names)) {
        .ok => |raw| try run_entity.record.record(results, gpa, plan, jobs, j, raw),
        .err => |e| {
            // The log is read only now: a good run never needs its last line.
            const logs = [_][]const u8{ try join(a, dir, L.STDERR), try join(a, dir, L.STDOUT) };
            const why = try process.reason(io, a, .simulator, &logs);
            try results.fail(
                gpa,
                jobs,
                j,
                try std.fmt.allocPrint(a, "no raw file ({s}): {s} (see {s})", .{ e, why, dir }),
            );
        },
    }
    assert(jobs.state.items[j].finished());
}

/// The description's raw files in order, concatenated: a plain name is read as is, a glob
/// (`*`, `?`) reads its first match by name; none readable → the first entry's error.
fn readRaw(
    io: Io,
    a: Allocator,
    dir: []const u8,
    names: []const []const u8,
) !platform.Res([]const u8) {
    assert(dir.len > 0);
    assert(names.len > 0);
    // One file is returned as read; a second joins them into `out`.
    var out: std.ArrayList(u8) = .empty;
    var one: []const u8 = "";
    var first: ?[]const u8 = null;
    var any = false;
    for (names) |n| {
        const name = if (std.mem.indexOfAny(u8, n, "*?") == null)
            n
        else
            (try firstMatch(io, a, dir, n)) orelse {
                if (first == null) first = platform.osText(error.FileNotFound);
                continue;
            };
        const bytes = Io.Dir.cwd().readFileAlloc(
            io,
            try join(a, dir, name),
            a,
            .limited(1 << 32),
        ) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                if (first == null) first = platform.osText(e);
                continue;
            },
        };
        if (!any) {
            one = bytes;
        } else {
            if (out.items.len == 0) try out.appendSlice(a, one);
            try out.appendSlice(a, bytes);
        }
        any = true;
    }
    if (!any) return .{ .err = first.? };
    return .{ .ok = if (out.items.len == 0) one else out.items };
}

/// The bytewise-first file name in `dir` matching `pattern`.
fn firstMatch(io: Io, a: Allocator, dir: []const u8, pattern: []const u8) !?[]const u8 {
    assert(pattern.len > 0);
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return null;
    defer d.close(io);
    var best: ?[]const u8 = null;
    var it = d.iterate();
    // Bounded by the job directory's entries.
    while (it.next(io) catch null) |e| {
        if (e.kind != .file or !glob(pattern, e.name)) continue;
        if (best == null or std.mem.order(u8, e.name, best.?) == .lt) best = try a.dupe(u8, e.name);
    }
    assert(best == null or best.?.len > 0);
    return best;
}

/// Whether `name` matches `pattern` (`*` any run, `?` one byte), iteratively.
pub fn glob(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    // Bounded: each pass advances `n` or moves back to `star` with `mark` advanced.
    while (n < name.len) {
        if (p < pattern.len and (pattern[p] == '?' or pattern[p] == name[n])) {
            p += 1;
            n += 1;
        } else if (p < pattern.len and pattern[p] == '*') {
            star = p;
            mark = n;
            p += 1;
        } else if (star) |st| {
            p = st + 1;
            mark += 1;
            n = mark;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    assert(n == name.len);
    return p == pattern.len;
}

test "glob" {
    try std.testing.expect(glob("*.raw", "out.raw"));
    try std.testing.expect(glob("o?t.*", "out.tr0"));
    try std.testing.expect(!glob("*.raw", "out.raw.bak"));
    try std.testing.expect(glob("a*b*c", "aXbYbc"));
    try std.testing.expect(!glob("a*b", "ac"));
}

test "readRaw joins the readable raw files in order, whatever their sizes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const files = [_][2][]const u8{
        .{ "a.raw", "AAA" }, .{ "c.raw", "CC" },
        .{ "e1.raw", "" },   .{ "e2.raw", "" },
        .{ "out.ac0", "X" }, .{ "out.ac1", "Y" },
    };
    for (files) |f| try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    const cwd = try std.process.currentPathAlloc(io, a);
    const dir = try std.fmt.allocPrint(a, "{s}/.zig-cache/tmp/{s}", .{ cwd, tmp.sub_path });
    const none = platform.osText(error.FileNotFound);
    const cases = [_]struct { names: []const []const u8, want: []const u8, ok: bool }{
        .{ .names = &.{"a.raw"}, .want = "AAA", .ok = true },
        .{ .names = &.{ "a.raw", "c.raw" }, .want = "AAACC", .ok = true },
        .{ .names = &.{ "e1.raw", "c.raw" }, .want = "CC", .ok = true },
        .{ .names = &.{ "e1.raw", "e2.raw" }, .want = "", .ok = true },
        .{ .names = &.{ "e1.raw", "e2.raw", "c.raw" }, .want = "CC", .ok = true },
        .{ .names = &.{ "a.raw", "e1.raw", "c.raw" }, .want = "AAACC", .ok = true },
        .{ .names = &.{ "a.raw", "gone.raw", "c.raw" }, .want = "AAACC", .ok = true },
        .{ .names = &.{ "out.ac*", "a.raw" }, .want = "XAAA", .ok = true },
        .{ .names = &.{"gone.raw"}, .want = none, .ok = false },
        .{ .names = &.{ "gone.raw", "also.raw" }, .want = none, .ok = false },
        .{ .names = &.{"none*"}, .want = none, .ok = false },
    };
    for (cases) |c| switch (try readRaw(io, a, dir, c.names)) {
        .ok => |got| {
            try std.testing.expect(c.ok);
            try std.testing.expectEqualStrings(c.want, got);
        },
        .err => |e| {
            try std.testing.expect(!c.ok);
            try std.testing.expectEqualStrings(c.want, e);
        },
    };
}
