//! A run that is not the window's: its jobs belong to a **keeper**, a process of its own
//! (`keeper.zig`, `schemify --keep <run directory>`), so they go on when the window closes and are
//! read when it, or another, comes back. This file is what the two say to each other, as files of
//! the run's directory, and the window's side.
//!
//!     kept.json     what to run it with (`Spec`), written once by the window
//!     kept.queue    the window's words, a JSON line each (`Ask`): a job, a cancel, that is all
//!     kept.journal  the keeper's words, a JSON line each (`Said`): a job started, a job's end
//!     kept.lock     held by the keeper as long as it lives
//!     kept.log      what the keeper itself prints
//!
//! Each file has one writer and only grows, so neither side waits for the other. A job's own logs
//! are in its directory, as in any run. The raw files are read by the window (`runner_steps`'
//! `finish`), which has the bench; `results` beside them says that somebody has.
//!
//! Failure: allocation failure is the only error; a keeper that does not start or dies is a
//! refusal, or the end of its jobs.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const platform = @import("../platform/platform.zig");
const tools = @import("tools.zig");
const process = @import("process.zig");
const Source = @import("sources.zig").Source;
const run_entity = @import("../../entity/run/run.zig");
const Digest = run_entity.results.Digest;
const L = run_entity.limits;
const RESULTS = L.RESULTS;
const remote = @import("remote.zig");

const fs = platform.fs;

pub const SPEC = "kept.json";
pub const QUEUE = "kept.queue";
pub const JOURNAL = "kept.journal";
pub const LOCK = "kept.lock";
pub const LOG = "kept.log";
/// The program's word that makes it a keeper.
pub const FLAG = "--keep";

/// A kept job runs as long as it needs: only Stop ends it.
pub const FOREVER_MS: u64 = 365 * 24 * 3600 * 1000;
/// How long a keeper may take to come up, how often its life is looked at, and how often one that
/// died is started again.
const START_MS = 10 * 1000;
const LOOK_MS = 1000;
const STARTS_MAX = 5;
const HOLD_TRIES = 10;
const HOLD_MS = 20;

/// What a run is, for whoever finds its directory, and what its jobs are run with.
pub const Spec = struct {
    /// The bench's file, absolute, its name, and the words of `sim.simulate` that chose the jobs.
    bench: []const u8,
    name: []const u8,
    select: []const u8,
    /// The design's digest: whoever takes the run up measures with the same one.
    design: []const u8,
    /// Unix seconds.
    started: u64,
    jobs: u32,
    sim: tools.SimDesc,
    command: tools.Command,
    python_path: []const []const u8,
    workers: u16,
    cache: []const u8,
    lib_dirs: []const []const u8,
    openvaf: []const u8,
    iverilog: []const u8,
    ssh: []const u8,
    host: ?[]const u8,
    send_models: bool,

    /// The runner's configuration for the run in `dir`; it points into `s`.
    pub fn config(s: *const Spec, dir: []const u8) tools.Config {
        assert(std.fs.path.isAbsolute(dir));
        return .{
            .sim = &s.sim,
            .command = s.command,
            .python_path = s.python_path,
            .dir = dir,
            .workers = s.workers,
            .timeout_ms = FOREVER_MS,
            .cache = s.cache,
            .lib_dirs = s.lib_dirs,
            .openvaf = s.openvaf,
            .iverilog = s.iverilog,
            .ssh = s.ssh,
            .host = s.host,
            .stays = true,
            .send_models = s.send_models,
        };
    }
};

/// The window's words.
pub const Ask = union(enum) {
    job: struct { job: u32, sources: []const Source },
    cancel: u32,
    /// Every job.
    stop: struct {},
    /// No more jobs come: the keeper ends with the last one.
    end: struct {},
};

/// The keeper's words.
pub const Said = union(enum) {
    /// A keeper's start: its process.
    up: i32,
    /// A job waits for a compiler (its device models).
    compiling: u32,
    running: u32,
    /// The simulator ended: how, or the text of a timeout.
    done: struct { job: u32, exited: ?u8 = null, signal: ?u8 = null, err: ?[]const u8 = null },
    /// It never got so far.
    failed: struct { job: u32, why: []const u8 },
    cancelled: u32,
    /// Every job ended and no more come.
    over: struct {},
};

/// How many of a run's jobs ended by themselves, how many were stopped, and whether that is all.
pub const Ends = struct { ran: u32 = 0, stopped: u32 = 0, over: bool = false };

pub fn ends(io: Io, a: Allocator, dir: []const u8) !Ends {
    var out: Ends = .{};
    var pos: u64 = 0;
    for (try hear(Said, io, a, dir, JOURNAL, &pos)) |w| switch (w) {
        .done, .failed => out.ran += 1,
        .cancelled => out.stopped += 1,
        .over => out.over = true,
        .up => out.over = false,
        .running, .compiling => {},
    };
    return out;
}

/// How a window has its run kept.
pub const Keep = struct {
    /// This program; "": nobody is started (the tests drive the keeper themselves).
    exe: []const u8,
    bench: []const u8,
    name: []const u8,
    select: []const u8,
    /// Take up the run in the configuration's directory (`Spec.config`), never start one.
    only: bool = false,
};

/// What names a kept run's directory: the design, and what simulates it where, so that the same
/// design on two servers, or with another simulator, is two runs.
pub fn place(a: Allocator, design: *const Digest, cfg: *const tools.Config) Allocator.Error!Digest {
    const how = .{ .sim = cfg.sim.*, .command = cfg.command, .host = cfg.host };
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(design);
    h.update(try std.json.Stringify.valueAlloc(a, how, .{}));
    return h.finalResult();
}

/// Appends `word` as a line of `<dir>/<file>`; the failure text, else null.
pub fn say(io: Io, a: Allocator, dir: []const u8, file: []const u8, word: anytype) !?[]const u8 {
    assert(dir.len > 0);
    const text = try std.json.Stringify.valueAlloc(a, word, .{});
    const path = try std.fs.path.join(a, &.{ dir, file });
    return fs.append(io, a, path, try std.mem.concat(a, u8, &.{ text, "\n" }));
}

/// The words of type `T` in `<dir>/<file>` past byte `pos`, whole lines only, in `a`; `pos` moves
/// behind them. A line that is none of them is left out: a version later may say more.
pub fn hear(
    comptime T: type,
    io: Io,
    a: Allocator,
    dir: []const u8,
    file: []const u8,
    pos: *u64,
) Allocator.Error![]const T {
    var out: std.ArrayList(T) = .empty;
    const path = try std.fs.path.join(a, &.{ dir, file });
    const f = Io.Dir.cwd().openFile(io, path, .{}) catch return &.{};
    defer f.close(io);
    const size = (f.stat(io) catch return &.{}).size;
    if (size <= pos.*) return &.{};
    const buf = try a.alloc(u8, @intCast(size - pos.*));
    const n = f.readPositionalAll(io, buf, pos.*) catch return &.{};
    const end = (std.mem.lastIndexOfScalar(u8, buf[0..n], '\n') orelse return &.{}) + 1;
    pos.* += end;
    var it = std.mem.tokenizeScalar(u8, buf[0..end], '\n');
    while (it.next()) |l| {
        const w = std.json.parseFromSliceLeaky(T, a, l, .{}) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        try out.append(a, w);
    }
    return out.items;
}

/// The run in `dir` as it was started; null: its keeper is not this program's, or there is none.
pub fn readSpec(io: Io, a: Allocator, dir: []const u8) Allocator.Error!?*const Spec {
    const text = switch (try fs.read(io, a, try std.fs.path.join(a, &.{ dir, SPEC }))) {
        .ok => |t| t,
        .err => return null,
    };
    return std.json.parseFromSliceLeaky(*const Spec, a, text, .{}) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// Whether a keeper lives in `dir`.
pub fn alive(io: Io, a: Allocator, dir: []const u8) Allocator.Error!bool {
    const path = try std.fs.path.join(a, &.{ dir, LOCK });
    const f = Io.Dir.cwd().openFile(io, path, .{
        .mode = .read_write,
        .lock = .exclusive,
        .lock_nonblocking = true,
    }) catch |e| return e == error.WouldBlock;
    f.close(io);
    return false;
}

/// Whether the run in `dir` was kept and nobody has read its results yet.
pub fn unread(io: Io, a: Allocator, dir: []const u8) Allocator.Error!bool {
    return fs.exists(io, try std.fs.path.join(a, &.{ dir, SPEC })) and
        !fs.exists(io, try std.fs.path.join(a, &.{ dir, RESULTS }));
}

/// The window's side of one kept run.
pub const Client = struct {
    ctx: *const platform.Context,
    /// The run's directory and this program, both the run's.
    dir: []const u8,
    exe: []const u8,
    pos: u64 = 0,
    /// Jobs asked for and not ended.
    open: u32 = 0,
    ended: bool = false,
    running: std.ArrayList(Running) = .empty,
    starts: u8 = 0,
    started: Io.Timestamp,
    looked: Io.Timestamp,
    child: ?linux.pid_t = null,

    const Running = struct { job: u32, tail: process.Tail = .{} };

    /// Frees the window's side; the keeper goes on.
    pub fn deinit(c: *Client) void {
        c.reap();
        for (c.running.items) |*r| r.tail.last.deinit(c.ctx.gpa);
        c.running.deinit(c.ctx.gpa);
        c.* = undefined;
    }

    /// Says `word` to the keeper; the failure text, else null.
    pub fn ask(c: *Client, a: Allocator, word: Ask) !?[]const u8 {
        assert(!c.ended or word == .cancel or word == .stop);
        return say(c.ctx.io, a, c.dir, QUEUE, word);
    }

    /// That no more jobs come, once.
    pub fn end(c: *Client) Allocator.Error!void {
        if (c.ended) return;
        var arena: std.heap.ArenaAllocator = .init(c.ctx.gpa);
        defer arena.deinit();
        _ = try c.ask(arena.allocator(), .{ .end = .{} });
        c.ended = true;
    }

    /// What the keeper said since the last call, in `a`.
    pub fn hears(c: *Client, a: Allocator) Allocator.Error![]const Said {
        return hear(Said, c.ctx.io, a, c.dir, JOURNAL, &c.pos);
    }

    /// Job `j` runs; or, with `says`, what it does before that.
    pub fn runs(c: *Client, j: u32, says: []const u8) Allocator.Error!void {
        const r = for (c.running.items) |*r| {
            if (r.job == j) break r;
        } else blk: {
            try c.running.append(c.ctx.gpa, .{ .job = j });
            break :blk &c.running.items[c.running.items.len - 1];
        };
        r.tail.last.clearRetainingCapacity();
        try r.tail.last.appendSlice(c.ctx.gpa, says);
    }

    /// Job `j` ended.
    pub fn over(c: *Client, j: u32) void {
        assert(c.open > 0);
        c.open -= 1;
        for (c.running.items, 0..) |*r, i| if (r.job == j) {
            r.tail.last.deinit(c.ctx.gpa);
            _ = c.running.orderedRemove(i);
            return;
        };
    }

    /// Looks at the keeper once a second while jobs are open: one that is gone (a crash, a restart
    /// of the computer) is started again and takes up what it left. Why the jobs cannot go on, or
    /// null.
    pub fn look(c: *Client, a: Allocator) !?[]const u8 {
        c.reap();
        const now = Io.Timestamp.now(c.ctx.io, .awake);
        if (c.open == 0 or c.exe.len == 0) return null;
        if (c.looked.durationTo(now).toMilliseconds() < LOOK_MS) return null;
        c.looked = now;
        if (try alive(c.ctx.io, a, c.dir)) return null;
        if (c.starts > 0 and c.started.durationTo(now).toMilliseconds() < START_MS) return null;
        if (c.starts == STARTS_MAX) return try std.fmt.allocPrint(
            a,
            "the process that ran it ended too often (see {s}/{s})",
            .{ c.dir, LOG },
        );
        return c.start();
    }

    /// Starts a keeper for the run, on its own: its output goes to `kept.log`, and nothing that
    /// ends this process ends it. Why not, or null.
    pub fn start(c: *Client) Allocator.Error!?[]const u8 {
        assert(c.exe.len > 0);
        c.starts += 1;
        c.started = Io.Timestamp.now(c.ctx.io, .awake);
        c.looked = c.started;
        var arena: std.heap.ArenaAllocator = .init(c.ctx.gpa);
        defer arena.deinit();
        switch (try launch(c.ctx, arena.allocator(), c.exe, c.dir)) {
            .ok => |s| c.child = s.pid,
            .err => |why| return why,
        }
        return null;
    }

    /// Takes the end of a keeper this process started, so it leaves no zombie.
    fn reap(c: *Client) void {
        if (gone(c.child orelse return)) c.child = null;
    }
};

/// A keeper just started: what it keeps, and its process, this one's child until it is `gone`.
pub const Started = struct { dir: []const u8, pid: linux.pid_t };

/// Starts the program `exe` as the keeper of `dir`, on its own: its output goes to `kept.log`, and
/// nothing that ends this process ends it. The failure text lives as long as the program or `a`.
pub fn launch(
    ctx: *const platform.Context,
    a: Allocator,
    exe: []const u8,
    dir: []const u8,
) Allocator.Error!platform.Res(Started) {
    const io = ctx.io;
    const path = try std.fs.path.join(a, &.{ dir, LOG });
    const log = Io.Dir.cwd().createFile(io, path, .{ .truncate = false }) catch |e|
        return .{ .err = platform.osText(e) };
    defer log.close(io);
    const child = std.process.spawn(io, .{
        .argv = &.{ exe, FLAG, dir },
        .cwd = .{ .path = dir },
        .environ_map = ctx.environ,
        .stdin = .ignore,
        .stdout = .{ .file = log },
        .stderr = .{ .file = log },
    }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => .{ .err = platform.osText(e) },
    };
    return .{ .ok = .{ .dir = dir, .pid = child.id.? } };
}

/// Whether the child `pid` ended (and takes its end, so it leaves no zombie).
pub fn gone(pid: linux.pid_t) bool {
    var status: i32 = 0;
    return linux.waitpid(pid, &status, linux.W.NOHANG) != 0;
}

/// Takes the lock of `dir` as its keeper: held until it is closed. A window that looks (`alive`)
/// has it for a moment, so it is asked for more than once.
pub fn hold(io: Io, a: Allocator, dir: []const u8) !platform.Res(Io.File) {
    const path = try std.fs.path.join(a, &.{ dir, LOCK });
    for (0..HOLD_TRIES) |_| {
        const f = Io.Dir.cwd().createFile(io, path, .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |e| {
            if (e != error.WouldBlock) return .{ .err = platform.osText(e) };
            try io.sleep(.fromMilliseconds(HOLD_MS), .awake);
            continue;
        };
        return .{ .ok = f };
    }
    return .{ .err = "the run is kept already" };
}

/// The window's side of the run `cfg` in `cfg.dir`: one that is there and unread is taken up, else
/// a new one is written and its keeper started. The refusal text when neither can be.
pub fn begin(
    ctx: *const platform.Context,
    a: Allocator,
    cfg: *const tools.Config,
    k: Keep,
    design: *const Digest,
    jobs: u32,
) !platform.Res(Client) {
    assert(std.fs.path.isAbsolute(cfg.dir));
    const io = ctx.io;
    const now = Io.Timestamp.now(io, .awake);
    var c: Client = .{
        .ctx = ctx,
        .dir = cfg.dir,
        .exe = k.exe,
        .started = now,
        .looked = now,
    };
    const hex = std.fmt.bytesToHex(design.*, .lower);
    const waits = try unread(io, a, cfg.dir);
    if (k.only) {
        if (!waits) return .{ .err = "that run was read already: History lists it" };
        const old = try readSpec(io, a, cfg.dir) orelse
            return .{ .err = "no run to take up there" };
        if (!std.mem.eql(u8, old.design, &hex)) return .{ .err = try std.fmt.allocPrint(
            a,
            "the design changed since that run started, so its numbers are another design's: " ++
                "undo the change to read them, or simulate anew; its files are in {s}",
            .{cfg.dir},
        ) };
    }
    // Simulate after a Stop is a new run.
    const over = !k.only and waits and (try ends(io, a, cfg.dir)).stopped > 0 and
        !try alive(io, a, cfg.dir);
    if (waits and !over) return .{ .ok = c };
    for ([_][]const u8{ QUEUE, JOURNAL, LOG, RESULTS }) |f| {
        _ = try fs.remove(io, a, try std.fs.path.join(a, &.{ cfg.dir, f }));
    }
    // What the last run of this design left in the jobs' directories is no word of this one.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    for (0..jobs) |j| for ([_][]const u8{ L.STDOUT, L.STDERR, remote.ID }) |f| {
        const path = std.fmt.bufPrint(&buf, "{s}/{d}/{s}", .{ cfg.dir, j, f }) catch continue;
        // tidy: allow(swallowed-error) most have none
        Io.Dir.cwd().deleteFile(io, path) catch {};
    };
    const spec: Spec = .{
        .bench = k.bench,
        .name = k.name,
        .select = k.select,
        .design = &hex,
        .started = @intCast(@max(0, Io.Timestamp.now(io, .real).toSeconds())),
        .jobs = jobs,
        .sim = cfg.sim.*,
        .command = cfg.command,
        .python_path = cfg.python_path,
        .workers = cfg.workers,
        .cache = cfg.cache,
        .lib_dirs = cfg.lib_dirs,
        .openvaf = cfg.openvaf,
        .iverilog = cfg.iverilog,
        .ssh = cfg.ssh,
        .host = cfg.host,
        .send_models = cfg.send_models,
    };
    const text = try std.json.Stringify.valueAlloc(a, spec, .{ .whitespace = .indent_1 });
    const path = try std.fs.path.join(a, &.{ cfg.dir, SPEC });
    if (try fs.writeAtomic(io, a, path, text)) |why| return .{ .err = why };
    if (k.exe.len > 0) if (try c.start()) |why| return .{ .err = why };
    return .{ .ok = c };
}
