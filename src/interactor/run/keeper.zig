//! The process that keeps a run (`kept.zig` says what its files are): it holds the run's queue in
//! the window's place, compiles, starts and reaps the jobs with the same `Runner`, and writes each
//! end to the journal. It ends with the last job once the window said that no more come.
//!
//! One that starts in a directory with a journal takes the run up: jobs that ended stay ended, a
//! job on an ssh host is found there again (`remote.zig`), any other starts over.
// ponytail: a simulator of a keeper that was killed runs on beside the one started again for it;
// tie it to the keeper (PR_SET_PDEATHSIG) if keepers ever die.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const platform = @import("../platform/platform.zig");
const tools = @import("tools.zig");
const kept = @import("kept.zig");
const runner = @import("runner.zig");

/// A keeper with nothing to do that was never told the end goes after this long; the window
/// starts another when it has a job.
const IDLE_MS = 10 * 60 * 1000;
const NAP_MS = 20;

pub const Keeper = struct {
    ctx: *const platform.Context,
    /// The spec's texts.
    arena: std.heap.ArenaAllocator,
    dir: []const u8,
    lock: Io.File,
    runner: runner.Runner,
    pos: u64 = 0,
    /// Jobs that ended before this keeper, or were cancelled.
    ended: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// The window said that no more jobs come.
    last: bool = false,
    busy: Io.Timestamp,

    /// Takes the run in `dir`; the refusal text when another keeper has it or it is none.
    pub fn create(ctx: *const platform.Context, dir: []const u8) !platform.Res(*Keeper) {
        assert(std.fs.path.isAbsolute(dir));
        const gpa = ctx.gpa;
        const io = ctx.io;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const own = try a.dupe(u8, dir);
        const lock = Io.Dir.cwd().createFile(io, try std.fs.path.join(a, &.{ dir, kept.LOCK }), .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |e| {
            arena.deinit();
            if (e == error.WouldBlock) return .{ .err = "the run is kept already" };
            return .{ .err = platform.osText(e) };
        };
        errdefer lock.close(io);
        const spec = try kept.readSpec(io, a, dir) orelse {
            lock.close(io);
            arena.deinit();
            return .{ .err = "no run to keep in this directory" };
        };
        const k = try gpa.create(Keeper);
        k.* = .{
            .ctx = ctx,
            .arena = arena,
            .dir = own,
            .lock = lock,
            .runner = .init(ctx, spec.config(own)),
            .busy = .now(io, .awake),
        };
        errdefer k.destroy();
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        var from: u64 = 0;
        for (try kept.hear(kept.Said, io, scratch.allocator(), dir, kept.JOURNAL, &from)) |w| {
            const j = switch (w) {
                .done => |x| x.job,
                .failed => |x| x.job,
                .cancelled => |x| x,
                .up, .running, .over => continue,
            };
            try k.ended.put(gpa, j, {});
        }
        try k.say(.{ .up = @intCast(linux.getpid()) });
        return .{ .ok = k };
    }

    /// Ends the jobs still running here and frees the keeper.
    pub fn destroy(k: *Keeper) void {
        const gpa = k.ctx.gpa;
        k.runner.deinit();
        k.ended.deinit(gpa);
        k.lock.close(k.ctx.io);
        k.arena.deinit();
        gpa.destroy(k);
    }

    /// Adds `word` to the journal.
    pub fn say(k: *Keeper, word: kept.Said) !void {
        var arena: std.heap.ArenaAllocator = .init(k.ctx.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // A journal that cannot be written has nobody to be told: the window finds the job's files.
        const why = try kept.say(k.ctx.io, a, k.dir, kept.JOURNAL, word) orelse return;
        std.log.err("{s}: {s}", .{ kept.JOURNAL, why });
    }

    /// One turn: the window's new words, then the runner. Whether there is more to do.
    pub fn step(k: *Keeper) !bool {
        var arena: std.heap.ArenaAllocator = .init(k.ctx.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        for (try kept.hear(kept.Ask, k.ctx.io, a, k.dir, kept.QUEUE, &k.pos)) |w| switch (w) {
            .job => |x| if (!k.ended.contains(x.job)) try k.runner.enqueue(x.job, x.sources),
            .cancel => |j| try k.cancel(j),
            .stop => while (k.runner.held()) |j| try k.cancel(j),
            .end => k.last = true,
        };
        try k.runner.step(.{ .keeper = k });
        const now = Io.Timestamp.now(k.ctx.io, .awake);
        if (k.runner.busy()) k.busy = now;
        if (k.runner.busy()) return true;
        if (!k.last) return k.busy.durationTo(now).toMilliseconds() < IDLE_MS;
        try k.say(.{ .over = .{} });
        return false;
    }

    fn cancel(k: *Keeper, j: u32) !void {
        if (!try k.runner.drop(j)) return;
        try k.ended.put(k.ctx.gpa, j, {});
        try k.say(.{ .cancelled = j });
    }
};

/// `schemify --keep <dir>`: the whole life of a keeper; its exit code.
pub fn main(ctx: *const platform.Context, dir: []const u8) !u8 {
    if (!std.fs.path.isAbsolute(dir)) return 2;
    // A session of its own: closing the terminal or the window's session does not reach it.
    _ = linux.setsid();
    const k = switch (try Keeper.create(ctx, dir)) {
        .ok => |x| x,
        .err => |why| {
            std.log.err("{s}: {s}", .{ dir, why });
            return 1;
        },
    };
    defer k.destroy();
    while (try k.step()) try ctx.io.sleep(.fromMilliseconds(NAP_MS), .awake);
    return 0;
}
