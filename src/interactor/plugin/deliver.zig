//! The frame-spine transform: the plugin table, encoded events and the snapshots in -> request
//! queues, contribution sets, the composition and health out, one event of one plugin at a time.
//! Never fails on guest input: every plugin misbehaviour is a `Fault`; only host memory exhaustion
//! is an error. Asserts the snapshots agree.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../abi/abi.zig");
const plugin = @import("plugin.zig");
const host = @import("host.zig");
const imports = @import("imports.zig");
const runtime = @import("runtime.zig");
const worker = @import("worker.zig");
const intake_ = @import("intake.zig");
const requests = @import("requests.zig");
const Plugins = host.Plugins;
const PluginEvents = @import("events.zig").PluginEvents;
const Echo = worker.Echo;

/// How `pollJob` treats a worker event that has not finished.
pub const Join = enum { wait, if_finished };

/// Takes in finished worker events, delivers queued host events and the events that waited
/// for a worker, then `events` in order (broadcasts to every plugin in composition order),
/// quarantines plugins that aborted `quarantine_after` calls in a row, and recomposes.
pub fn deliver(
    p: *Plugins,
    events: *const PluginEvents,
    snap: *const abi.Snapshots,
    q: *requests.RequestQueues,
) Allocator.Error!void {
    assert(snap.check() == null);
    assert(events.len() <= plugin.events_max);
    for (0..p.rows.len) |r| {
        try pollJob(p, r, .if_finished, snap, q);
        try deliverWaiting(p, r, snap, q);
    }
    for (0..events.len()) |i| {
        const item = events.get(i);
        if (item.target) |id| {
            const r = p.row(id) orelse {
                try p.report.fault(p.gpa, id, .gone, "event for a plugin that is not loaded", .{});
                continue;
            };
            p.rows.items(.given)[r] += 1;
            try deliverOne(p, r, item.bytes, .rejections, snap, q);
        } else {
            for (0..p.rows.len) |r| {
                p.rows.items(.given)[r] += 1;
                try deliverOne(p, r, item.bytes, .rejections, snap, q);
            }
        }
    }
    try p.quarantine();
    try p.recompose();
    assert(p.composed_epoch == p.contribution_sets.epoch());
    p.assertRows();
}

/// Delivers row `r`'s host events, then the events that waited for its worker, in order.
fn deliverWaiting(
    p: *Plugins,
    r: usize,
    snap: *const abi.Snapshots,
    q: *requests.RequestQueues,
) Allocator.Error!void {
    const id = p.rows.items(.id)[r];
    var queue: std.ArrayList(host.Pending) = .empty;
    defer {
        for (queue.items) |e| p.gpa.free(e.bytes);
        queue.deinit(p.gpa);
    }
    const hosted = try take(p.gpa, &p.pending, id, &queue);
    p.rows.items(.given)[r] += hosted; // deferred ones were counted already
    _ = try take(p.gpa, &p.deferred, id, &queue);
    for (queue.items) |e| try deliverOne(p, r, e.bytes, e.echo, snap, q);
    assert(p.rows.items(.finished)[r] <= p.rows.items(.given)[r]);
}

/// Moves `id`'s entries of `list`, in order, to the end of `out`; returns how many.
// tidy: allow-fn(allocation-in-loop) moves the waiting events, count unknown
fn take(
    gpa: Allocator,
    list: *std.ArrayList(host.Pending),
    id: u32,
    out: *std.ArrayList(host.Pending),
) Allocator.Error!usize {
    const before = out.items.len;
    var kept: usize = 0;
    for (list.items) |e| {
        if (e.plugin != id) {
            list.items[kept] = e;
            kept += 1;
            continue;
        }
        out.append(gpa, e) catch |err| {
            gpa.free(e.bytes);
            return err;
        };
    }
    list.shrinkRetainingCapacity(kept);
    assert(out.items.len >= before);
    return out.items.len - before;
}

/// Runs one event through row `r` and takes its outputs in; a busy row defers it, a worker
/// row starts a job.
pub fn deliverOne(
    p: *Plugins,
    r: usize,
    event: []const u8,
    echo: Echo,
    snap: *const abi.Snapshots,
    q: *requests.RequestQueues,
) Allocator.Error!void {
    assert(r < p.rows.len);
    assert(event.len > 0);
    if (p.rows.items(.job)[r] != null) return deferEvent(p, r, event, echo);
    if (p.rows.items(.mode)[r] == .worker) return startJob(p, r, event, echo, snap, q);
    const ctx = p.rows.items(.ctx)[r];
    assert(!ctx.live);
    assert(ctx.staged.isEmpty());
    ctx.snapshots = snap;
    ctx.live = true;
    ctx.room = .left(q);
    const result = runtime.runEvent(
        p.gpa,
        p.rows.items(.instance)[r].?,
        ctx,
        event,
        p.rows.items(.fuel)[r],
        &p.scratch,
    );
    ctx.live = false;
    ctx.snapshots = null;
    try takeIn(
        p,
        r,
        .{ .result = result, .output = p.scratch.items, .event = event, .echo = echo },
        snap,
        q,
    );
}

/// Takes in row `r`'s worker event once it finished; `.wait` blocks until it does.
pub fn pollJob(
    p: *Plugins,
    r: usize,
    join: Join,
    snap: *const abi.Snapshots,
    q: *requests.RequestQueues,
) Allocator.Error!void {
    const job = p.rows.items(.job)[r] orelse return;
    if (join == .if_finished and !job.finished()) return;
    job.join();
    defer job.destroy();
    assert(p.rows.items(.instance)[r] == null);
    p.rows.items(.instance)[r] = job.instance;
    p.rows.items(.job)[r] = null;
    p.jobs_done +%= 1;
    try takeIn(
        p,
        r,
        .{ .result = job.result, .output = job.output.items, .event = job.event, .echo = job.echo },
        snap,
        q,
    );
    assert(p.rows.items(.job)[r] == null);
}

/// What one event of a row produced.
const Ran = struct {
    result: runtime.RunError!void,
    output: []const u8,
    event: []const u8,
    echo: Echo,
};

/// Takes in what one event of row `r` produced: faults, then (unless it aborted) its staged
/// requests and output records; rejections are echoed
fn takeIn(
    p: *Plugins,
    r: usize,
    ran: Ran,
    snap: *const abi.Snapshots,
    q: *requests.RequestQueues,
) Allocator.Error!void {
    const id = p.rows.items(.id)[r];
    p.rows.items(.finished)[r] += 1;
    assert(p.rows.items(.finished)[r] <= p.rows.items(.given)[r]);
    const ctx = p.rows.items(.ctx)[r];
    defer ctx.staged.reset();
    try p.drainFaults(r);
    ran.result catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return aborted(p, r, abi.codeOf(@errorCast(e)), ran.event);
    };
    p.rows.items(.strikes)[r] = 0;
    try commit(q, &ctx.staged);
    var rejections: std.ArrayList(intake_.Rejection) = .empty;
    defer rejections.deinit(p.gpa);
    var arena: std.heap.ArenaAllocator = .init(p.gpa);
    defer arena.deinit();
    const commands = q.commands.items.len;
    _ = try intake_.intake(p.gpa, id, ran.output, snap, .{
        .contributions = &p.contribution_sets,
        .queues = q,
        .rejections = &rejections,
    });
    // `command` records need the `commands` grant: without it each is rejected.
    if (!ctx.grants.has(.commands)) {
        try rejections.ensureUnusedCapacity(p.gpa, q.commands.items.len - commands);
        for (q.commands.items[commands..]) |c| {
            // tidy: allow(allocation-in-loop) the record text lives in this intake's arena
            const record = try std.fmt.allocPrint(arena.allocator(), "command {s}", .{c.name});
            rejections.appendAssumeCapacity(.{ .plugin = id, .code = .denied, .record = record });
        }
        q.commands.shrinkRetainingCapacity(commands);
    }
    assert(q.commands.items.len <= 2 * plugin.commands_max);
    for (rejections.items) |rej| try reject(p, r, rej, ran.echo);
}

/// An aborted event: one fault naming the event, a strike; its outputs are discarded.
fn aborted(p: *Plugins, r: usize, code: abi.Code, event: []const u8) Allocator.Error!void {
    const line = event[0 .. std.mem.indexOfScalar(u8, event, '\n') orelse event.len];
    const prefix = "event ";
    const rest = if (std.mem.startsWith(u8, line, prefix)) line[prefix.len..] else line;
    var kind: std.ArrayList(u8) = .empty;
    defer kind.deinit(p.gpa);
    try abi.appendLossy(p.gpa, rest[0..@min(rest.len, 128)], &kind);
    const name = p.rows.items(.name)[r];
    const id = p.rows.items(.id)[r];
    if (code == .fuel) {
        const fmt = "{s}: {s}: out of fuel (budget {d}), outputs discarded";
        try p.report.fault(p.gpa, id, code, fmt, .{
            name, kind.items, p.rows.items(.fuel)[r],
        });
    } else {
        try p.report.fault(p.gpa, id, code, "{s}: {s}: aborted ({s}), outputs discarded", .{
            name, kind.items, code.debugName(),
        });
    }
    p.strike(r, code);
    assert(p.rows.items(.strikes)[r] > 0);
}

/// One rejection: a fault, and unless `echo` is silent an `Event.rejected` for the plugin.
fn reject(p: *Plugins, r: usize, rej: intake_.Rejection, echo: Echo) Allocator.Error!void {
    const id = p.rows.items(.id)[r];
    assert(rej.record.len <= plugin.reject_echo_bytes);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(p.gpa);
    try text.appendSlice(p.gpa, "rejected: ");
    try abi.appendLossy(p.gpa, rej.record, &text);
    try p.report.faultOwned(p.gpa, id, rej.code, try text.toOwnedSlice(p.gpa));
    if (echo == .silent) return;
    var waiting: usize = 0;
    for (p.pending.items) |e| waiting += @intFromBool(e.plugin == id);
    if (waiting >= plugin.pending_max) {
        return p.report.fault(p.gpa, id, .space, "Rejected event dropped", .{});
    }
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(p.gpa);
    const ev: abi.Event = .{ .rejected = .{ .code = rej.code, .record = rej.record } };
    ev.encode(&bytes, p.gpa) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Parse => unreachable, // `rejected` carries no identifier
    };
    const owned = try bytes.toOwnedSlice(p.gpa);
    errdefer p.gpa.free(owned);
    try p.pending.append(p.gpa, .{ .plugin = id, .bytes = owned, .echo = .silent });
    assert(waiting < plugin.pending_max);
}

/// Commits staged import requests into the queues (copied into the frame arena), so import
/// logs precede output logs.
// tidy: allow-fn(allocation-in-loop) row dupes into the frame arena
fn commit(q: *requests.RequestQueues, staged: *const imports.Staged) Allocator.Error!void {
    const a = q.allocator();
    // Reserved first: the arena never gives a grown list's old block back.
    try q.io.ensureUnusedCapacity(a, staged.io.items.len);
    try q.evals.ensureUnusedCapacity(a, staged.evals.items.len);
    try q.logs.ensureUnusedCapacity(a, staged.logs.items.len);
    for (staged.io.items) |io| {
        const args = try a.alloc([]const u8, io.args.len);
        for (args, io.args) |*dst, src| dst.* = try a.dupe(u8, src);
        var row = io;
        row.args = args;
        row.data = try a.dupe(u8, io.data);
        q.io.appendAssumeCapacity(row);
    }
    for (staged.evals.items) |ev| {
        var row = ev;
        row.expr = try a.dupe(u8, ev.expr);
        q.evals.appendAssumeCapacity(row);
    }
    for (staged.logs.items) |l| {
        var row = l;
        row.text = try a.dupe(u8, l.text);
        q.logs.appendAssumeCapacity(row);
    }
    // A worker reserved its room when it started: at most one event's worth over.
    assert(q.io.items.len <= 2 * plugin.io_max);
    assert(q.logs.items.len <= 2 * plugin.logs_max);
}

/// Queues an event behind row `r`'s running worker event.
fn deferEvent(p: *Plugins, r: usize, event: []const u8, echo: Echo) Allocator.Error!void {
    const id = p.rows.items(.id)[r];
    assert(p.rows.items(.job)[r] != null);
    var waiting: usize = 0;
    for (p.deferred.items) |e| waiting += @intFromBool(e.plugin == id);
    if (waiting >= plugin.deferred_max) {
        try p.report.fault(p.gpa, id, .space, "event dropped: too many wait for its worker", .{});
        p.rows.items(.finished)[r] += 1;
        return;
    }
    const owned = try p.gpa.dupe(u8, event);
    errdefer p.gpa.free(owned);
    try p.deferred.append(p.gpa, .{ .plugin = id, .bytes = owned, .echo = echo });
    assert(waiting < plugin.deferred_max);
}

/// Moves row `r`'s instance to a worker thread that runs `event` with a copy of `snap`.
fn startJob(
    p: *Plugins,
    r: usize,
    event: []const u8,
    echo: Echo,
    snap: *const abi.Snapshots,
    q: *requests.RequestQueues,
) Allocator.Error!void {
    assert(p.rows.items(.job)[r] == null);
    assert(p.rows.items(.mode)[r] == .worker);
    const instance = p.rows.items(.instance)[r].?;
    const spec: worker.Spec = .{
        .instance = instance,
        .ctx = p.rows.items(.ctx)[r],
        .fuel = p.rows.items(.fuel)[r],
        .event = event,
        .echo = echo,
    };
    const job = worker.spawn(p.gpa, spec, snap, .left(q)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        // ponytail: no thread left; run this event on the caller's thread instead.
        else => {
            p.rows.items(.mode)[r] = .sync;
            return deliverOne(p, r, event, echo, snap, q);
        },
    };
    p.rows.items(.instance)[r] = null;
    p.rows.items(.job)[r] = job;
    assert(p.rows.items(.instance)[r] == null);
}
