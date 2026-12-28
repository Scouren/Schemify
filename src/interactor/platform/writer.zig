//! `Writer`: the editor's file writes off the frame thread: saves, journal appends and deletes,
//! small state files. A replace-by-rename can block for seconds on a busy disk, so the frame queues
//! the bytes and one lent worker task does the I/O in queue order (an append lands before the save
//! that follows it).
//!
//! Data: a bounded queue of `WRITES_MAX` jobs (a 65th blocks the caller until the worker takes
//! one); a first-error slot for jobs without a ticket, reported once by the next `write`, `append`,
//! `remove` or `flush`; `Saved` outcomes in queue order. Jobs own their bytes (`ctx.gpa`); a save
//! hands its bytes back. `deinit` waits for every queued job. The worker is idle-blocked on the
//! queue, never polling.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("platform.zig");
const fs = @import("fs.zig");

/// Jobs queued at most.
pub const WRITES_MAX = 64;

/// A queued save, named in its `Saved` outcome.
pub const Ticket = enum(u64) { _ };

/// A save's outcome; `bytes` and `err` belong to the caller (`ctx.gpa`).
pub const Saved = struct {
    ticket: Ticket,
    /// The bytes it wrote (or failed to write), handed back.
    bytes: []u8,
    /// The error text when the file was not replaced.
    err: ?[]const u8,
};

const Job = union(enum) {
    write: Owned,
    append: Owned,
    remove: []u8,
    save: struct { ticket: Ticket, path: []u8, bytes: []u8 },
    flush: *Io.Event,
};

const Owned = struct { path: []u8, bytes: []u8 };

pub const Writer = struct {
    io: Io,
    gpa: Allocator,
    slots: [WRITES_MAX]Job,
    queue: Io.Queue(Job),
    worker: Io.Future(void),
    mutex: Io.Mutex,
    /// The first failure of a job without a ticket since it was last reported.
    failed: ?[]const u8,
    done: std.ArrayList(Saved),
    next: u64,
    /// Saves queued whose outcome has not been taken.
    saving: u32,

    /// Starts the worker on a lent concurrent task. `w` must not move until `deinit`.
    pub fn init(w: *Writer, ctx: *const platform.Context) Io.ConcurrentError!void {
        assert(ctx.environ.count() < std.math.maxInt(u32));
        w.* = .{
            .io = ctx.io,
            .gpa = ctx.gpa,
            .slots = undefined,
            .queue = undefined,
            .worker = undefined,
            .mutex = .init,
            .failed = null,
            .done = .empty,
            .next = 0,
            .saving = 0,
        };
        w.queue = .init(&w.slots);
        w.worker = try w.io.concurrent(work, .{w});
        assert(w.queue.capacity() == WRITES_MAX);
    }

    /// Lets the worker drain the queue, waits for it, and frees outcomes not taken.
    pub fn deinit(w: *Writer) void {
        assert(w.saving >= w.done.items.len);
        assert(w.next >= w.saving);
        w.queue.close(w.io);
        w.worker.await(w.io);
        for (w.done.items) |s| w.freeSaved(s);
        w.done.deinit(w.gpa);
        if (w.failed) |f| w.gpa.free(f);
        w.* = undefined;
    }

    fn freeSaved(w: *Writer, s: Saved) void {
        assert(s.err == null or s.err.?.len > 0);
        assert(@backingInt(s.ticket) < w.next);
        w.gpa.free(s.bytes);
        if (s.err) |e| w.gpa.free(e);
    }

    /// Queues `bytes` (owned by `ctx.gpa`, taken) to replace `path` atomically. Returns the
    /// first earlier failure without a ticket (the caller frees it), else null.
    pub fn write(w: *Writer, path: []const u8, bytes: []u8) Allocator.Error!?[]const u8 {
        assert(w.next >= w.saving);
        assert(path.len > 0);
        try w.send(.{ .write = .{ .path = try w.gpa.dupe(u8, path), .bytes = bytes } });
        return w.report();
    }

    /// Queues `bytes` (taken) to be appended to `path`; as `write`.
    pub fn append(w: *Writer, path: []const u8, bytes: []u8) Allocator.Error!?[]const u8 {
        assert(w.next >= w.saving);
        assert(path.len > 0);
        try w.send(.{ .append = .{ .path = try w.gpa.dupe(u8, path), .bytes = bytes } });
        return w.report();
    }

    /// Queues the deletion of `path`; a missing file is no failure. As `write`.
    pub fn remove(w: *Writer, path: []const u8) Allocator.Error!?[]const u8 {
        assert(w.next >= w.saving);
        assert(path.len > 0);
        try w.send(.{ .remove = try w.gpa.dupe(u8, path) });
        return w.report();
    }

    /// Queues `bytes` (taken) to replace `path` atomically; its outcome names the ticket.
    pub fn save(w: *Writer, path: []const u8, bytes: []u8) Allocator.Error!Ticket {
        assert(path.len > 0);
        const ticket: Ticket = @fromBackingInt(@intCast(w.next));
        w.next += 1;
        w.saving += 1;
        const p = try w.gpa.dupe(u8, path);
        try w.send(.{ .save = .{ .ticket = ticket, .path = p, .bytes = bytes } });
        assert(w.saving > 0);
        return ticket;
    }

    /// The next save's outcome, in queue order; null while none has landed.
    pub fn takeSaved(w: *Writer) ?Saved {
        assert(w.next >= w.saving);
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        if (w.done.items.len == 0) return null;
        assert(w.saving > 0);
        w.saving -= 1;
        return w.done.orderedRemove(0);
    }

    /// Waits until every job queued before this call is done. As `write`.
    pub fn flush(w: *Writer) Allocator.Error!?[]const u8 {
        assert(w.next >= w.saving);
        var ev: Io.Event = .unset;
        try w.send(.{ .flush = &ev });
        ev.waitUncancelable(w.io);
        assert(ev.isSet());
        return w.report();
    }

    fn send(w: *Writer, job: Job) Allocator.Error!void {
        assert(w.queue.capacity() == WRITES_MAX);
        assert(w.next >= w.saving);
        // tidy: allow(swallowed-error) the queue closes only in deinit, after the last send
        w.queue.putOneUncancelable(w.io, job) catch unreachable;
    }

    fn report(w: *Writer) ?[]const u8 {
        assert(w.next >= w.saving);
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        const f = w.failed;
        w.failed = null;
        return f;
    }
};

/// The worker: runs jobs until the queue closes and is empty.
fn work(w: *Writer) void {
    assert(w.queue.capacity() == WRITES_MAX);
    assert(w.done.items.len == 0);
    // Bounded by the queue's lifetime: `getOne` fails once it is closed and drained.
    while (w.queue.getOneUncancelable(w.io)) |job| {
        run(w, job) catch {
            w.mutex.lockUncancelable(w.io);
            defer w.mutex.unlock(w.io);
            if (w.failed == null) w.failed = w.gpa.dupe(u8, "out of memory") catch null;
        };
    } else |_| {}
}

fn run(w: *Writer, job: Job) Allocator.Error!void {
    assert(w.queue.capacity() == WRITES_MAX);
    const io = w.io;
    const gpa = w.gpa;
    const err: ?[]const u8 = switch (job) {
        .write => |o| e: {
            defer free2(gpa, o);
            break :e try fs.writeAtomic(io, gpa, o.path, o.bytes);
        },
        .append => |o| e: {
            defer free2(gpa, o);
            break :e try fs.append(io, gpa, o.path, o.bytes);
        },
        .remove => |p| e: {
            defer gpa.free(p);
            break :e if (fs.exists(io, p)) try fs.remove(io, gpa, p) else null;
        },
        .save => |s| {
            defer gpa.free(s.path);
            const r = try fs.writeAtomic(io, gpa, s.path, s.bytes);
            w.mutex.lockUncancelable(io);
            defer w.mutex.unlock(io);
            try w.done.append(gpa, .{ .ticket = s.ticket, .bytes = s.bytes, .err = r });
            return;
        },
        .flush => |ev| {
            ev.set(io);
            return;
        },
    };
    const e = err orelse return;
    assert(e.len > 0);
    w.mutex.lockUncancelable(io);
    defer w.mutex.unlock(io);
    if (w.failed == null) w.failed = e else gpa.free(e);
}

fn free2(gpa: Allocator, o: Owned) void {
    assert(o.path.len > 0);
    assert(o.path.len < std.fs.max_path_bytes);
    gpa.free(o.path);
    gpa.free(o.bytes);
}
