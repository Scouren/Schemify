//! Request rows (D3a): what plugins ask other owners to do, one queue per owner. Plain data:
//! intake and the imports append, each owner drains its queue once per frame. Every string
//! and payload of a row lives in the queues' frame arena; `clear` frees them all at once.
//! Capacities are the `*_max` constants of plugin.zig; a worker's room is taken when it
//! starts, so a queue may sit at most one event's worth over its capacity.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../abi/abi.zig");

/// An edit transaction for the document owner; only `doc` being live was checked.
pub const EditRequest = struct {
    plugin: u32,
    doc: u32,
    mode: abi.EditMode,
    label: []const u8,
    ops: []const u8,
};

/// One `vary <var> <value>` override of a run.
pub const Vary = struct { name: []const u8, value: []const u8 };

/// A simulation job; `Event.run_done` goes back to `plugin`.
pub const RunRequest = struct {
    plugin: u32,
    bench: []const u8,
    config: []const u8,
    corner: []const u8,
    vary: []const Vary,
};

/// A timer: the caller sends `Event.timer{id}` to `plugin` after `ms` (<= `timer_ms_max`).
pub const TimerRequest = struct { plugin: u32, id: u32, ms: u32 };

/// A log line (<= `log_bytes_max` bytes).
pub const LogEntry = struct { plugin: u32, level: abi.Level, text: []const u8 };

/// Inverted I/O operations; each needs one capability.
pub const IoOp = enum(u8) {
    fs_read,
    fs_write,
    fs_remove,
    spawn,
    fetch,
    clipboard_get,
    clipboard_set,
    fs_list,

    /// The capability the operation needs (`read:<NAME>` also covers `fs_read`/`fs_list`).
    pub fn cap(op: IoOp) abi.Cap {
        const c: abi.Cap = switch (op) {
            .fs_read, .fs_list => .read_project,
            .fs_write, .fs_remove => .write_project,
            .spawn => .spawn,
            .fetch => .network,
            .clipboard_get, .clipboard_set => .clipboard,
        };
        assert(c != .commands);
        assert(c != .read);
        return c;
    }

    /// The Rust `Debug` name (`FsRead`), as fault texts spell it.
    pub fn debugName(op: IoOp) []const u8 {
        const names = [_][]const u8{
            "FsRead", "FsWrite", "FsRemove", "Spawn", "Fetch", "ClipboardGet", "ClipboardSet",
            "FsList",
        };
        comptime assert(names.len == @typeInfo(IoOp).@"enum".field_names.len);
        const name = names[@backingInt(op)];
        assert(name.len > 0);
        return name;
    }
};

/// The `spawn` payload that asks for the plugin's warm child instead of a one-shot program (with an
/// empty argv): the keep-alive mode. Any other payload with an empty argv is one call of that
/// child, `<tool> <JSON object>`.
pub const KEEP_ALIVE = "keep-alive";

/// What an `IoRequest` wants of the package's own warm child.
pub const Child = enum {
    /// Nothing: it is another request.
    none,
    /// Attach to it: the answer is its hello line.
    attach,
    /// Call it: `data` is the tool and its arguments.
    ask,
};

/// An authorized I/O request; the caller answers with `Event.io_done{handle}` to `plugin`.
pub const IoRequest = struct {
    plugin: u32,
    handle: u32,
    op: IoOp,
    /// Path, URL or argv (empty for the package's child).
    args: []const []const u8,
    /// Payload, <= `io_bytes_max` bytes.
    data: []const u8,
    child: Child = .none,
};

/// An `eval` request: the caller evaluates `expr` in `doc`'s cell scope and answers with
/// `Event.io_done{handle, status, bytes = value text}`.
pub const EvalRequest = struct { plugin: u32, handle: u32, doc: u32, expr: []const u8 };

/// A command to run as the plugin's (the `commands` grant was checked).
pub const CommandRequest = struct { plugin: u32, name: []const u8, arg: []const u8 };

/// An older version of an open document to show as a visual diff.
pub const CompareRequest = struct {
    plugin: u32,
    doc: u32,
    label: []const u8,
    old: []const u8,
};

/// A read-only text tab, keyed by (plugin, title).
pub const TextRequest = struct { plugin: u32, title: []const u8, body: []const u8 };

/// A plugin's state projection: ui records over the session-state tables that replace its previous
/// projection. The host checked the record words only.
pub const StateRequest = struct {
    plugin: u32,
    /// Ui records (`node style remove set …`), possibly empty (still a subscription).
    body: []const u8,
};

/// Requests made by plugins this frame, one list per owner, all memory in `arena`.
pub const RequestQueues = struct {
    arena: std.heap.ArenaAllocator,
    edits: std.ArrayList(EditRequest) = .empty,
    runs: std.ArrayList(RunRequest) = .empty,
    timers: std.ArrayList(TimerRequest) = .empty,
    logs: std.ArrayList(LogEntry) = .empty,
    io: std.ArrayList(IoRequest) = .empty,
    evals: std.ArrayList(EvalRequest) = .empty,
    /// For the UI composition (the state projections).
    states: std.ArrayList(StateRequest) = .empty,
    commands: std.ArrayList(CommandRequest) = .empty,
    compares: std.ArrayList(CompareRequest) = .empty,
    texts: std.ArrayList(TextRequest) = .empty,

    /// Empty queues whose rows will live in an arena over `gpa`.
    pub fn init(gpa: Allocator) RequestQueues {
        const q: RequestQueues = .{ .arena = .init(gpa) };
        assert(q.edits.items.len == 0);
        assert(q.logs.items.len == 0);
        return q;
    }

    /// Frees every row.
    pub fn deinit(q: *RequestQueues) void {
        assert(q.edits.items.len <= 2 * @import("plugin.zig").edits_max);
        q.arena.deinit();
        q.* = undefined;
    }

    /// The allocator rows are copied into.
    pub fn allocator(q: *RequestQueues) Allocator {
        assert(q.logs.items.len <= 2 * @import("plugin.zig").logs_max);
        return q.arena.allocator();
    }

    /// Drops every row (the owners drained them), keeping the arena's memory.
    pub fn clear(q: *RequestQueues) void {
        assert(q.io.items.len <= 2 * @import("plugin.zig").io_max);
        _ = q.arena.reset(.retain_capacity);
        q.* = .{ .arena = q.arena };
        assert(q.edits.items.len == 0);
    }

    /// Total rows over every queue.
    pub fn total(q: *const RequestQueues) usize {
        const n = q.edits.items.len + q.runs.items.len + q.timers.items.len +
            q.logs.items.len + q.io.items.len + q.evals.items.len + q.states.items.len +
            q.commands.items.len +
            q.compares.items.len + q.texts.items.len;
        assert(n >= q.logs.items.len);
        assert(n >= q.edits.items.len);
        return n;
    }
};

test "io ops name their capability and debug spelling" {
    try std.testing.expectEqual(abi.Cap.read_project, IoOp.fs_list.cap());
    try std.testing.expectEqual(abi.Cap.write_project, IoOp.fs_remove.cap());
    try std.testing.expectEqualStrings("ClipboardGet", IoOp.clipboard_get.debugName());
    try std.testing.expectEqualStrings("FsList", IoOp.fs_list.debugName());
    var q: RequestQueues = .init(std.testing.allocator);
    defer q.deinit();
    try q.logs.append(q.allocator(), .{ .plugin = 1, .level = .info, .text = "x" });
    try std.testing.expectEqual(@as(usize, 1), q.total());
    q.clear();
    try std.testing.expectEqual(@as(usize, 0), q.total());
}
