//! What the person says while a turn runs. Enter queues it: it starts the next turn. Alt+Enter
//! sends it into this one, where the agent program takes words in a turn, else next. Until then
//! each is the person's to edit, hurry or drop. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Messages that wait at most.
pub const MAX = 16;

/// A message that waits: `now` for the next step, else for the turn to end. Owned text.
pub const Item = struct { id: u32, text: []u8, now: bool };

/// The messages that wait, oldest first. `epoch` moves with every change.
pub const Queue = struct {
    items: std.ArrayList(Item) = .empty,
    next: u32 = 1,
    epoch: u32 = 0,
    /// Where the next message goes: before message `id` (0: last). One taken out to be edited comes
    /// back to its place.
    place: u32 = 0,

    /// Frees every message.
    pub fn deinit(q: *Queue, gpa: Allocator) void {
        for (q.items.items) |x| gpa.free(x.text);
        q.items.deinit(gpa);
        q.* = undefined;
    }

    /// Whether no other message may wait.
    pub fn full(q: *const Queue) bool {
        assert(q.items.items.len <= MAX);
        return q.items.items.len == MAX;
    }

    /// Adds `text` (copied); one past `MAX` is not kept, and the caller asked `full` first.
    pub fn add(q: *Queue, gpa: Allocator, text: []const u8, now: bool) Allocator.Error!void {
        assert(text.len > 0);
        if (q.full()) return;
        const own = try gpa.dupe(u8, text);
        errdefer gpa.free(own);
        // Those that stood behind it may have been sent since: then it is the next.
        const i = if (q.place == 0) q.items.items.len else q.at(q.place) orelse 0;
        try q.items.insert(gpa, i, .{ .id = q.next, .text = own, .now = now });
        q.place = 0;
        q.next += 1;
        q.epoch +%= 1;
    }

    fn at(q: *const Queue, id: u32) ?usize {
        for (q.items.items, 0..) |x, i| if (x.id == id) return i;
        return null;
    }

    /// Takes message `id` out (its text is the caller's to free); null when it was sent already.
    pub fn take(q: *Queue, id: u32) ?[]u8 {
        const i = q.at(id) orelse return null;
        q.epoch +%= 1;
        return q.items.orderedRemove(i).text;
    }

    /// `take`, to be edited: what is added next stands where it stood.
    pub fn lift(q: *Queue, id: u32) ?[]u8 {
        const i = q.at(id) orelse return null;
        const list = q.items.items;
        q.place = if (i + 1 < list.len) list[i + 1].id else 0;
        return q.take(id);
    }

    /// Message `id` goes at the next step instead.
    pub fn hurry(q: *Queue, id: u32) void {
        const i = q.at(id) orelse return;
        q.items.items[i].now = true;
        q.epoch +%= 1;
    }

    /// The one that goes next: the first for the next step, else the oldest. Null: none waits.
    pub fn first(q: *const Queue) ?u32 {
        if (q.items.items.len == 0) return null;
        for (q.items.items) |x| if (x.now) return x.id;
        return q.items.items[0].id;
    }

    /// Whether a message waits for the next step.
    pub fn steers(q: *const Queue) bool {
        for (q.items.items) |x| if (x.now) return true;
        return false;
    }

    /// Takes every message, with a blank line between two, behind `head` (freed); null when
    /// there is none.
    pub fn all(q: *Queue, gpa: Allocator, head: ?[]u8) Allocator.Error!?[]u8 {
        if (q.items.items.len == 0) return head;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        if (head) |h| try out.appendSlice(gpa, h);
        for (q.items.items) |x| {
            if (out.items.len > 0) try out.appendSlice(gpa, "\n\n");
            try out.appendSlice(gpa, x.text);
        }
        const said = try out.toOwnedSlice(gpa);
        if (head) |h| gpa.free(h);
        for (q.items.items) |x| gpa.free(x.text);
        q.items.clearRetainingCapacity();
        q.epoch +%= 1;
        assert(said.len > 0);
        return said;
    }
};
