//! The agent pane's screen state: what the person typed and picked and which rows they opened,
//! never the transcript (the harness owns that). `interactor/chat` is the only writer;
//! `presenter/chat` reads it.
//!
//! Capacities: `CARDS_MAX` staged-change cards (the oldest settled one is dropped past it),
//! `OPEN_MAX` expandable rows, `MODEL_MAX` bytes of a
//! model name. Nothing here is written to disk: what it says (`allow` above all) ends with the
//! session. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Settled cards kept; a card that waits for the person is never dropped.
pub const SETTLED_MAX = 64;
/// Cards at once: one for each open document, the staged files and the settled ones.
pub const CARDS_MAX = (1 << 16) + 16 + SETTLED_MAX;
/// Rows whose details can be opened (the transcript's row cap).
pub const OPEN_MAX = 2048;
/// Bytes of the picked model's name kept.
pub const MODEL_MAX = 96;

/// Agent runs every tool its gate allows; Ask runs only reads; Plan reads and runs, and stages a
/// plan.
pub const Mode = enum(u2) { agent, ask, plan };

/// Bytes of a staged file's change its card shows.
pub const BODY_MAX = 4096;
/// Where the bits of a run of reads (by its first row) begin, after the rows' own:
/// `agent.toggle.<n>` names any of them.
pub const FOLD = OPEN_MAX;
/// Where the bits of a call's raw text begin.
pub const RAW = 2 * OPEN_MAX;
/// Where the bits of a turn's work (by its first row) begin.
pub const WORK = 3 * OPEN_MAX;
/// Where the bits of a turn's plan begin.
pub const PLAN = 4 * OPEN_MAX;
/// A conversation's open rows, runs, raw texts, turns and plans.
pub const Rows = std.StaticBitSet(5 * OPEN_MAX);

/// What became of a staged change; `auto`: accepted by Dangerously Allow, not by a click; `undone`:
/// accepted, and taken back with the design (`rewind.zig`).
pub const Decided = enum(u3) { open, accepted, rejected, auto, undone };

/// A list over the composer (`agent.toggle.<name>`): what waits, the files that change.
pub const Fold = enum { queue, changes };

/// Dangerously Allow of this conversation: off, its confirm is shown, or on.
pub const Allow = enum(u2) { off, asking, on };

/// A staged file as its card shows it: the harness's id of it, the hash of what would be
/// written and of what it replaces, the lines given and taken, the change's text (owned) and
/// how many bytes of it are not in it.
pub const File = struct {
    id: u32,
    hash: u64,
    base: u64,
    added: u32,
    removed: u32,
    rest: u64 = 0,
    /// The person opened the whole file from the card.
    read: bool = false,
    body: []u8,
};

/// A message of the person's that waits: for the turn's next step (`now`), else for its end.
pub const Queued = struct { id: u32, text: []const u8, now: bool };

/// The plan the agent staged (Plan mode), its text as the person edited it: the card shows it in
/// a field of its own. Lent by the chat while the pane is presented.
pub const Plan = struct { id: u32, path: []const u8, text: []const u8 };

/// Bytes of what going back does not take back, as the choice names it.
pub const BACK_MAX = 200;

/// One thing of the agent's the person decides on, as the chat shows it: a document's stack of
/// staged changes (index and generation of its handle) or a file, and the transcript row it
/// follows.
// tidy: allow(bool-heavy-struct) tens of rows, one walked a click or a change
pub const Card = struct {
    doc: [2]u32 = .{ 0, 0 },
    /// A document's stages, oldest first (owned), the newest one, and the hash of the document,
    /// the stages and their order that the card showed: what is accepted is that.
    stages: []u16 = &.{},
    stage: u16 = 0,
    hash: u64 = 0,
    /// The editor's edit epoch and the document's undo depth it was made at.
    epoch: u32 = 0,
    depth: u32 = 0,
    after: u32,
    ops: u32,
    state: Decided = .open,
    /// Dangerously Allow tried it and it did not land: it waits for the person.
    tried: bool = false,
    /// The single steps are shown.
    wide: bool = false,
    /// It lists only some of what changes: Accept all leaves it.
    cut: bool = false,
    file: ?File = null,
    /// What the stack changes from the document to its newest stage, a line an object:
    /// `<row of the diff> <+|-|~|> <words>` (owned), and how many objects more there are.
    lines: []u8 = &.{},
    more: u32 = 0,
    /// The objects it adds, removes and changes.
    tally: [3]u32 = @splat(0),
    /// While `wide`: each stage as `S<id> <label>`, then its own changes as in `lines` (owned).
    steps: []u8 = &.{},
    /// The project-relative path and the newest stage's label, owned.
    path: []u8,
    label: []u8,
};

/// The pane's state.
pub const Pane = struct {
    mode: Mode = .agent,
    /// The picked model's name ("" = the program's own choice); bytes in `model_buf`.
    model_buf: [MODEL_MAX]u8 = undefined,
    model_len: u8 = 0,
    /// Step rows whose details are open.
    opens: Rows = .empty,
    allow: Allow = .off,
    /// The lists over the composer that are folded; under an ask that waits they all are, but for
    /// those the person opened since.
    shut: std.EnumSet(Fold) = .empty,
    peek: std.EnumSet(Fold) = .empty,
    /// How hard the person asked the model to think (an index of `Agent.efforts`).
    effort: u3 = 0,
    /// The input node's id suffix: a send, a new conversation or a picked suggestion makes a
    /// new field, which shows `draft`.
    sent: u32 = 0,
    /// Rows read back from a past conversation: they have no checkpoint, so no Restore.
    past: u32 = 0,
    /// What waits in the conversation, lent by the chat while the pane is presented.
    queued: []const Queued = &.{},
    /// The staged plan, lent as `queued` is.
    plan: ?Plan = null,
    /// The person's message whose choices (restore the design, the chat, both) are open, and what
    /// none of them takes back ("" nothing).
    back: ?u32 = null,
    /// Going back takes the agent's design changes with it (the person unticks it), when there are
    /// any since.
    back_design: bool = true,
    back_has: bool = false,
    back_buf: [BACK_MAX]u8 = undefined,
    back_len: u8 = 0,
    /// The text in the field, as the person types it (`agent.draft`).
    draft: std.ArrayList(u8) = .empty,
    cards: std.ArrayList(Card) = .empty,

    /// Frees every card and the draft.
    pub fn deinit(p: *Pane, gpa: Allocator) void {
        assert(p.model_len <= MODEL_MAX);
        assert(p.cards.items.len <= CARDS_MAX);
        for (p.cards.items) |c| freeCard(gpa, c);
        p.cards.deinit(gpa);
        p.draft.deinit(gpa);
        p.* = undefined;
    }

    /// The picked model's name ("" = the program's own choice).
    pub fn model(p: *const Pane) []const u8 {
        assert(MODEL_MAX <= std.math.maxInt(u8));
        assert(p.model_len <= MODEL_MAX);
        return p.model_buf[0..p.model_len];
    }

    /// What going back does not take back, as the open choice names it.
    pub fn stays(p: *const Pane) []const u8 {
        assert(BACK_MAX <= std.math.maxInt(u8));
        assert(p.back_len <= BACK_MAX);
        return p.back_buf[0..p.back_len];
    }

    /// Picks model `name` ("" = the program's own choice); a longer name than `MODEL_MAX` is cut.
    pub fn pick(p: *Pane, name: []const u8) void {
        assert(name.len < 1 << 16);
        const n = @min(name.len, MODEL_MAX);
        @memcpy(p.model_buf[0..n], name[0..n]);
        p.model_len = @intCast(n);
        assert(p.model().len == n);
    }

    /// Flips row `i`'s details (a run's, `FOLD + i`; a call's raw text, `RAW + i`; a turn's work
    /// and plan, `WORK + i` and `PLAN + i`) open or shut; a row past `OPEN_MAX` has none.
    pub fn toggle(p: *Pane, i: u32) void {
        if (i >= Rows.bit_length) return;
        p.opens.toggle(i);
    }

    /// The open rows.
    pub fn opened(p: *const Pane) *const Rows {
        return &p.opens;
    }

    /// Keeps `text` as the draft. `text` may lie inside the draft itself (Send passes the
    /// draft back, trimmed): it is moved within the buffer then.
    pub fn setDraft(p: *Pane, gpa: Allocator, text: []const u8) Allocator.Error!void {
        assert(text.len < 1 << 24);
        const d = p.draft.items;
        const inside = @intFromPtr(text.ptr) >= @intFromPtr(d.ptr) and
            @intFromPtr(text.ptr) + text.len <= @intFromPtr(d.ptr) + d.len;
        if (inside and text.len > 0) {
            std.mem.copyForwards(u8, d[0..text.len], text);
            p.draft.shrinkRetainingCapacity(text.len);
        } else {
            p.draft.clearRetainingCapacity();
            try p.draft.appendSlice(gpa, text);
        }
        assert(p.draft.items.len == text.len);
    }

    /// The card of document `doc` that waits, if there is one.
    pub fn card(p: *Pane, doc: [2]u32) ?*Card {
        assert(p.cards.items.len <= CARDS_MAX);
        for (p.cards.items) |*c| {
            if (c.file != null or c.state != .open) continue;
            if (c.doc[0] == doc[0] and c.doc[1] == doc[1]) return c;
        }
        return null;
    }

    /// The card of staged file `id`, if the chat shows one.
    pub fn fileCard(p: *Pane, id: u32) ?*Card {
        assert(p.cards.items.len <= CARDS_MAX);
        for (p.cards.items) |*c| if (c.file) |f| if (f.id == id) return c;
        return null;
    }

    /// Forgets card `i` (its file was staged again, or is no longer).
    pub fn dropCard(p: *Pane, gpa: Allocator, i: usize) void {
        assert(i < p.cards.items.len);
        freeCard(gpa, p.cards.orderedRemove(i));
    }

    /// Adds a card (copies its texts); past `SETTLED_MAX` settled ones the oldest of those goes.
    pub fn addCard(p: *Pane, gpa: Allocator, c: Card) Allocator.Error!void {
        assert(c.state == .open);
        var settled: usize = 0;
        for (p.cards.items) |x| settled += @intFromBool(x.state != .open);
        if (settled >= SETTLED_MAX) for (p.cards.items, 0..) |x, i| if (x.state != .open) {
            freeCard(gpa, p.cards.orderedRemove(i));
            break;
        };
        try p.cards.ensureUnusedCapacity(gpa, 1);
        p.cards.appendAssumeCapacity(try owned(gpa, c));
        assert(std.mem.eql(u8, p.cards.items[p.cards.items.len - 1].path, c.path));
        assert(p.cards.items.len <= CARDS_MAX);
    }

    /// Puts `c` (its texts copied) where card `at` is.
    pub fn redraw(p: *Pane, gpa: Allocator, at: *Card, c: Card) Allocator.Error!void {
        assert(p.cards.items.len > 0);
        assert(at.file == null);
        const new = try owned(gpa, c);
        freeCard(gpa, at.*);
        at.* = new;
    }

    /// Forgets every card and opened row (a new conversation).
    pub fn reset(p: *Pane, gpa: Allocator) void {
        assert(p.cards.items.len <= CARDS_MAX);
        for (p.cards.items) |c| freeCard(gpa, c);
        p.cards.clearRetainingCapacity();
        p.opens = .empty;
        p.allow = .off;
        p.shut = .empty;
        p.peek = .empty;
        p.past = 0;
        p.back = null;
        assert(p.cards.items.len == 0);
    }
};

/// `c` with copies of its texts.
fn owned(gpa: Allocator, c: Card) Allocator.Error!Card {
    assert(c.path.len > 0);
    var kept = c;
    kept.path = try gpa.dupe(u8, c.path);
    errdefer gpa.free(kept.path);
    kept.label = try gpa.dupe(u8, c.label);
    errdefer gpa.free(kept.label);
    kept.lines = try gpa.dupe(u8, c.lines);
    errdefer gpa.free(kept.lines);
    kept.steps = try gpa.dupe(u8, c.steps);
    errdefer gpa.free(kept.steps);
    kept.stages = try gpa.dupe(u16, c.stages);
    errdefer gpa.free(kept.stages);
    if (kept.file) |*f| f.body = try gpa.dupe(u8, f.body);
    return kept;
}

fn freeCard(gpa: Allocator, c: Card) void {
    assert(c.path.len > 0);
    gpa.free(c.path);
    gpa.free(c.label);
    gpa.free(c.lines);
    gpa.free(c.steps);
    gpa.free(c.stages);
    if (c.file) |f| gpa.free(f.body);
}

test "pane: no card that waits is dropped, the oldest settled one is; toggles, model pick" {
    const t = std.testing;
    const gpa = t.allocator;
    var p: Pane = .{};
    defer p.deinit(gpa);
    var buf: [8]u8 = undefined;
    for (0..3 * SETTLED_MAX) |i| try p.addCard(gpa, .{
        .doc = .{ @intCast(i), 1 },
        .after = 0,
        .ops = 1,
        .path = try std.fmt.bufPrint(&buf, "c{d}", .{i}),
        .label = @constCast("x (agent)"),
    });
    try t.expectEqual(@as(usize, 3 * SETTLED_MAX), p.cards.items.len);
    for (0..3 * SETTLED_MAX) |i| try t.expect(p.card(.{ @intCast(i), 1 }) != null);
    // The oldest one waits: it is not the one that goes.
    for (p.cards.items[1 .. SETTLED_MAX + 1]) |*c| c.state = .accepted;
    try p.addCard(gpa, .{
        .doc = .{ 500, 1 },
        .stages = @constCast(&[_]u16{ 4, 9 }),
        .after = 0,
        .ops = 1,
        .path = @constCast("new"),
        .label = @constCast("y"),
    });
    try t.expectEqual(@as(usize, 3 * SETTLED_MAX), p.cards.items.len); // one settled went
    try t.expect(p.card(.{ 0, 1 }) != null and p.card(.{ 1, 1 }) == null);
    const new = p.card(.{ 500, 1 }).?;
    try t.expectEqualSlices(u16, &.{ 4, 9 }, new.stages);
    try p.redraw(gpa, new, .{
        .doc = .{ 500, 1 },
        .stages = @constCast(&[_]u16{9}),
        .after = 3,
        .ops = 1,
        .path = new.path,
        .label = new.label, // its own texts
    });
    try t.expectEqualStrings("y", p.card(.{ 500, 1 }).?.label);
    try t.expectEqual(@as(usize, 1), p.card(.{ 500, 1 }).?.stages.len);
    p.toggle(5);
    try t.expect(p.opened().isSet(5));
    p.toggle(FOLD + 5);
    p.toggle(RAW + 5);
    try t.expect(p.opened().isSet(FOLD + 5) and p.opened().isSet(RAW + 5));
    p.toggle(Rows.bit_length + 1);
    p.pick("claude-x");
    try t.expectEqualStrings("claude-x", p.model());
    p.allow = .on;
    p.reset(gpa);
    try t.expect(p.cards.items.len == 0 and !p.opened().isSet(5) and p.allow == .off);
}

test "the draft set from a slice of itself (Send's trimmed draft) keeps the text" {
    const t = std.testing;
    var p: Pane = .{};
    defer p.deinit(t.allocator);
    try p.setDraft(t.allocator, "  make an op-amp \n");
    try p.setDraft(t.allocator, std.mem.trim(u8, p.draft.items, " \n"));
    try t.expectEqualStrings("make an op-amp", p.draft.items);
    try p.setDraft(t.allocator, p.draft.items);
    try t.expectEqualStrings("make an op-amp", p.draft.items);
}
