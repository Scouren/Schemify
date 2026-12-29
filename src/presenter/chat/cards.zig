//! The cards that wait on the person in the main chat: a document's staged changes as one (what
//! they do together, Steps, Review, Reject, Accept), a staged file (what it changes, Open, Reject,
//! Accept), and the bar over the composer that takes them together. A settled card keeps its
//! content and says what became of it.
//!
//! A file's buttons name the file's id and the hash of what would be written, a document's the hash
//! of its text and of the changes: staged again it is another card with other buttons, so a click
//! only ever takes what it was drawn on.
//! Every consent button is a `core.` node (`view.button`). Pure: cards in, records out.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const harness = @import("../../entity/harness/harness.zig");
const chat = @import("../../entity/chat/port.zig");
const rec = @import("../editor/contribution.zig").records;
const icons = @import("icons.zig");
const plan_card = @import("plan_card.zig");
const view = @import("chat.zig");
const rows = @import("rows.zig");

const Card = chat.pane.Card;

/// The main chat's cards that follow row `at - 1`.
pub fn before(w: *Writer, in: view.Inputs, at: u32) Writer.Error!void {
    if (at > 0) return between(w, in, at - 1, at);
    assert(in.gate != .off);
    for (in.pane.cards.items, 0..) |c, k| if (c.after == 0) try card(w, in, c, @intCast(k));
}

/// The main chat's cards that follow row `from` or one behind it, up to row `to - 1`.
pub fn between(w: *Writer, in: view.Inputs, from: u32, to: u32) Writer.Error!void {
    assert(from < to);
    assert(in.pane.cards.items.len <= chat.pane.CARDS_MAX);
    for (in.pane.cards.items, 0..) |c, k| {
        if (c.after > from and c.after <= to) try card(w, in, c, @intCast(k));
    }
}

/// Card `k`: what changes and where, then its buttons while open, else its state.
fn card(w: *Writer, in: view.Inputs, c: Card, k: u32) Writer.Error!void {
    assert(c.path.len > 0);
    assert(k < chat.pane.CARDS_MAX);
    var id_buf: [32]u8 = undefined;
    const id = view.print(&id_buf, "agent.c{d}", .{k});
    try view.node(w, id, "panel", "agent.log", "chat-card");
    var h_buf: [40]u8 = undefined;
    const h = view.print(&h_buf, "{s}.head", .{id});
    try view.node(w, h, "panel", id, "chat-card-head");
    var buf: [96]u8 = undefined;
    const planned = plan_card.shows(in, c);
    const title = if (planned) "Implementation Plan" else c.path;
    try view.label(w, view.print(&buf, "{s}.file", .{h}), h, "chat-card-title", title);
    try rec.attr(w, "icon", if (planned) icons.ICON_PLAN else icons.ICON_FILE);
    try rec.attr(w, "tooltip", trimAgent(c.label));
    if (planned) {
        try view.label(w, view.print(&buf, "{s}.path", .{h}), h, "chat-changes-dir", c.path);
        return plan_card.card(w, in, c, id);
    }
    try counts(w, c, h, h);
    try view.node(w, view.print(&buf, "{s}.spacer", .{h}), "panel", h, "spacer");
    if (c.file) |f| try body(w, id, f) else try changes(w, c, k, id);
    if (c.wide and c.state == .open) try steps(w, c, id);
    if (c.state == .open) return buttons(w, c, k, id);
    const said: []const u8 = switch (c.state) {
        .open => unreachable,
        .accepted => "Accepted",
        .rejected => "Rejected",
        .auto => view.AUTO,
        .undone => "Taken back",
    };
    const state = view.print(&buf, "{s}.state", .{h});
    try view.label(w, state, h, "chat-card-state", said);
    // Restore takes a written file back.
    if (c.state == .rejected or c.state == .undone or c.file != null) return;
    var n_id: [32]u8 = undefined;
    const undo = view.print(&n_id, "agent.undo.{d}", .{k});
    const many = c.stages.len > 1; // each is an undo entry of its own
    try small(w, h, undo, if (many) "Undo the last" else "Undo", "edit.undo");
    try rec.attr(w, "tooltip", "Undo the accepted change (Edit → Undo)");
}

/// A document's card: a line for each object that changes. While it is open a click on one shows
/// the change on the canvas, with that object selected.
fn changes(w: *Writer, c: Card, k: u32, id: []const u8) Writer.Error!void {
    assert(c.file == null);
    if (c.lines.len == 0 and c.more == 0) return;
    var box_buf: [40]u8 = undefined;
    const box = view.print(&box_buf, "{s}.lines", .{id});
    try view.node(w, box, "panel", id, "chat-change");
    var it = std.mem.tokenizeScalar(u8, c.lines, '\n');
    var buf: [64]u8 = undefined;
    var n: u32 = 0;
    while (it.next()) |l| : (n += 1) {
        const at, const text = std.mem.cutScalar(u8, l, ' ') orelse continue;
        assert(text.len > 0);
        const style = lineStyle(text[0]);
        const kind: []const u8 = if (c.state == .open) "button" else "label";
        try view.node(w, view.print(&buf, "{s}.o{d}", .{ id, n }), kind, box, style);
        try rec.attr(w, "label", text);
        try rec.attr(w, "tooltip", text[@min(text.len, 2)..]);
        if (c.state != .open) continue;
        var cmd: [48]u8 = undefined;
        try rec.attr(w, "command", view.print(&cmd, "agent.toggle.o{d}_{s}", .{ k, at }));
    }
    if (c.more == 0) return;
    const more = view.print(&buf, "and {d} more: Review shows them", .{c.more});
    var m_buf: [40]u8 = undefined;
    try view.label(w, view.print(&m_buf, "{s}.more", .{id}), box, "chat-diff", more);
}

/// What a file's card shows of the change, whole or cut with the rest counted.
fn body(w: *Writer, id: []const u8, f: chat.pane.File) Writer.Error!void {
    assert(f.body.len <= chat.pane.BODY_MAX);
    var buf: [48]u8 = undefined;
    try view.node(w, view.print(&buf, "{s}.body", .{id}), "prose", id, "chat-detail-code");
    try w.writeAll("  value \"~~~diff\\n");
    try rows.fenced(w, std.mem.trimEnd(u8, f.body, "\n"));
    try w.writeAll("\\n~~~\"\n");
    if (f.rest == 0) return;
    var said: [96]u8 = undefined;
    const more = "{d} more bytes are not shown here: Open shows the file";
    const text = view.print(&said, more, .{f.rest});
    try view.label(w, view.print(&buf, "{s}.rest", .{id}), id, "chat-step-bad", text);
}

/// An open card's row of buttons, after what the change is called.
fn buttons(w: *Writer, c: Card, k: u32, id: []const u8) Writer.Error!void {
    assert(c.state == .open);
    assert(std.mem.startsWith(u8, id, "agent.c"));
    var row_buf: [48]u8 = undefined;
    const row = view.print(&row_buf, "{s}.buttons", .{id});
    try view.node(w, row, "panel", id, "chat-card-buttons");
    var buf: [64]u8 = undefined;
    const label = view.print(&buf, "{s}.label", .{row});
    // It gives way: a long label would push the buttons past the card's edge.
    try view.label(w, label, row, "chat-card-label", trimAgent(c.label));
    try rec.attr(w, "tooltip", trimAgent(c.label));
    var cmd: [96]u8 = undefined;
    if (c.file) |f| {
        const show = view.print(&cmd, "agent.toggle.f{d}", .{f.id});
        const ext = std.fs.path.extension(c.path);
        const gds = std.ascii.eqlIgnoreCase(ext, ".gds") or std.ascii.eqlIgnoreCase(ext, ".gdsii");
        try small(w, row, show, if (gds) "Review geometry" else "Open", show);
        const whole = "The whole file as it would be written, in a tab";
        const physical = "Compare proposed and saved GDS shapes by layer";
        try rec.attr(w, "tooltip", if (gds) physical else whole);
        const no = view.print(&cmd, "core.agent.deny.f{d}_{x:0>16}", .{ f.id, f.hash });
        try view.button(w, row, no, "Reject", no, false);
        const yes = view.print(&cmd, "core.agent.approve.f{d}_{x:0>16}", .{ f.id, f.hash });
        return view.button(w, row, yes, "Accept", yes, true);
    }
    if (c.stages.len > 1) {
        const steps_ = view.print(&buf, "agent.steps.{d}", .{k});
        const says = if (c.wide) "Fold" else "Steps";
        try small(w, row, steps_, says, view.print(&cmd, "agent.toggle.x{d}", .{k}));
        try rec.attr(w, "tooltip", "Each change on its own");
    }
    try review(w, row, view.print(&buf, "agent.show.{d}", .{k}), c, c.stage);
    const many = c.stages.len > 1;
    const no = nodeOf(&cmd, "deny", c, c.stages.len);
    try view.button(w, row, no, if (many) "Reject all" else "Reject", no, false);
    if (many) try rec.attr(w, "tooltip", "Newest first");
    const yes = nodeOf(&cmd, "approve", c, c.stages.len);
    try view.button(w, row, yes, if (many) "Accept all" else "Accept", yes, true);
    if (many) try rec.attr(w, "tooltip", "Oldest first, each with an undo entry of its own");
}

/// `core.agent.<verb>.s<doc>_<generation>_<hash>_<n>`: the button of `n` changes of stack `c`.
fn nodeOf(buf: *[96]u8, verb: []const u8, c: Card, n: usize) []const u8 {
    assert(c.file == null);
    const form = "core.agent.{s}.s{d}_{d}_{x:0>16}_{d}";
    return view.print(buf, form, .{ verb, c.doc[0], c.doc[1], c.hash, n });
}

/// Shows change `stage` of the document (with those it stands on) on the canvas.
fn review(w: *Writer, row: []const u8, id: []const u8, c: Card, stage: u16) Writer.Error!void {
    assert(c.file == null);
    var cmd: [64]u8 = undefined;
    const at = .{ c.doc[0], c.doc[1], stage };
    try small(w, row, id, "Review", view.print(&cmd, "edit.show_staged.d{d}_{d}_{d}", at));
    try rec.attr(w, "tooltip", "The change on the canvas: before, after and what differs");
}

/// A stack's single steps: each change's label and lines, Review, and what may be decided alone:
/// the oldest accepted, the newest rejected.
fn steps(w: *Writer, c: Card, id: []const u8) Writer.Error!void {
    assert(c.wide);
    assert(c.stages.len > 1);
    var box_buf: [40]u8 = undefined;
    const box = view.print(&box_buf, "{s}.steps", .{id});
    try view.node(w, box, "panel", id, "chat-change");
    var it = std.mem.tokenizeScalar(u8, c.steps, '\n');
    var n: u32 = 0;
    var step: u32 = 0;
    var buf: [64]u8 = undefined;
    while (it.next()) |l| : (n += 1) {
        const at, const text = std.mem.cutScalar(u8, l, ' ') orelse continue;
        assert(text.len > 0);
        if (at[0] != 'S') {
            const line = view.print(&buf, "{s}.l{d}", .{ id, n });
            try view.label(w, line, box, lineStyle(text[0]), text);
            continue;
        }
        step += 1;
        const stage = std.fmt.parseInt(u16, at[1..], 10) catch continue;
        var row_buf: [48]u8 = undefined;
        const row = view.print(&row_buf, "{s}.s{d}", .{ id, step });
        try view.node(w, row, "panel", box, "chat-step");
        var said: [16]u8 = undefined;
        const k = view.print(&said, "{d}.", .{step});
        try view.label(w, view.print(&buf, "{s}.n", .{row}), row, "chat-step-metric", k);
        try view.label(w, view.print(&buf, "{s}.text", .{row}), row, "chat-step-name", text);
        try rec.attr(w, "tooltip", text);
        try view.node(w, view.print(&buf, "{s}.spacer", .{row}), "panel", row, "spacer");
        try review(w, row, view.print(&buf, "{s}.show", .{row}), c, stage);
        var cmd: [96]u8 = undefined;
        if (stage == c.stages[0]) {
            const yes = nodeOf(&cmd, "approve", c, 1);
            try view.button(w, row, yes, "Accept", yes, false);
        } else if (stage == c.stage) {
            const no = nodeOf(&cmd, "deny", c, 1);
            try view.button(w, row, no, "Reject", no, false);
        }
    }
    if (step >= c.stages.len) return;
    const more = view.print(&buf, "and {d} more steps", .{c.stages.len - step});
    var m_buf: [40]u8 = undefined;
    try view.label(w, view.print(&m_buf, "{s}.rest", .{id}), box, "chat-diff", more);
}

/// The style of a line of changes, by its sign.
fn lineStyle(sign: u8) []const u8 {
    return switch (sign) {
        '+' => "chat-diff-add",
        '-' => "chat-diff-del",
        else => "chat-diff",
    };
}

/// A button that consents to nothing.
fn small(w: *Writer, row: []const u8, id: []const u8, text: []const u8, cmd: []const u8) !void {
    assert(!std.mem.startsWith(u8, id, "core."));
    assert(text.len > 0);
    try view.node(w, id, "button", row, "chat-stop");
    try rec.attr(w, "label", text);
    try rec.attr(w, "command", cmd);
}

/// Files the bar over the composer lists.
const LISTED_MAX = 6;
const BAR = "agent.review";

/// The box over the composer while cards are open, in the main chat: the files that change, a click
/// on one shows its change, and the two answers to all of them at once.
pub fn bar(w: *Writer, in: view.Inputs) Writer.Error!void {
    assert(in.gate != .off);
    assert(in.pane.cards.items.len <= chat.pane.CARDS_MAX);
    var files: u32 = 0;
    for (in.pane.cards.items) |c| files += @intFromBool(c.state == .open);
    if (files == 0) return;
    const open = view.unfolded(in, .changes);
    try view.node(w, BAR, "panel", "agent.over", "chat-changes");
    var buf: [64]u8 = undefined;
    var k: u32 = 0;
    if (open) for (in.pane.cards.items) |c| if (c.state == .open and k < LISTED_MAX) {
        try listed(w, c, k);
        k += 1;
    };
    if (open and files > LISTED_MAX) {
        const more = view.print(&buf, "and {d} more", .{files - LISTED_MAX});
        try view.label(w, BAR ++ ".more", BAR, "chat-changes-dir", more);
    }
    const head = BAR ++ ".head";
    try view.node(w, head, "panel", BAR, "chat-changes-head");
    const fold = BAR ++ ".fold";
    try view.node(w, fold, "panel", head, "chat-changes-fold");
    try rec.attr(w, "tooltip", if (open) "Fold the files" else "Show the files");
    try rec.attr(w, "command", "agent.toggle.changes");
    const s = if (files == 1) "" else "s";
    const text = view.print(&buf, "{d} file{s} with changes", .{ files, s });
    try view.label(w, BAR ++ ".text", fold, "chat-changes-text", text);
    try rec.attr(w, "icon", icons.ICON_FILE);
    try view.node(w, BAR ++ ".arrow", "label", fold, "chat-chev");
    try rec.attr(w, "icon", if (open) icons.ICON_OPEN else icons.ICON_SHUT);
    const no = "core.agent.reject_all";
    try view.node(w, no, "button", head, "core.chat-quiet");
    try rec.attr(w, "label", "Reject all");
    try rec.attr(w, "command", no);
    const yes = "core.agent.accept_all";
    try view.button(w, head, yes, "Accept all", yes, true);
}

/// Line `k` of the bar: what card `c` changes, and where. A click shows it, as its card's Review or
/// Open does, and consents to nothing.
fn listed(w: *Writer, c: Card, k: u32) Writer.Error!void {
    assert(c.state == .open);
    assert(k < LISTED_MAX);
    var id_buf: [32]u8 = undefined;
    const id = view.print(&id_buf, BAR ++ ".f{d}", .{k});
    var buf: [64]u8 = undefined;
    try view.node(w, id, "panel", BAR, "chat-changes-row");
    try rec.attr(w, "tooltip", c.path);
    const go = if (c.file) |f| view.print(&buf, "agent.toggle.f{d}", .{f.id}) else staged: {
        const at = .{ c.doc[0], c.doc[1], c.stage };
        break :staged view.print(&buf, "edit.show_staged.d{d}_{d}_{d}", at);
    };
    try rec.attr(w, "command", go);
    try counts(w, c, id, id);
    const name = std.fs.path.basename(c.path);
    try view.label(w, view.print(&buf, "{s}.name", .{id}), id, "chat-changes-name", name);
    const dir = std.fs.path.dirname(c.path) orelse "";
    try view.label(w, view.print(&buf, "{s}.dir", .{id}), id, "chat-changes-dir", dir);
}

/// How much card `c` changes, in `row`: a file's lines given and taken, a document's edits.
fn counts(w: *Writer, c: Card, row: []const u8, id: []const u8) Writer.Error!void {
    var buf: [32]u8 = undefined;
    var n_id: [48]u8 = undefined;
    const plus = view.print(&n_id, "{s}.plus", .{id});
    const f = c.file orelse {
        const n = if (c.stages.len > 1) c.stages.len else c.ops;
        const edits = view.print(&buf, "{d} edit{s}", .{ n, if (n == 1) "" else "s" });
        return view.label(w, plus, row, "chat-plus", edits);
    };
    assert(c.path.len > 0);
    try view.label(w, plus, row, "chat-plus", view.print(&buf, "+{d}", .{f.added}));
    const minus = view.print(&n_id, "{s}.minus", .{id});
    try view.label(w, minus, row, "chat-minus", view.print(&buf, "-{d}", .{f.removed}));
}

fn trimAgent(label: []const u8) []const u8 {
    assert(label.len < 1 << 16);
    const mark = harness.checkpoint.AGENT_MARK;
    return if (std.mem.endsWith(u8, label, mark)) label[0 .. label.len - mark.len] else label;
}
