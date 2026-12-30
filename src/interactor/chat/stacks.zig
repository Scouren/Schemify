//! A document's staged changes as one card: each change of the agent's stands on the ones before
//! it, so a sizing loop of twenty steps is one decision. The card shows the newest label, how many
//! changes there are and what they do together, from the document as it is to the newest change.
//!
//! What is accepted is what the card showed: its buttons carry the hash of the document's text and
//! of every change in order, and `take` compares it with what is there at the click. Staged again,
//! decided elsewhere or edited by the person in between, the card is made again and nothing is
//! taken. Lines of one block that both changed are refused once by the editor (`doc.stages.ask`).
//! Accepted oldest first, rejected newest first, each through the editor's own door. Allocation
//! failure is the only error; the rest is said in the status line.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const editor = @import("../commands/editor.zig");
const harness = @import("../harness/harness.zig");
const chat = @import("../../entity/chat/port.zig");
const doc = @import("../../entity/doc/doc.zig");
const changes = @import("changes.zig");
const staged = @import("staged.zig");
const Chat = @import("chat.zig").Chat;

const Editor = editor.Editor;
const Card = chat.pane.Card;
const DocHandle = doc.open.DocHandle;

/// The stacks' cards: one for each document with changes of the agent's, made again when they or
/// the document changed; a card whose changes are all decided takes its state. How many changed.
pub fn follow(c: *Chat, e: *Editor, rows: u32) !u64 {
    assert(e.session.docs.handle.items.len == e.session.docs.path.items.len);
    var changed: u64 = 0;
    for (e.session.docs.handle.items, e.session.docs.path.items) |h, path| {
        const ids = try idsOf(e, h);
        if (ids.len == 0) continue;
        const old = c.pane.card(.{ h.index, h.generation });
        if (old) |k| {
            const same = std.mem.eql(u16, k.stages, ids);
            if (same and k.epoch == e.generation) continue;
        }
        var new = try draw(c, e, h, path, ids, if (old) |k| k.wide else false);
        new.after = rows;
        changed += 1;
        if (old) |k| {
            // A card whose newest change is the same stays where it is.
            const grew = k.stage != new.stage;
            if (!grew) new.after = k.after;
            new.tried = k.tried and !grew;
            try c.pane.redraw(c.gpa, k, new);
        } else try c.pane.addCard(c.gpa, new);
    }
    for (c.pane.cards.items) |*card| changed += @intFromBool(try settle(e, card));
    return changed;
}

/// The agent's changes of document `h` that wait, oldest first, in the frame's arena.
fn idsOf(e: *Editor, h: DocHandle) Allocator.Error![]u16 {
    const all = doc.requests.stages(&e.project, h);
    assert(all.len <= doc.requests.STAGES_MAX);
    if (all.len == 0) return &.{};
    const out = try e.frame.allocator().alloc(u16, all.len);
    var n: usize = 0;
    for (all) |s| {
        if (!std.mem.endsWith(u8, s.label, harness.checkpoint.AGENT_MARK)) continue;
        out[n] = s.id;
        n += 1;
    }
    return out[0..n];
}

/// The card of changes `ids` of document `h`, its texts in the frame's arena.
fn draw(c: *Chat, e: *Editor, h: DocHandle, path: []const u8, ids: []u16, wide: bool) !Card {
    assert(ids.len > 0);
    const a = e.frame.allocator();
    const top = ids[ids.len - 1];
    const what = try changes.lines(e, h, top);
    var ops: u32 = 0;
    var label: []const u8 = "";
    for (doc.requests.stages(&e.project, h)) |s| {
        if (std.mem.indexOfScalar(u16, ids, s.id) == null) continue;
        ops += @intCast(s.ops.len);
        label = s.label;
    }
    const o = e.project.openRef(h).?;
    return .{
        .doc = .{ h.index, h.generation },
        .stages = ids,
        .stage = top,
        .hash = try hashOf(e, h, ids),
        .epoch = e.generation,
        .depth = @intCast(o.undo.len),
        .after = 0,
        .ops = ops,
        .wide = wide and ids.len > 1,
        .cut = what.cut,
        .lines = what.text,
        .more = what.more,
        .tally = what.tally,
        .steps = if (wide and ids.len > 1) try changes.steps(e, h, ids) else &.{},
        .path = @constCast(try staged.visible(a, staged.under(c.setup.root, path))),
        .label = @constCast(try staged.visible(a, label)),
    };
}

/// What the card of changes `ids` of `h` stands for: the document's text, and each change's id and
/// operations in their order.
fn hashOf(e: *Editor, h: DocHandle, ids: []const u16) Allocator.Error!u64 {
    const a = e.frame.allocator();
    var hash: std.hash.Wyhash = .init(0);
    const d = e.project.doc(h) orelse return 0;
    hash.update(try d.canonical(a));
    var ops: std.ArrayList(u8) = .empty;
    for (doc.requests.stages(&e.project, h)) |s| {
        if (std.mem.indexOfScalar(u16, ids, s.id) == null) continue;
        ops.clearRetainingCapacity();
        // tidy: allow(allocation-in-loop) one buffer, grown to the longest change
        try doc.optext.opsToText(a, s.ops, &ops);
        hash.update(std.mem.asBytes(&s.id));
        hash.update(std.mem.asBytes(&s.asked));
        hash.update(std.mem.asBytes(&ops.items.len));
        hash.update(ops.items);
    }
    return hash.final();
}

/// A document's open card whose changes are all decided takes its state: accepted when the newest
/// one's label came on the undo stack since the card was made. Whether it did.
pub fn settle(e: *Editor, card: *Card) !bool {
    if (card.state != .open or card.file != null) return false;
    const h: DocHandle = .{ .index = card.doc[0], .generation = card.doc[1] };
    if ((try idsOf(e, h)).len > 0) return false;
    card.state = if (try stands(e, card)) .accepted else .rejected;
    return true;
}

/// Whether the newest change of document card `card` is on its undo stack: accepted, not undone.
pub fn stands(e: *Editor, card: *const Card) !bool {
    assert(card.file == null);
    const h: DocHandle = .{ .index = card.doc[0], .generation = card.doc[1] };
    const o = e.project.openRef(h) orelse return false;
    for (@min(card.depth, o.undo.len)..o.undo.len) |k| {
        const said = try staged.visible(e.frame.allocator(), o.undo.at(k).label);
        if (std.mem.eql(u8, said, card.label)) return true;
    }
    return false;
}

/// The click on a stack card's Accept (`yes`) or Reject: `arg` is `s<doc>_<generation>_<hash>_<n>`
/// as the card wrote it, `n` the changes taken (the oldest accepted, the newest rejected). One that
/// names no open card, or another hash than the card's, does nothing.
pub fn decide(c: *Chat, e: *Editor, arg: []const u8, yes: bool) !void {
    if (arg.len == 0 or arg[0] != 's') return;
    var it = std.mem.splitScalar(u8, arg[1..], '_');
    const index = std.fmt.parseInt(u32, it.next() orelse return, 10) catch return;
    const generation = std.fmt.parseInt(u32, it.next() orelse return, 10) catch return;
    const hash = std.fmt.parseInt(u64, it.next() orelse return, 16) catch return;
    const n = std.fmt.parseInt(u16, it.next() orelse return, 10) catch return;
    if (it.next() != null or n == 0) return;
    const card = c.pane.card(.{ index, generation }) orelse return;
    if (card.hash != hash or n > card.stages.len) return;
    _ = try take(c, e, card, n, yes);
    if (yes) try c.land(e);
}

/// Accepts (`yes`) the `n` oldest changes of open card `card`, or rejects its `n` newest, when they
/// and the document are what the card showed; else nothing, and the card is made again. Whether
/// all of it was done.
pub fn take(c: *Chat, e: *Editor, card: *Card, n: usize, yes: bool) !bool {
    assert(card.file == null);
    assert(n <= card.stages.len);
    const h: DocHandle = .{ .index = card.doc[0], .generation = card.doc[1] };
    const ids = try idsOf(e, h);
    const same = std.mem.eql(u16, ids, card.stages) and try hashOf(e, h, ids) == card.hash;
    if (!same) {
        card.epoch = e.generation -% 1; // `follow` makes it again
        try e.sayf("{s}: it changed after the card was drawn: look at it again", .{card.path});
        return false;
    }
    for (0..n) |k| {
        const id = if (yes) ids[k] else ids[ids.len - 1 - k];
        var buf: [48]u8 = undefined;
        const at = try std.fmt.bufPrint(&buf, "d{d}_{d}_{d}", .{ card.doc[0], card.doc[1], id });
        _ = try editor.stage_port.decide(e, &c.reqs, yes, at);
        for (doc.requests.stages(&e.project, h)) |s| if (s.id == id) { // refused
            card.epoch = e.generation -% 1; // a new button: a second click asks on purpose
            return false;
        };
    }
    return true;
}
