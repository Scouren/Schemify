//! The session's long tasks: work a tool started that outlives its call (runs, layout checks,
//! Python, installs, subagents). The starter adds a row and answers `{task, state: running}`; it
//! finishes the row later with a result or an error; `task.status` reads it. At most `TASKS_MAX`
//! rows: a finished one is dropped oldest first, and a full table of running ones refuses. Cancel
//! is a request the starter polls (`cancelRequested`), never a settlement. Strings are owned in
//! `gpa`; allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../json/json.zig");

/// Rows one session holds.
const TASKS_MAX = 64;
/// Bytes of a task's progress text.
pub const PROGRESS_MAX = 64;

pub const State = enum(u8) { running, done, failed, cancelled };

pub const Task = struct {
    id: u32,
    /// The tool that started it, owned: a package's row may go while the task is listed.
    tool: []u8,
    state: State = .running,
    cancel: bool = false,
    /// The result JSON (done) or the error text (failed, cancelled), owned.
    out: []u8 = &.{},
    /// How far it is, in the words of the job that runs it (`12/27 jobs · 1 failed`).
    far: [PROGRESS_MAX]u8 = undefined,
    far_len: u8 = 0,

    /// How far it is ("": it does not say).
    pub fn progress(r: *const Task) []const u8 {
        assert(r.far_len <= PROGRESS_MAX);
        return r.far[0..r.far_len];
    }

    /// Says how far it is; what does not fit is cut at a character.
    pub fn say(r: *Task, text: []const u8) void {
        var n = @min(text.len, PROGRESS_MAX);
        while (n < text.len and n > 0 and text[n] & 0xc0 == 0x80) n -= 1;
        @memcpy(r.far[0..n], text[0..n]);
        r.far_len = @intCast(n);
        assert(r.far_len <= PROGRESS_MAX);
    }
};

pub const Tasks = struct {
    rows: std.ArrayList(Task) = .empty,
    next: u32 = 1,

    pub fn deinit(t: *Tasks, gpa: Allocator) void {
        for (t.rows.items) |r| drop(gpa, r);
        t.rows.deinit(gpa);
        t.* = undefined;
    }

    /// Adds a running task of `tool`; null when `TASKS_MAX` are running.
    pub fn start(t: *Tasks, gpa: Allocator, tool: []const u8) Allocator.Error!?u32 {
        assert(tool.len > 0);
        if (t.rows.items.len == TASKS_MAX) {
            const old = for (t.rows.items, 0..) |r, i| {
                if (r.state != .running) break i;
            } else return null;
            drop(gpa, t.rows.orderedRemove(old));
        }
        const own = try gpa.dupe(u8, tool);
        errdefer gpa.free(own);
        try t.rows.append(gpa, .{ .id = t.next, .tool = own });
        const id = t.next;
        t.next += 1;
        assert(t.rows.items.len <= TASKS_MAX);
        return id;
    }

    fn drop(gpa: Allocator, r: Task) void {
        gpa.free(r.tool);
        gpa.free(r.out);
    }

    /// Settles task `id` with `state` and its result or error text (copied).
    pub fn finish(t: *Tasks, gpa: Allocator, id: u32, state: State, out: []const u8) !void {
        assert(state != .running);
        const r = t.find(id) orelse return;
        assert(r.state == .running);
        r.out = try gpa.dupe(u8, out);
        r.state = state;
    }

    pub fn find(t: *Tasks, id: u32) ?*Task {
        for (t.rows.items) |*r| if (r.id == id) return r;
        return null;
    }

    /// How far task `id` is; "" when it does not say or is gone.
    pub fn progressOf(t: *const Tasks, id: u32) []const u8 {
        for (t.rows.items) |*r| if (r.id == id) return r.progress();
        return "";
    }

    /// The task a `t<n>` id names.
    pub fn named(t: *Tasks, name: []const u8) ?*Task {
        if (name.len < 2 or name[0] != 't') return null;
        const n = std.fmt.parseInt(u32, name[1..], 10) catch return null;
        return t.find(n);
    }

    /// Whether the person or the model asked task `id` to stop.
    pub fn cancelRequested(t: *Tasks, id: u32) bool {
        const r = t.find(id) orelse return true;
        return r.cancel;
    }
};

/// The `task.status` answer: `{task, tool, state, result|error?}`.
pub fn status(a: Allocator, r: Task) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{{\"task\":\"t{d}\",\"tool\":\"{s}\",\"state\":\"{s}\"", .{
        r.id, r.tool, @tagName(r.state),
    });
    switch (r.state) {
        .running => {},
        .done => try out.print(a, ",\"result\":{s}", .{if (r.out.len == 0) "null" else r.out}),
        .failed, .cancelled => {
            try out.appendSlice(a, ",\"error\":");
            try json.writeStr(r.out, a, &out);
        },
    }
    try out.append(a, '}');
    return out.toOwnedSlice(a);
}

test "a full table drops a finished task first and refuses when all run" {
    const gpa = std.testing.allocator;
    var t: Tasks = .{};
    defer t.deinit(gpa);
    for (0..TASKS_MAX) |_| _ = (try t.start(gpa, "sim.run")).?;
    try std.testing.expect(try t.start(gpa, "sim.run") == null);
    try t.finish(gpa, 3, .done, "{\"ok\":true}");
    try std.testing.expectEqual(@as(u32, TASKS_MAX + 1), (try t.start(gpa, "sim.run")).?);
    try std.testing.expect(t.named("t3") == null);
    try t.finish(gpa, 4, .failed, "no \"sim\"");
    const s = try status(std.testing.allocator, t.named("t4").?.*);
    defer std.testing.allocator.free(s);
    try std.testing.expectEqualStrings(
        "{\"task\":\"t4\",\"tool\":\"sim.run\",\"state\":\"failed\",\"error\":\"no \\\"sim\\\"\"}",
        s,
    );
}

test "a task says how far it is, cut at a character" {
    var t: Tasks = .{};
    defer t.deinit(std.testing.allocator);
    const id = (try t.start(std.testing.allocator, "sim.run")).?;
    try std.testing.expectEqualStrings("", t.progressOf(id));
    t.find(id).?.say("1/27 jobs");
    try std.testing.expectEqualStrings("1/27 jobs", t.progressOf(id));
    const dots: [40][2]u8 = @splat("·".*);
    t.find(id).?.say("a" ++ std.mem.asBytes(&dots));
    try std.testing.expect(std.unicode.utf8ValidateSlice(t.progressOf(id)));
    try std.testing.expectEqual(@as(usize, 63), t.progressOf(id).len);
    try std.testing.expectEqualStrings("", t.progressOf(id + 1));
}
