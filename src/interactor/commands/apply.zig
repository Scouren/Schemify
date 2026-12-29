//! Edit requests: the commit helpers the arms use and the apply step.
//!
//! A frame carries ≤ `REQUESTS_MAX` requests (asserted on push). Transactions' ops live
//! in the editor's frame arena until `applyReqs` hands them to `doc.applyEdits`. Each
//! applied outcome bumps the document's epoch and the generation and queues a
//! `DocChanged` row for the plugins; a refusal is a status line. Allocation failure is the
//! only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const scene = @import("../../entity/scene/scene.zig");
const selection = @import("../../entity/selection/selection.zig");
const ed = @import("editor.zig");
const saving = @import("saving.zig");
const files = @import("files.zig");
const Editor = ed.Editor;
const DocHandle = doc.open.DocHandle;
const EditRequest = doc.requests.EditRequest;
const Edit = doc.requests.Edit;

/// One frame's edit requests (`Editor.gpa`-owned list).
pub const Reqs = std.ArrayList(EditRequest);

/// Characters a plugin's tab title keeps at most.
pub const TITLE_CHARS_MAX = 96;

/// Appends one request for document `h`, stamped with the frame's clock.
pub fn pushReq(e: *Editor, reqs: *Reqs, h: DocHandle, edit: Edit) Allocator.Error!void {
    assert(reqs.items.len < ed.REQUESTS_MAX);
    try reqs.append(e.gpa, .{ .doc = h, .edit = edit, .unix_ms = e.now_ms });
    assert(reqs.items.len <= ed.REQUESTS_MAX);
}

/// Appends one commit transaction labelled `label` (an undo entry); nothing for no ops.
pub fn commit(
    e: *Editor,
    reqs: *Reqs,
    h: DocHandle,
    label: []const u8,
    ops: []doc.Op,
) Allocator.Error!void {
    assert(label.len > 0);
    if (ops.len == 0) return;
    const before = reqs.items.len;
    try pushReq(e, reqs, h, .{ .tx = .{ .label = label, .mode = .commit, .ops = ops } });
    assert(reqs.items.len == before + 1);
}

/// Applies `reqs` (then clears them): `doc.applyEdits` and each outcome's bookkeeping.
/// Returns whether any document changed.
pub fn applyReqs(e: *Editor, reqs: *Reqs) Allocator.Error!bool {
    assert(reqs.items.len <= ed.REQUESTS_MAX);
    var outcomes: std.ArrayList(doc.requests.Outcome) = .empty;
    defer outcomes.deinit(e.gpa);
    const meets = try meetings(e, reqs.items);
    try e.project.applyEdits(e.gpa, e.frame.allocator(), reqs.items, &outcomes);
    assert(outcomes.items.len == reqs.items.len);
    var changed = false;
    var applied: u32 = 0;
    for (reqs.items, outcomes.items) |r, o| switch (o) {
        .committed, .undone, .redone, .staged, .dropped => {
            // ponytail: the elab tracking is the elab spec's step of the frame (`frame.zig`).
            if (e.session.docs.row(r.doc) != null) e.session.docs.bump(r.doc);
            try saving.flushJournal(e, r.doc); // the crash-recovery journal
            applied += 1;
            try e.out.doc_changed.append(e.gpa, r.doc);
            changed = true;
        },
        .moved => {}, // `met`
        .nothing => try e.refuse(
            if (r.edit == .undo) "nothing to undo" else "nothing to redo",
        ),
        .rejected => |errs| if (errs.len == 0) try e.refuse("edit rejected: ") else {
            const code = errs[0].code;
            try e.refusef("edit rejected: {s} {s}", .{ code.asStr(), code.meaning() });
        },
        .refused => |c| {
            const why = files.lockedWhy(e, r.doc);
            if (why.len > 0) try e.refuse(why) else {
                try e.refusef("edit refused: {s} {s}", .{ c.asStr(), c.meaning() });
            }
        },
    };
    for (meets, outcomes.items, reqs.items) |m, o, r| if (m) |x| try met(e, r.doc, x, o);
    if (reqs.items.len > 0) try dropGone(e);
    e.generation +%= applied;
    reqs.clearRetainingCapacity();
    return changed;
}

/// Takes the objects an edit removed (an undo of what was placed) out of the selection.
fn dropGone(e: *Editor) Allocator.Error!void {
    const h, _ = e.active() orelse return;
    const d = e.project.doc(h) orelse return;
    const all = e.selected();
    var left: std.ArrayList(selection.ObjKey) = try .initCapacity(e.frame.allocator(), all.len);
    for (all) |k| if (scene.edit.locOf(d, k) != null) left.appendAssumeCapacity(k);
    if (left.items.len < all.len) try e.setSelection(left.items);
}

/// An accepted stage meets what was changed in the same block since it was made.
const Meeting = struct { at: doc.Op.Subject, how: doc.stages.Settled, agent: bool };

/// Bytes of `Editor.told` kept while nobody takes them.
const TOLD_MAX = 1 << 12;

/// Each request's meeting, in the frame's arena; null for one that has none.
fn meetings(e: *Editor, reqs: []const EditRequest) Allocator.Error![]?Meeting {
    const a = e.frame.allocator();
    const out = try a.alloc(?Meeting, reqs.len);
    for (out, reqs) |*o, r| {
        o.* = null;
        const id = switch (r.edit) {
            .accept => |id| id,
            .accept_part => |p| p.id,
            else => continue,
        };
        const m = try doc.stages.moved(&e.project, a, r.doc, id) orelse continue;
        for (doc.requests.stages(&e.project, r.doc)) |s| if (s.id == id) {
            o.* = .{
                .at = m.at,
                .how = m.how,
                .agent = std.mem.endsWith(u8, s.label, " (agent)"),
            };
        };
    }
    assert(out.len == reqs.len);
    return out;
}

/// Says what became of a stage that met the person's own lines, and keeps it for the agent whose
/// change it was.
fn met(e: *Editor, h: DocHandle, m: Meeting, o: doc.requests.Outcome) Allocator.Error!void {
    if (o != .moved and (o != .committed or m.how != .merged)) return; // asked, and answered
    const block: doc.Target = if (o == .moved) o.moved else .{ .kind = m.at.kind, .key = m.at.key };
    const at = .{ e.session.docs.name(h), block.kind, block.key };
    assert(at[0].len > 0);
    if (o == .moved) {
        try e.sayf("{s}: not accepted: you changed the same lines of {t} {s} since this change " ++
            "was made. Accept it again to take its lines, or reject it", at);
    } else try e.sayf("{s}: accepted, and your own changes of {t} {s} since are kept", at);
    if (!m.agent or e.told.items.len > TOLD_MAX) return;
    const again = "Read it again before you change it.\n";
    if (o == .moved) {
        try e.told.print(e.gpa, "{s}: your change of {t} {s} was not accepted: the person " ++
            "changed the same lines since you staged it. " ++ again, at);
    } else try e.told.print(e.gpa, "{s}: your change of {t} {s} was accepted, merged with lines " ++
        "the person changed since you staged it. " ++ again, at);
}

/// A plugin's tab title as shown: control characters become spaces, it is cut at
/// `TITLE_CHARS_MAX` characters, the ends are trimmed, and `text` when nothing is left.
/// Written to `out` (≥ `4 * TITLE_CHARS_MAX` bytes).
pub fn tabTitle(title: []const u8, out: []u8) []const u8 {
    assert(out.len >= 4 * TITLE_CHARS_MAX);
    assert(std.unicode.utf8ValidateSlice(title));
    var n: usize = 0;
    var chars: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(title).iterator();
    while (it.nextCodepointSlice()) |c| : (chars += 1) {
        if (chars == TITLE_CHARS_MAX) break;
        // Cc: U+0000..U+001F, U+007F, and U+0080..U+009F (`C2 80`..`C2 9F`).
        const c1 = c.len == 2 and c[0] == 0xc2 and c[1] < 0xa0;
        const control = (c.len == 1 and (c[0] < 0x20 or c[0] == 0x7f)) or c1;
        if (control) out[n] = ' ' else @memcpy(out[n..][0..c.len], c);
        n += if (control) 1 else c.len;
    }
    const t = std.mem.trim(u8, out[0..n], " \t\n\r\x0b\x0c");
    return if (t.len == 0) "text" else t;
}

/// `title` as one file name: anything but ASCII letters, digits, `.`, `-` and `_`
/// becomes `_` (one per character). Written to `out` (≥ `title.len` bytes).
pub fn textKey(title: []const u8, out: []u8) []const u8 {
    assert(out.len >= title.len);
    var n: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(title).iterator();
    while (it.nextCodepointSlice()) |c| : (n += 1) {
        const b = c[0];
        const plain = std.ascii.isAlphanumeric(b) or b == '.' or b == '-' or b == '_';
        const keep = c.len == 1 and plain;
        out[n] = if (keep) b else '_';
    }
    assert(std.mem.indexOfAny(u8, out[0..n], "/\\") == null);
    return out[0..n];
}

test "plugin titles are sanitized" {
    const t = std.testing;
    var buf: [4 * TITLE_CHARS_MAX]u8 = undefined;
    try t.expectEqualStrings("a.lua (diff)", tabTitle("a.lua (diff)", &buf));
    try t.expectEqualStrings("x y", tabTitle(" x\ny\t", &buf));
    try t.expectEqualStrings("text", tabTitle("\n\r", &buf));
    var e200: [400]u8 = undefined;
    for (0..200) |i| @memcpy(e200[2 * i ..][0..2], "\u{e9}");
    const cut = tabTitle(&e200, &buf);
    try t.expectEqual(@as(usize, TITLE_CHARS_MAX), try std.unicode.utf8CountCodepoints(cut));
    var kb: [64]u8 = undefined;
    try t.expectEqualStrings(".._a_b_c", textKey("../a b/c", &kb));
    try t.expectEqualStrings("ota.shcomp__diff_", textKey("ota.shcomp (diff)", &kb));
}
