//! The command stream between frames: queued commands and the answers of answered commands. The
//! entry points of the CLI `cmd` verb, JSON-RPC, the agent harness and scripted tests.
//!
//! Capacities: ≤ `QUEUED_MAX` queued commands and answers (a full queue
//! refuses with a status line, never grows); ≤ `2 * QUEUED_MAX` answers right after a
//! dispatch. Tickets wrap. Strings
//! are `gpa`-owned. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ed = @import("editor.zig");
const dispatch = @import("dispatch.zig");
const apply = @import("apply.zig");
const Caller = @import("caller.zig").Caller;
const Editor = ed.Editor;

/// Commands (and answers) that wait at most.
pub const QUEUED_MAX = 256;

/// A command queued for the next frame.
const Queued = struct { name: []u8, arg: []u8, caller: Caller, ticket: ?u32 };

/// What an answered command said; `status` is null while its plugin event runs.
const Said = struct {
    ticket: u32,
    plugin: ?u32 = null,
    status: ?[]u8 = null,
    /// The plugin's event count right after the delivery that took the command.
    target: ?u64 = null,
    /// The plugin's last log line since that delivery.
    last: ?[]u8 = null,
};

/// A loaded plugin's event counts: given to it, and finished by it.
pub const Counts = struct { id: u32, name: []const u8, given: u64, finished: u64 };

/// The queue's tables.
pub const Queue = struct {
    queued: std.ArrayList(Queued) = .empty,
    said: std.ArrayList(Said) = .empty,
    next_ticket: u32 = 0,

    /// Frees every string.
    pub fn deinit(q: *Queue, gpa: Allocator) void {
        assert(q.queued.items.len <= QUEUED_MAX);
        for (q.queued.items) |c| freeQueued(gpa, c);
        for (q.said.items) |s| freeSaid(gpa, s);
        q.queued.deinit(gpa);
        q.said.deinit(gpa);
        q.* = undefined;
    }
};

/// Queues command `name` with `arg` for the next frame as the command stream's; past
/// `QUEUED_MAX` the status says `<name>: command queue full` and it is dropped.
pub fn command(e: *Editor, name: []const u8, arg: []const u8) Allocator.Error!void {
    if (e.q.queued.items.len >= QUEUED_MAX) return e.sayf("{s}: command queue full", .{name});
    try push(e, name, arg, .stream, null);
    assert(e.q.queued.items.len <= QUEUED_MAX);
}

/// `command` as the person's config asks it (`schemify.cmd`): their code, never their consent.
pub fn configCommand(e: *Editor, name: []const u8, arg: []const u8) Allocator.Error!void {
    if (e.q.queued.items.len >= QUEUED_MAX) return e.sayf("{s}: command queue full", .{name});
    try push(e, name, arg, .config, null);
    e.flags.ui_stale = true; // the frame it runs in
}

/// `command` for a caller that wants the command's own status: returns a ticket for
/// `takeSaid`. A full queue answers the ticket `<name>: command queue full`.
pub fn commandAnswered(e: *Editor, name: []const u8, arg: []const u8) Allocator.Error!u32 {
    return queueAnswered(e, name, arg, .stream);
}

/// `commandAnswered` for the agent harness: the command runs as `.agent`, so consent,
/// settings writes and Lua user commands are refused with a status line.
pub fn agentCommand(e: *Editor, name: []const u8, arg: []const u8) Allocator.Error!u32 {
    return queueAnswered(e, name, arg, .agent);
}

/// The message answered command `ticket` left (the caller owns it): null while it has not
/// run or its plugin event has not completed; "" for a ticket taken already or never
/// issued.
pub fn takeSaid(e: *Editor, ticket: u32) Allocator.Error!?[]u8 {
    const i = for (e.q.said.items, 0..) |s, i| {
        if (s.ticket == ticket) break i;
    } else {
        for (e.q.queued.items) |c| if (c.ticket == ticket) return null;
        return try e.gpa.dupe(u8, "");
    };
    const status = e.q.said.items[i].status orelse return null;
    const s = e.q.said.orderedRemove(i);
    if (s.last) |l| e.gpa.free(l);
    for (e.q.said.items) |x| assert(x.ticket != ticket);
    return status;
}

/// Runs the queued commands in order, recording what each answered one said; a command
/// that says nothing leaves the previous status line. Returns whether any changed.
pub fn dispatchQueued(e: *Editor, reqs: *apply.Reqs) Allocator.Error!bool {
    var changed = false;
    const list = try e.q.queued.toOwnedSlice(e.gpa);
    defer e.gpa.free(list);
    for (list, 0..) |c, k| {
        defer freeQueued(e.gpa, c);
        errdefer for (list[k + 1 ..]) |rest| freeQueued(e.gpa, rest);
        const was = .{ e.session.tabs.said, e.session.tabs.refused };
        const before = try e.session.tabs.takeStatus(e.gpa);
        defer e.gpa.free(before);
        const ran = try dispatch.dispatch(e, reqs, c.name, c.arg, "", c.caller);
        changed = changed or ran.changed;
        if (c.ticket) |t| {
            try e.q.said.ensureUnusedCapacity(e.gpa, 1);
            const status = if (ran.plugin == null) try e.gpa.dupe(u8, e.status()) else null;
            e.q.said.appendAssumeCapacity(.{ .ticket = t, .plugin = ran.plugin, .status = status });
        }
        if (e.status().len == 0) {
            try e.say(before);
            e.session.tabs.said, e.session.tabs.refused = was; // as old as it was
        }
    }
    assert(e.q.queued.items.len == 0);
    assert(e.q.said.items.len <= 2 * QUEUED_MAX);
    return changed;
}

/// After a delivery: answers the waiting plugin commands whose event finished, with the
/// plugin's last line in `logs` (`<plugin>: <text>`) since the delivery that took the
/// command, or "". A plugin missing from `plugins` was unloaded: its last word answers.
pub fn resolveSaid(
    e: *Editor,
    logs: []const []const u8,
    plugins: []const Counts,
) Allocator.Error!void {
    assert(plugins.len <= 255);
    assert(e.q.said.items.len <= 2 * QUEUED_MAX);
    for (e.q.said.items) |*s| {
        if (s.status != null) continue;
        const id = s.plugin.?; // only plugin commands wait
        const c = for (plugins) |p| {
            if (p.id == id) break p;
        } else {
            const word = if (logs.len > 0) logs[logs.len - 1] else "";
            s.status = s.last orelse try e.gpa.dupe(u8, word);
            s.last = null;
            continue;
        };
        var i = logs.len;
        while (i > 0) : (i -= 1) {
            const l = logs[i - 1];
            if (l.len > c.name.len + 1 and std.mem.startsWith(u8, l, c.name) and
                std.mem.startsWith(u8, l[c.name.len..], ": "))
            {
                if (s.last) |old| e.gpa.free(old);
                s.last = try e.gpa.dupe(u8, l);
                break;
            }
        }
        if (s.target == null) s.target = c.given;
        if (c.finished >= s.target.?) {
            s.status = s.last orelse try e.gpa.dupe(u8, "");
            s.last = null;
        }
    }
}

fn queueAnswered(e: *Editor, name: []const u8, arg: []const u8, who: Caller) Allocator.Error!u32 {
    assert(who == .stream or who == .agent);
    const ticket = e.q.next_ticket;
    e.q.next_ticket +%= 1;
    if (e.q.queued.items.len >= QUEUED_MAX or e.q.said.items.len >= QUEUED_MAX) {
        const full = try std.fmt.allocPrint(e.gpa, "{s}: command queue full", .{name});
        defer e.gpa.free(full);
        if (e.q.said.items.len < QUEUED_MAX) {
            try e.q.said.ensureUnusedCapacity(e.gpa, 1);
            const own = try e.gpa.dupe(u8, full);
            e.q.said.appendAssumeCapacity(.{ .ticket = ticket, .status = own });
        }
        try e.say(full);
        assert(e.q.said.items.len <= QUEUED_MAX);
        return ticket;
    }
    try push(e, name, arg, who, ticket);
    return ticket;
}

fn push(
    e: *Editor,
    name: []const u8,
    arg: []const u8,
    who: Caller,
    ticket: ?u32,
) Allocator.Error!void {
    assert(e.q.queued.items.len < QUEUED_MAX);
    try e.q.queued.ensureUnusedCapacity(e.gpa, 1);
    const n = try e.gpa.dupe(u8, name);
    errdefer e.gpa.free(n);
    const a = try e.gpa.dupe(u8, arg);
    e.q.queued.appendAssumeCapacity(.{ .name = n, .arg = a, .caller = who, .ticket = ticket });
    e.flags.ui_stale = true;
}

fn freeQueued(gpa: Allocator, c: Queued) void {
    gpa.free(c.name);
    gpa.free(c.arg);
}

fn freeSaid(gpa: Allocator, s: Said) void {
    if (s.status) |x| gpa.free(x);
    if (s.last) |x| gpa.free(x);
}
