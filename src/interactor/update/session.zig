//! The app's update-check session: it takes the editor's ask (`Editor.update.ask`), runs
//! `check.check` on a lent task (`io.concurrent`) so a frame never waits on the network, polls it
//! every frame, and lands the answer in the editor (`update_cmd.land`): a newer release, up to
//! date, or a refusal.
//!
//! A build with no key (`update.keys` empty) refuses every manifest: the session says so up
//! front ("updates are not signed yet") and fetches nothing. Nothing is ever downloaded or
//! installed either way. A check asked
//! while one runs is the same check.
//!
//! Memory: the job owns an arena for the fetched text and the answer; the session frees it
//! after landing. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const update = @import("../../entity/update/manifest.zig");
const platform = @import("../platform/platform.zig");
const editor = @import("../commands/editor.zig");
const check = @import("check.zig");
const startup_file = @import("startup.zig");

const Editor = editor.Editor;
const update_cmd = editor.update_cmd;
const Outcome = update_cmd.Outcome;

/// What the session checks against.
pub const Setup = struct {
    /// The stable channel's manifest URL.
    url: []const u8 = update.stable_url,
    /// The keys a manifest must be signed with.
    keys: []const update.Key = update.keys,
    /// The state directory holding the rollback mark; empty: none.
    state: []const u8 = "",
    /// The running build's version.
    running: update.Version = update.Version.parse(update.running).?,
    /// The clock, seconds since 1970 (tests); null: the system's.
    now: ?i64 = null,
};

/// The answer when no key is trusted (no manifest can be verified) and what it means.
pub const UNSIGNED = "Update check: updates are not signed yet";
/// See `UNSIGNED`.
pub const UNSIGNED_WHY = "No release key is trusted yet, so no release can be verified. " ++
    "Nothing was fetched or installed.";

/// What a finished check says.
const Answer = struct { outcome: Outcome, line: []const u8, detail: []const u8 };

/// A lent task's answer and the flag it raises when done.
const Job = struct {
    arena: std.heap.ArenaAllocator,
    done: std.atomic.Value(bool) = .init(false),
    out: Answer = undefined,
    task: ?std.Io.Future(void) = null,
};

/// The check session.
pub const Session = struct {
    gpa: Allocator,
    ctx: platform.Context,
    setup: Setup,
    job: ?*Job = null,

    /// A session over `setup` (texts borrowed for its life).
    pub fn create(
        gpa: Allocator,
        ctx: *const platform.Context,
        setup: Setup,
    ) Allocator.Error!*Session {
        const s = try gpa.create(Session);
        s.* = .{ .gpa = gpa, .ctx = ctx.*, .setup = setup };
        return s;
    }

    /// Waits for the task and frees the session.
    pub fn destroy(s: *Session) void {
        if (s.job) |j| s.drop(j);
        s.gpa.destroy(s);
    }

    /// One frame: starts the editor's ask, lands a finished check. Returns whether a task
    /// still runs (the window should wake).
    pub fn frame(s: *Session, e: *Editor) Allocator.Error!bool {
        if (e.update.ask) {
            e.update.ask = false;
            if (s.job == null) try s.start(e);
        }
        const j = s.job orelse return false;
        if (!j.done.load(.acquire)) return true;
        if (j.task) |*t| t.await(s.ctx.io);
        j.task = null;
        try update_cmd.land(e, j.out.outcome, j.out.line, j.out.detail);
        s.drop(j);
        s.job = null;
        return false;
    }

    /// The daily startup check (`check_app_updates` on): asks quietly unless this key was
    /// checked in the last day; the check is recorded in `<state>/update-checks`.
    pub fn startup(s: *Session, e: *Editor) Allocator.Error!void {
        assert(s.setup.url.len > 0);
        if (s.setup.state.len == 0) return;
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try std.fs.path.join(a, &.{ s.setup.state, startup_file.FILE });
        const text = switch (try platform.fs.read(s.ctx.io, a, path)) {
            .ok => |t| t,
            .err => "",
        };
        const now: u64 = @intCast(s.nowS());
        const key = try std.fmt.allocPrint(a, "schemify-app {s}", .{s.setup.url});
        if (!startup_file.due(text, key, now)) return;
        const next = try startup_file.record(a, text, key, now);
        const own_path = try e.gpa.dupe(u8, path);
        errdefer e.gpa.free(own_path);
        const bytes = try e.gpa.dupe(u8, next);
        errdefer e.gpa.free(bytes);
        try e.saves.plain.append(e.gpa, .{ .path = own_path, .bytes = bytes, .append = false });
        e.update.quiet = true;
        e.update.ask = true;
        e.update.outcome = .checking;
    }

    fn start(s: *Session, e: *Editor) Allocator.Error!void {
        if (s.setup.keys.len == 0) {
            return update_cmd.land(e, .unsigned, UNSIGNED, UNSIGNED_WHY);
        }
        const j = try s.gpa.create(Job);
        j.* = .{ .arena = .init(s.gpa) };
        s.job = j;
        const now = s.nowS();
        const state: ?[]const u8 = if (s.setup.state.len > 0) s.setup.state else null;
        const q: check.Query = .{
            .url = s.setup.url,
            .keys = s.setup.keys,
            .state = state,
            .running = s.setup.running,
            .now = now,
        };
        j.task = s.ctx.io.concurrent(task, .{ j, &s.ctx, q }) catch blk: {
            task(j, &s.ctx, q); // no concurrency: check here, now
            break :blk null;
        };
        assert(j.task != null or j.done.load(.acquire));
    }

    fn nowS(s: *const Session) i64 {
        return s.setup.now orelse @as(i64, @intCast(platform.env.unixMs(s.ctx.io) / 1000));
    }

    fn drop(s: *Session, j: *Job) void {
        if (j.task) |*t| t.await(s.ctx.io);
        j.arena.deinit();
        s.gpa.destroy(j);
    }
};

/// Runs the check on a lent thread; writes only `j`.
fn task(j: *Job, ctx: *const platform.Context, q: check.Query) void {
    defer j.done.store(true, .release);
    const a = j.arena.allocator();
    j.out = answer(ctx, a, q) catch .{
        .outcome = .refused,
        .line = "update check: out of memory",
        .detail = "",
    };
}

/// The check's result as the dialog and the status line say it (all in `a`).
pub fn answer(ctx: *const platform.Context, a: Allocator, q: check.Query) Allocator.Error!Answer {
    const got = try check.check(ctx, a, q);
    const line = try check.message(a, got, q.running);
    const ascii = try update_cmd.ascii(a, line);
    switch (got) {
        .err => return .{ .outcome = .refused, .line = ascii, .detail = "Nothing was installed" },
        .ok => |f| switch (f) {
            .current => return .{ .outcome = .current, .line = ascii, .detail = "Up to date" },
            .newer => |m| {
                const notes = try update_cmd.ascii(a, m.notes);
                const d = try std.fmt.allocPrint(a, "Release notes: {s}", .{notes});
                return .{ .outcome = .offer, .line = ascii, .detail = d };
            },
        },
    }
}
