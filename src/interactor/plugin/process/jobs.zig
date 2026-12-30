//! The tool half of the process host (`Host`'s `startTool`, `pollTool`, `stopTool`, `callTool`,
//! `progressOf`): a tool call is a line with the verbatim JSON arguments to a plugin's child,
//! answered by progress lines and one result, so a long job costs the frame nothing, and
//! `callTool` waits for a short one. `route` hands each line the child wrote to its job,
//! `orphan` fails the jobs of a child that is gone, and a job past its limit stops the child
//! (`expire`). The entry points take `Host.lock`; the functions marked "lock held" run under it.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const proto = @import("protocol.zig");
const worker_mod = @import("worker.zig");
const host_mod = @import("host.zig");
const starts = @import("starts.zig");

const Host = host_mod.Host;
const Plugin = host_mod.Plugin;

/// Jobs one plugin holds at once.
const JOBS_MAX = 16;
/// Bytes of a job's progress line kept.
const PROGRESS_MAX = 240;

/// Whether job `ticket` of `p` is still running.
fn runs(p: *const Plugin, ticket: u32) bool {
    for (p.jobs.items) |j| if (j.id == ticket) return j.running;
    return false;
}

/// Sends tool `name` of plugin `i` with the verbatim JSON `args`; the job's ticket, or why not. A
/// child that does not run is started, and the call is sent once it is up: nothing waits here.
pub fn startTool(
    h: *Host,
    i: usize,
    name: []const u8,
    args: []const u8,
) Allocator.Error!platform.Res(u32) {
    return startToolFor(h, i, name, args, h.job_ms);
}

/// `startTool` of a job that may run `ms` (its `timeout_s` and a minute, when that is more).
pub fn startToolFor(
    h: *Host,
    i: usize,
    name: []const u8,
    args: []const u8,
    ms: u32,
) Allocator.Error!platform.Res(u32) {
    h.lock.lockUncancelable(h.io);
    defer h.lock.unlock(h.io);
    return begin(h, i, name, args, ms);
}

/// `startTool` of a short tool, which `callTool` would wait for: refused as there while a long job
/// runs, stopped after as long.
pub fn startShort(
    h: *Host,
    i: usize,
    name: []const u8,
    args: []const u8,
) Allocator.Error!platform.Res(u32) {
    h.lock.lockUncancelable(h.io);
    defer h.lock.unlock(h.io);
    const p = h.plugins.items[i];
    pump(h, p, 0, null);
    for (p.jobs.items) |j| if (j.running and j.kind == .long) return .{ .err = BUSY };
    const got = try begin(h, i, name, args, h.tool_ms);
    if (got == .ok) p.jobs.items[p.jobs.items.len - 1].kind = .short;
    return got;
}

const BUSY = "busy: wait for the running task (task.list)";

/// Sends the call; lock held.
fn begin(
    h: *Host,
    i: usize,
    name: []const u8,
    args: []const u8,
    ms: u32,
) Allocator.Error!platform.Res(u32) {
    const p = h.plugins.items[i];
    if (p.jobs.items.len >= JOBS_MAX) return .{ .err = "too many jobs of this plugin" };
    if (!starts.wake(h, p)) return .{ .err = p.refusal() };
    const id = p.nextId();
    _ = h.scratch.reset(.retain_capacity);
    const line = try proto.tool(h.scratch.allocator(), id, name, args);
    if (line.len > worker_mod.LINE_MAX) return .{ .err = "the arguments are over 64 KiB" };
    const limit = @max(ms, try proto.timeoutMs(h.scratch.allocator(), args));
    try p.jobs.ensureUnusedCapacity(h.gpa, 1);
    if (p.greeted) {
        if (!p.worker.send(h.io, line)) return .{ .err = "the plugin process is gone" };
    } else {
        try p.queue.ensureUnusedCapacity(h.gpa, 1);
        p.queue.appendAssumeCapacity(.{ .line = try h.gpa.dupe(u8, line) });
    }
    p.jobs.appendAssumeCapacity(.{ .id = id, .limit_ms = limit });
    return .{ .ok = id };
}

/// The answer of job `ticket` of plugin `i` once it came (the result JSON text, or the
/// failure), null while it runs. Reads what the child wrote without waiting. An answer is
/// given once; its text is copied into `a`. A child past its job's limit is stopped here.
pub fn pollTool(
    h: *Host,
    a: Allocator,
    i: usize,
    ticket: u32,
) Allocator.Error!?platform.Res([]const u8) {
    h.lock.lockUncancelable(h.io);
    defer h.lock.unlock(h.io);
    const p = h.plugins.items[i];
    pump(h, p, 0, null);
    try expire(h, p);
    const at = for (p.jobs.items, 0..) |j, k| {
        if (j.id == ticket) break k;
    } else return .{ .err = "no such job" };
    const j = p.jobs.items[at];
    if (j.running) return null;
    defer h.gpa.free(j.text);
    defer h.gpa.free(j.progress);
    _ = p.jobs.orderedRemove(at);
    const text = try a.dupe(u8, j.text);
    return if (j.ok) .{ .ok = text } else .{ .err = text };
}

/// Stops the child of plugin `i` when job `ticket` is the one it works on (its oldest): the
/// job's `pollTool` answers the failure. A job still queued waits for its turn: its line is
/// with the child already.
pub fn stopTool(h: *Host, i: usize, ticket: u32) void {
    h.lock.lockUncancelable(h.io);
    defer h.lock.unlock(h.io);
    const p = h.plugins.items[i];
    for (p.jobs.items) |j| if (j.running) {
        if (j.id == ticket) kill(h, p);
        return;
    };
}

/// The host's own kill of a child: no crash, so it does not use up the restarts. Lock held.
fn kill(h: *Host, p: *Plugin) void {
    p.worker.stop(h.io);
    p.restarts -|= 1;
    orphan(h, p);
}

/// Stops the child when the job it works on is past its limit. Lock held.
fn expire(h: *Host, p: *Plugin) Allocator.Error!void {
    if (p.starting()) return; // `greet` has a limit of its own
    const j = for (p.jobs.items) |*j| {
        if (j.running) break j;
    } else return;
    const now = std.Io.Timestamp.now(h.io, .awake);
    if (p.head != j.id) {
        p.head = j.id;
        p.head_since = now;
    }
    if (p.head_since.durationTo(now).toMilliseconds() <= j.limit_ms) return;
    j.text = try std.fmt.allocPrint(h.gpa, "no result in {d} s: the plugin process was " ++
        "stopped", .{@divTrunc(j.limit_ms, 1000)});
    j.ok = false;
    j.running = false;
    kill(h, p);
}

/// `startTool` and a wait of at most `TOOL_MS` a line (a short tool), after its child's handshake
/// if that is still to come. A child that does not answer in time is killed and fails the call; its
/// next call starts it again. A child that
/// works on another job is left to it and the call refused: the caller is the frame.
pub fn callTool(
    h: *Host,
    a: Allocator,
    i: usize,
    name: []const u8,
    args: []const u8,
) Allocator.Error!platform.Res([]const u8) {
    assert(i < h.plugins.items.len);
    assert(h.tool_ms > 0);
    const p = h.plugins.items[i];
    const ticket = t: {
        h.lock.lockUncancelable(h.io);
        defer h.lock.unlock(h.io);
        pump(h, p, 0, null); // a job that has answered does not count
        for (0..p.jobs.items.len) |k| {
            const j = p.jobs.items[k]; // `pump` takes none away
            if (j.running and j.kind == .short) pump(h, p, h.tool_ms, j.id);
            if (p.jobs.items[k].running) return .{ .err = BUSY };
        }
        const got = try begin(h, i, name, args, h.job_ms);
        if (got == .err) return .{ .err = got.err };
        pump(h, p, h.tool_ms, got.ok);
        break :t got.ok;
    };
    if (try pollTool(h, a, i, ticket)) |done| return done;
    h.lock.lockUncancelable(h.io);
    // ponytail: a plugin that sticks on every call restarts at every call.
    kill(h, p);
    h.lock.unlock(h.io);
    _ = try pollTool(h, a, i, ticket); // drops the failed job
    return .{ .err = "no result in 60 s: the plugin process was stopped" };
}

/// The latest `progress` line of job `ticket` of plugin `i`, cut to `buf` (empty: none yet).
pub fn progressOf(h: *Host, i: usize, ticket: u32, buf: []u8) []const u8 {
    h.lock.lockUncancelable(h.io);
    defer h.lock.unlock(h.io);
    const p = h.plugins.items[i];
    pump(h, p, 0, null);
    for (p.jobs.items) |j| if (j.id == ticket) {
        const n = @min(j.progress.len, buf.len);
        @memcpy(buf[0..n], j.progress[0..n]);
        return buf[0..n];
    };
    return buf[0..0];
}

/// Reads the child's lines and hands each to its job: with `ticket` until that job has its
/// answer (each of its own lines may take `wait_ms`: progress keeps a long job alive, another
/// job's chatter does not), without until no line is waiting (`wait_ms` 0). A child that is
/// starting is greeted first, waited for with `ticket` only.
fn pump(h: *Host, p: *Plugin, wait_ms: u32, ticket: ?u32) void {
    starts.greet(h, p, if (ticket == null) 0 else host_mod.HELLO_MS);
    if (p.starting()) return;
    // A line per pass; ends on the answer, a timeout or the end of the child.
    var since = std.Io.Timestamp.now(h.io, .awake);
    while (p.worker.alive()) {
        if (ticket) |t| if (!runs(p, t)) return;
        const gone = since.durationTo(std.Io.Timestamp.now(h.io, .awake)).toMilliseconds();
        const left = wait_ms -| @as(u32, @intCast(std.math.clamp(gone, 0, wait_ms)));
        const line = switch (p.worker.next(h.io, left)) {
            .line => |l| l,
            .timeout => return,
            .gone, .too_long => return orphan(h, p),
        };
        _ = h.scratch.reset(.retain_capacity);
        const m = (proto.parseMsg(h.scratch.allocator(), line) catch return) orelse continue;
        if (ticket == m.id) since = std.Io.Timestamp.now(h.io, .awake);
        _ = route(h, p, m);
    }
    orphan(h, p);
}

/// Delivers `m` to its job; whether that finished a job.
pub fn route(h: *Host, p: *Plugin, m: proto.Msg) bool {
    if (m.id == 0) return false; // the child's line: no call has id 0
    assert(p.jobs.items.len <= JOBS_MAX);
    h.noteReads(p, m.reads);
    for (p.jobs.items) |*j| if (j.id == m.id) {
        switch (m.body) {
            .progress => |line| {
                h.gpa.free(j.progress);
                j.progress = h.gpa.dupe(u8, line[0..@min(line.len, PROGRESS_MAX)]) catch &.{};
                return false;
            },
            .result => |r| {
                j.text = h.gpa.dupe(u8, r.text) catch return false;
                if (r.reload) h.reload();
            },
            .err => |f| j.text = h.gpa.dupe(u8, f.msg) catch return false,
            .ok => return false,
        }
        j.ok = m.body == .result;
        j.running = false;
        return true;
    };
    return false;
}

/// The child is gone: its running jobs fail.
pub fn orphan(h: *Host, p: *Plugin) void {
    fail(h, p, "the plugin process exited");
}

/// Fails the running jobs of `p` with `why` and drops what waited to be sent. Lock held.
pub fn fail(h: *Host, p: *Plugin, why: []const u8) void {
    for (p.queue.items) |q| h.gpa.free(q.line);
    p.queue.clearRetainingCapacity();
    for (p.jobs.items) |*j| if (j.running) {
        j.text = h.gpa.dupe(u8, why) catch &.{};
        j.ok = false;
        j.running = false;
    };
}
