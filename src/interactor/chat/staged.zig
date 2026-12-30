//! What the agent staged, as cards of the main chat: a document's staged changes (one card for all
//! that wait on it, `stacks.zig`) and a staged file (`file.stage`, a Python output) each get one,
//! and each is accepted or rejected only through its card. A file's card holds what it showed: the
//! file's id, the hash of the bytes and the path they go to, and the hash of what that path held.
//! Staging the path again is another id, so the old card goes and the new one takes its place; an
//! Accept of a card that no longer tells the truth writes nothing and the card is made again
//! (`Harness.acceptFile` judges).
//!
//! Contents: follow, decide, decideAll, accept, visible, show, leave. Allocation failure is the
//! only error; everything else is said in the status line.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const editor = @import("../commands/editor.zig");
const harness = @import("../harness/harness.zig");
const chat = @import("../../entity/chat/port.zig");
const stacks = @import("stacks.zig");
const Chat = @import("chat.zig").Chat;

const Editor = editor.Editor;
const Card = chat.pane.Card;
const BODY_MAX = chat.pane.BODY_MAX;

/// New stages and files become cards; the card of a file that is no longer staged goes.
pub fn follow(c: *Chat, e: *Editor) !void {
    const v = &c.conv;
    var changed = try stacks.follow(c, e, v.rows.len());
    changed += try followFiles(c, e, v.rows.len());
    try tally(c, e);
    c.key +%= changed;
    assert(c.pane.cards.items.len <= chat.pane.CARDS_MAX);
}

/// The Explorer's rows say how much the open cards change of their files.
fn tally(c: *const Chat, e: *Editor) !void {
    const a = e.frame.allocator();
    var rows: std.ArrayList([2][]const u8) = .empty;
    var same = true;
    for (c.pane.cards.items) |*card| {
        if (card.state != .open) continue;
        const n: [3]u32 = if (card.file) |f| .{ f.added, f.removed, 0 } else card.tally;
        const text = try editor.visual_cmd.text.counted(a, n);
        // One whose text is as it was, or that applies no more, still waits.
        try rows.append(a, .{ card.path, if (text.len > 0) text else "~" });
        const had = e.explorer.agent.mark(card.path) orelse "";
        same = same and std.mem.eql(u8, had, rows.getLast()[1]);
    }
    if (same and rows.items.len == e.explorer.agent.paths.items.len) return;
    const max = @import("../../entity/panes/panes.zig").explorer.AGENT_CHARS_MAX;
    try e.explorer.agent.set(e.gpa, rows.items, max);
    e.flags.ui_stale = true;
}

/// The staged files' cards: one for each, and none for a file that was staged again or taken.
fn followFiles(c: *Chat, e: *Editor, rows: u32) !u64 {
    var changed: u64 = 0;
    var i: usize = 0;
    while (i < c.pane.cards.items.len) {
        const card = &c.pane.cards.items[i];
        const id = if (card.file) |f| f.id else 0;
        if (card.state == .open and id != 0 and c.h.fileOf(id) == null) {
            c.pane.dropCard(c.gpa, i);
            changed += 1;
        } else i += 1;
    }
    for (c.h.files.items) |*f| {
        if (c.pane.fileCard(f.id) != null) continue;
        const a = e.frame.allocator();
        const old = try harness.undo.readOld(c.ctx.io, a, f.abs);
        var b: Body = .{ .a = a };
        if (harness.undo.isGds(f.abs)) {
            const msg = "Physical layout · {d} bytes. Review geometry by layer.";
            try b.out.print(a, msg, .{f.text.len});
        } else try b.change(old, f.text);
        try c.pane.addCard(c.gpa, .{
            .after = rows,
            .ops = 0,
            .path = @constCast(try visible(a, under(c.setup.root, f.abs))),
            .label = @constCast(try visible(a, f.label)),
            .file = .{
                .id = f.id,
                .hash = f.hash,
                .base = harness.undo.baseOf(old),
                .added = b.added,
                .removed = b.removed,
                .rest = b.rest,
                .body = b.out.items,
            },
        });
        changed += 1;
    }
    assert(c.pane.cards.items.len <= chat.pane.CARDS_MAX);
    return changed;
}

/// The click on a file card's Accept (`yes`) or Reject: `arg` is `f<id>_<hash>`, as the card
/// wrote it. One that names no open card does nothing.
pub fn decide(c: *Chat, e: *Editor, arg: []const u8, yes: bool) !void {
    assert(arg.len > 0);
    if (arg[0] != 'f') return;
    const cut = std.mem.cutScalar(u8, arg[1..], '_') orelse return;
    const id = std.fmt.parseInt(u32, cut[0], 10) catch return;
    const hash = std.fmt.parseInt(u64, cut[1], 16) catch return;
    const card = c.pane.fileCard(id) orelse return;
    if (card.state != .open or card.file.?.hash != hash) return;
    if (!yes) {
        c.h.rejectFile(id);
        card.state = .rejected;
        return;
    }
    if (try accept(c, e, card)) card.state = .accepted;
}

/// Writes the file of open card `card` as it was shown; false (said) when it was not written:
/// the card was out of date (it goes, `follow` makes it again) or the write failed.
pub fn accept(c: *Chat, e: *Editor, card: *Card) !bool {
    assert(card.state == .open);
    const f = card.file.?;
    const a = e.frame.allocator();
    var said: std.ArrayList(u8) = .empty;
    const shown: harness.tools.Shown = .{ .id = f.id, .hash = f.hash, .base = f.base };
    const got = try c.h.acceptFile(c.ctx.io, a, shown, &said);
    if (said.items.len > 0) try e.say(std.mem.trimEnd(u8, said.items, "\n"));
    if (got != .stale) return got == .written;
    for (c.pane.cards.items, 0..) |*x, i| if (x == card) {
        c.pane.dropCard(c.gpa, i);
        break;
    };
    return false;
}

/// The cards of accepted changes a restore of the design took back say so.
pub fn undone(c: *Chat, e: *Editor) !void {
    const a = e.frame.allocator();
    for (c.pane.cards.items) |*card| {
        if (card.state != .accepted and card.state != .auto) continue;
        const stands = if (card.file) |f| there: {
            const abs = try std.fs.path.resolve(a, &.{ c.setup.root, card.path });
            break :there harness.undo.baseOf(try harness.undo.readOld(c.ctx.io, a, abs)) != f.base;
        } else try stacks.stands(e, card);
        if (!stands) card.state = .undone;
    }
}

/// The bar's Accept all or Reject all: the open cards it stands under, and nothing else. A file
/// whose card is cut and that was not opened is not accepted here: its own Accept is.
pub fn decideAll(c: *Chat, e: *Editor, yes: bool) !void {
    var left: usize = 0;
    var n = c.pane.cards.items.len;
    // The agent's changes of one document stand on each other: accepted oldest first.
    if (yes) for (c.pane.cards.items) |*card| {
        if (card.state != .open or card.file != null) continue;
        if (card.cut) left += 1 else _ = try stacks.take(c, e, card, card.stages.len, true);
    };
    // Newest first: a card that goes leaves those before it in place.
    while (n > 0) : (n -= 1) {
        const card = &c.pane.cards.items[n - 1];
        if (card.state != .open) continue;
        if (card.file) |f| {
            if (!yes) {
                c.h.rejectFile(f.id);
                card.state = .rejected;
            } else if (f.rest > 0 and !f.read) {
                left += 1;
            } else if (try accept(c, e, card)) card.state = .accepted;
        } else if (!yes) _ = try stacks.take(c, e, card, card.stages.len, false);
    }
    if (yes) try c.land(e);
    if (left > 0) try e.sayf("{d} change(s) are longer than their cards: Open each, or " ++
        "Accept it on its own card", .{left});
}

/// The card's Open: geometry review for a staged GDS, or the text in a read-only tab.
pub fn show(c: *Chat, e: *Editor, id: u32) !void {
    const f = c.h.fileOf(id) orelse return e.say("that staged file is gone");
    assert(f.id == id);
    const a = e.frame.allocator();
    if (harness.undo.isGds(f.abs)) {
        const card = c.pane.fileCard(id) orelse return;
        const old = try harness.undo.readOld(c.ctx.io, a, f.abs);
        if (old == .unreadable) return e.say("The GDS baseline is unreadable or exceeds 64 MiB");
        if (harness.undo.baseOf(old) != card.file.?.base) {
            for (c.pane.cards.items, 0..) |*x, i| if (x == card) {
                c.pane.dropCard(c.gpa, i);
                break;
            };
            try follow(c, e);
            return e.say("The saved layout changed. Review the refreshed proposal.");
        }
        const bytes: ?[]const u8 = switch (old) {
            .bytes => |x| x,
            .absent => null,
            .unreadable => unreachable,
        };
        const file = std.fs.path.basename(f.abs);
        const name = try std.fmt.allocPrint(a, "{s} · proposal {d}", .{ file, id });
        return editor.layout_bridge_cmd.geometry.begin(e, name, bytes, f.text);
    }
    if (!std.unicode.utf8ValidateSlice(f.text)) return e.say("not text: nothing to show");
    const text = try visible(a, f.text);
    const cut = editor.text_tab.cut(text);
    const title = try std.fmt.allocPrint(a, "{s} (staged)", .{std.fs.path.basename(f.abs)});
    try editor.text_tab.show(e, title, "staged-file", cut);
    if (cut.len < text.len) return e.say("the tab shows the file's first 256 KiB");
    if (c.pane.fileCard(id)) |card| card.file.?.read = true;
}

/// Leaving the chat: every file that waits, this conversation's and its subagents', is rejected.
pub fn leave(c: *Chat) void {
    c.h.rejectFiles();
    assert(c.h.files.items.len == 0);
}

/// `path` under the project `root`, as the person knows it.
pub fn under(root: []const u8, path: []const u8) []const u8 {
    assert(root.len > 0);
    if (!std.mem.startsWith(u8, path, root)) return path;
    const rel = std.mem.trimStart(u8, path[root.len..], "/");
    return if (rel.len > 0) rel else path;
}

/// What a card shows of a change: the lines taken and given, cut at `BODY_MAX`.
// ponytail: one hunk, from the first line that differs to the last; a real diff when edits at
// both ends of a long file make the cards long.
const Body = struct {
    a: Allocator,
    out: std.ArrayList(u8) = .empty,
    added: u32 = 0,
    removed: u32 = 0,
    rest: u64 = 0,

    fn change(b: *Body, old: harness.undo.Old, text: []const u8) !void {
        const binary = !std.unicode.utf8ValidateSlice(text) or
            std.mem.indexOfScalar(u8, text, 0) != null;
        if (binary) return b.out.print(b.a, "Not text: {d} bytes.", .{text.len});
        const was: []const u8 = if (old == .bytes) old.bytes else "";
        if (old == .unreadable) {
            try b.out.appendSlice(b.a, "It replaces a file too large or unreadable to compare.\n");
        }
        if (old == .bytes and std.mem.eql(u8, was, text)) {
            return b.out.appendSlice(b.a, "No change: the file holds this already.");
        }
        if (text.len == 0) try b.out.appendSlice(b.a, "The file is left empty.\n");
        const same = common(was, text);
        try b.lines('-', was[same[0] .. was.len - same[1]], &b.removed);
        try b.lines('+', text[same[0] .. text.len - same[1]], &b.added);
        assert(b.out.items.len <= BODY_MAX);
    }

    fn lines(b: *Body, mark: u8, text: []const u8, n: *u32) !void {
        if (text.len == 0) return;
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
        var count: u32 = 0;
        var rest = b.rest;
        defer {
            n.* = count;
            b.rest = rest;
        }
        while (it.next()) |l| {
            count += 1;
            // tidy: allow(allocation-in-loop) the frame's arena, once for each card
            const said = try visible(b.a, l);
            if (rest > 0 or b.out.items.len + said.len + 3 > BODY_MAX) {
                rest += l.len + 1;
                continue;
            }
            try b.out.print(b.a, "{c} {s}\n", .{ mark, said });
        }
        assert(count > 0); // a text that is not empty has a line
    }
};

/// Bytes `x` and `y` share before and after what differs, at line ends.
fn common(x: []const u8, y: []const u8) [2]usize {
    const least = @min(x.len, y.len);
    var head = std.mem.indexOfDiff(u8, x[0..least], y[0..least]) orelse least;
    while (head > 0 and x[head - 1] != '\n') head -= 1;
    var tail: usize = 0;
    while (tail < least - head and x[x.len - 1 - tail] == y[y.len - 1 - tail]) tail += 1;
    // A line's end belongs to the line: the shared tail starts after one.
    while (tail > 0 and tail < x.len and x[x.len - tail - 1] != '\n') tail -= 1;
    while (tail > 0 and tail < y.len and y[y.len - tail - 1] != '\n') tail -= 1;
    assert(head + tail <= least);
    return .{ head, tail };
}

/// `text` with nothing hidden in it.
pub const visible = harness.transcript.visible;

test "a card's body: whole, what differs, cut, not text, nothing hidden" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b: Body = .{ .a = a };
    try b.change(.absent, "a\nb\n");
    try t.expectEqualStrings("+ a\n+ b\n", b.out.items);
    b = .{ .a = a };
    try b.change(.{ .bytes = "a\nb\nc\n" }, "a\nB\nc\n");
    try t.expectEqualStrings("- b\n+ B\n", b.out.items);
    try t.expectEqual([2]u32{ 1, 1 }, .{ b.added, b.removed });
    b = .{ .a = a };
    try b.change(.{ .bytes = "x" }, "xy"); // no line end
    try t.expectEqualStrings("- x\n+ xy\n", b.out.items);
    b = .{ .a = a };
    try b.change(.absent, try a.dupe(u8, &@as([BODY_MAX * 2]u8, @splat('y'))));
    try t.expectEqual(@as(u64, BODY_MAX * 2 + 1), b.rest);
    b = .{ .a = a };
    try b.change(.absent, "a\x00b");
    try t.expectEqualStrings("Not text: 3 bytes.", b.out.items);
    b = .{ .a = a };
    try b.change(.absent, "if x: \u{202e}pass\u{200b}\x1b[8m");
    try t.expectEqualStrings("+ if x: ‹U+202E›pass‹U+200B›‹U+001B›[8m\n", b.out.items);
}

test "fuzz-lite: every byte that differs is in the shown hunk" {
    const t = std.testing;
    var r: std.Random.DefaultPrng = .init(7);
    var bufs: [2][24]u8 = undefined;
    for (0..4000) |_| {
        var lens: [2]usize = undefined;
        for (&bufs, &lens) |*b, *n| {
            n.* = r.random().uintAtMost(usize, b.len);
            for (b[0..n.*]) |*ch| ch.* = "ab\n"[r.random().uintLessThan(usize, 3)];
        }
        const x = bufs[0][0..lens[0]];
        const y = bufs[1][0..lens[1]];
        const s = common(x, y);
        try t.expectEqualStrings(x[0..s[0]], y[0..s[0]]);
        try t.expectEqualStrings(x[x.len - s[1] ..], y[y.len - s[1] ..]);
        try t.expect(s[0] == 0 or x[s[0] - 1] == '\n');
    }
}
