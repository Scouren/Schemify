//! The chat port: what the agent chat hands the editor each tick (its pane records) and what
//! the editor hands back (the person's clicks).
//!
//! One row. `clicks` ≤ `CLICKS_MAX` (a click past it is refused, `pushClick` returns false).
//! Each setter returns whether the UI is stale (the value changed); the caller sets its flag.
//! Strings are `gpa`-owned. The consent rules on who may click what are dispatch's. Allocation
//! failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../commands/cmd.zig");
const Cmd = commands.Cmd;
/// The agent pane's screen state (`pane.zig`).
pub const pane = @import("pane.zig");
pub const Pane = pane.Pane;

/// What the argument of an `agent.send` click starts with when the words go at the running
/// turn's next step (`NOW_NODE` was clicked, or Ctrl+Enter pressed). No field types it.
pub const NOW = "\x01";
/// The button that sends so.
pub const NOW_NODE = "agent.send.now";
/// Chat clicks kept between two chat ticks.
pub const CLICKS_MAX = 64;
const N = @typeInfo(Cmd).@"enum".field_names.len;

/// One click the chat takes: the command and its argument (`gpa`-owned).
pub const Click = struct { cmd: Cmd, arg: []u8 };

/// The chat port row.
pub const ChatPort = struct {
    pane: std.ArrayList(u8) = .empty,
    clicks: std.ArrayList(Click) = .empty,
    /// The harness is present (the chat can run tools).
    flow: bool = false,
    /// The person just opened the pane: its message box takes the keyboard at the chat's next tick.
    opened: bool = false,
    /// The caret is in a field of the pane (the window says it, after each frame).
    typing: u1 = 0,
    /// Px the pane is high, as it was last drawn (0: not yet).
    high: f32 = 0,
    /// What of the agent a person does not see while the pane is shut: the status bar says it.
    unseen: enum { nothing, works, waits, done } = .nothing,

    /// Frees every string.
    pub fn deinit(p: *ChatPort, gpa: Allocator) void {
        assert(p.clicks.items.len <= CLICKS_MAX);
        for (p.clicks.items) |c| gpa.free(c.arg);
        p.pane.deinit(gpa);
        p.clicks.deinit(gpa);
        p.* = undefined;
    }

    /// Whether the pane has a message box: not on its sign-in page, nor where agents are off.
    pub fn hasBox(p: *const ChatPort) bool {
        return std.mem.indexOf(u8, p.pane.items, "\nnode agent.input.") != null;
    }

    /// Sets the agent pane's records (whole lines); returns whether they changed.
    pub fn setPane(p: *ChatPort, gpa: Allocator, records: []const u8) Allocator.Error!bool {
        assert(records.len == 0 or records[records.len - 1] == '\n');
        assert(p.clicks.items.len <= CLICKS_MAX);
        return replace(&p.pane, gpa, records);
    }

    /// Sets whether the harness is present; returns whether it changed.
    pub fn setFlow(p: *ChatPort, yes: bool) bool {
        assert(p.clicks.items.len <= CLICKS_MAX);
        if (p.flow == yes) return false;
        p.flow = yes;
        assert(p.flow == yes);
        return true;
    }

    /// Queues a chat click for the chat's next tick; false (refused) when `CLICKS_MAX` are
    /// waiting.
    pub fn pushClick(p: *ChatPort, gpa: Allocator, cmd: Cmd, arg: []const u8) Allocator.Error!bool {
        assert(isChatCmd(cmd));
        if (p.clicks.items.len >= CLICKS_MAX) return false;
        try p.clicks.ensureUnusedCapacity(gpa, 1);
        p.clicks.appendAssumeCapacity(.{ .cmd = cmd, .arg = try gpa.dupe(u8, arg) });
        assert(p.clicks.items.len <= CLICKS_MAX);
        return true;
    }

    /// Hands the waiting clicks over (the caller frees each `arg` and the slice with `gpa`).
    pub fn takeClicks(p: *ChatPort, gpa: Allocator) Allocator.Error![]Click {
        assert(p.clicks.items.len <= CLICKS_MAX);
        const out = try p.clicks.toOwnedSlice(gpa);
        assert(out.len <= CLICKS_MAX);
        return out;
    }
};

/// Whether `cmd` is one of the chat's.
pub fn isChatCmd(cmd: Cmd) bool {
    assert(@backingInt(cmd) < N);
    return switch (cmd) {
        .agent_cancel, .agent_send, .agent_toggle, .agent_allow => true,
        .agent_approve, .gate_add_block, .agent_deny, .agent_restore => true,
        .agent_accept_all, .agent_reject_all, .agent_context, .agent_drop => true,
        .agent_history, .agent_image, .agent_mode, .agent_model => true,
        .agent_new, .agent_copy, .agent_edit, .agent_pick, .agent_prompt, .agent_draft => true,
        else => false,
    };
}

fn replace(l: *std.ArrayList(u8), gpa: Allocator, s: []const u8) Allocator.Error!bool {
    assert(s.len < 1 << 30);
    if (std.mem.eql(u8, l.items, s)) return false;
    l.clearRetainingCapacity();
    try l.appendSlice(gpa, s);
    assert(std.mem.eql(u8, l.items, s));
    return true;
}

test "chat port: setters report change, clicks cap" {
    const t = std.testing;
    const gpa = t.allocator;
    var p: ChatPort = .{};
    defer p.deinit(gpa);
    try t.expect(try p.setPane(gpa, "node agent.pane panel\n"));
    try t.expect(!try p.setPane(gpa, "node agent.pane panel\n"));
    for (0..CLICKS_MAX) |_| try t.expect(try p.pushClick(gpa, .agent_send, "hi"));
    try t.expect(!try p.pushClick(gpa, .agent_send, "hi"));
    const clicks = try p.takeClicks(gpa);
    defer {
        for (clicks) |c| gpa.free(c.arg);
        gpa.free(clicks);
    }
    try t.expectEqual(@as(usize, CLICKS_MAX), clicks.len);
    try t.expect(isChatCmd(.agent_draft) and !isChatCmd(.undo));
}
