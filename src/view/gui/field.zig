//! Text fields of the UI walk: a field's face and its edit buffer, the keys of the composer's
//! menu taken from a focused text area, and the caret placed where the shaper laid the text.
//!
//! **What a field gives back is all of its text or nothing.** The edit buffer holds `ui.FIELD_MAX`
//! bytes. A longer value is read only, whatever field it is in: it shows its beginning and `LONG`,
//! and runs neither `input` nor `command`. Typed or pasted text with no room for all of it is not
//! taken at all (`Intent.refused`).

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const ui = @import("../../entity/ui/ui.zig");
const cut = @import("cut.zig");
const look = @import("look.zig");
const overlay = @import("overlay.zig");
const row_mod = @import("row.zig");
const scroll_view = @import("scroll.zig");
const split_view = @import("split.zig");
const view = @import("ui.zig");

const Frame = lcgf.frame.Frame;
const Id = lcgf.types.Id;
const NodeIx = ui.NodeIx;
const Props = look.Props;
const Walk = view.Walk;
const Chrome = view.Chrome;
const idOf = view.idOf;
const NO_NODE = ui.NO_NODE;

/// What stands under a value too long to edit, and what to do with it: the composer's button sends
/// all of it, anything else is in a file.
const LONG = "Read-only: {d} KB of text, and a field edits {d} KB. {s}";
const LONG_CHAT = "It is sent whole.";
const LONG_FILE = "Change it in its file, with another program.";

/// Lines a text area grows to with its wrapped text before it scrolls (a chat input's cap).
pub const AREA_ROWS = 8;
/// The same of a text of the docs page.
const DOC_ROWS = 24;

/// Commands that set one value. Leaving their field runs them as Enter does, so what was typed is
/// never dropped without a word; any other field's command acts (sends, picks, searches), and only
/// Enter runs it.
const SETS = [_][]const u8{
    "cell.set", "settings.set", "settings.step", "view.set_grid", "view.set_snap",
};

/// A text field (`area`: a text area, which wraps and grows from one line to `AREA_ROWS`, then
/// scrolls): the focused one edits the chrome's buffer; the others show their `value` and take the
/// keyboard on a click. A change runs `input`; Enter runs `command` with the text. In a text area
/// Ctrl+Enter does and Enter starts a line, but in the chat's, where Enter sends.
pub fn field(w: *Walk, i: NodeIx, p: Props, area: bool) void {
    const t = w.m.t;
    const id = t.nodes.items(.id)[i];
    assert(id != .none);
    const lid = idOf(t, i);
    const face = faceOf(w, i, p, area);
    if (w.flag(i, .disabled)) {
        _ = w.f.open(lid, face);
        _ = w.f.text(w.str(i, .value), look.text(p, look.dimmed(p.color(.fg))));
        return w.f.close();
    }
    const value = w.str(i, .value);
    const long = value.len > ui.FIELD_MAX;
    const focused = w.ch.focus == id;
    // An unfocused field shows its value from a buffer of its own: the focused field's text lives
    // in the chrome's, which a field drawn later in the frame must not overwrite.
    const ed = if (focused) &w.ch.edit else &w.ch.idle;
    if (focused) keepWhole(ed, value, long) else show(ed, value, area);
    ed.editor().mode.read_only = long;
    if (focused and ed.ed.history.c.at.len == 0) ed.ed.history = w.ch.undo.history();
    var th: lcgf.widgets_base.Theme = .{ .text = p.color(.fg), .text_px = p.fontPx() };
    th.accent = look.orBase(p.color(.@"active-fg"), th.accent); // its ring, caret and selection
    // The docs page's text is written like a document: Enter breaks a line, Ctrl+Enter is done.
    const text = area and std.mem.startsWith(u8, w.m.s.get(id), "docs.");
    const rows: lcgf.widgets_textarea.Options = .{
        .rows = .{ .min = 1, .max = if (text) DOC_ROWS else AREA_ROWS },
        .enter = if (inChat(w, id)) .submit else .newline,
    };
    // The field does not see the keys the composer's menu, the chat and its find bar take.
    const in = w.f.in;
    defer w.f.in = in;
    var evs: [64]KeyEvent = undefined;
    var mine: lcgf.input.Input = in.*;
    if (focused) {
        const took = if (area) chatKeys(w, in.events, &evs) else findKeys(w, in.events, &evs);
        mine.events = typing(if (took) evs[0..@min(in.events.len, evs.len)] else in.events, &evs);
        w.f.in = &mine;
    }
    if (focused and !area) mine.events = untilEnter(mine.events);
    if (focused and !long and !fits(ed, in.text)) {
        mine.events = withoutText(mine.events, &evs);
        w.f.in = &mine;
        w.out.push(.{ .refused = .{ .bytes = in.text.len } });
    }
    if (text and focused) if (chorded(in.events, ENTER, CTRL)) {
        return w.out.push(.{ .command = .{ .node = i, .arg = ed.text() } });
    };
    var cut_buf: [cut.MAX]u8 = undefined;
    const r = if (area)
        lcgf.widgets_textarea.textareaFace(w.f, &th, lid, ed, rows, w.str(i, .label), face)
    else
        lcgf.widgets_textfield.textfieldFace(w.f, &th, lid, ed, hint(w, i, p, &cut_buf), face);
    // Not while it is written in: the pointer rests where it was clicked, over what stands around.
    if (ed.text().len == 0 and !focused) overlay.tipTarget(w, i, r);
    if (!area and r.held and cut.real_text) {
        pointed(w.f, ed, r, w.f.lastRect(lid).x0 + face.pad[0], p.fontPx());
    }
    if (!area and focused) onRun(w.f, lid, ed.editor(), p.fontPx());
    if (long) note(w, id, p, value.len);
    // By Tab the keyboard comes to the whole text: what is typed replaces it.
    const tabbed = !focused and r.focused and !r.pressed;
    if (tabbed and !area) ed.editor().caret = @intCast(ed.text().len);
    if (!focused and (r.pressed or r.focused)) w.ch.edit = ed.*;
    if (r.pressed or r.focused) w.ch.focus = id;
    // A press elsewhere (the canvas, another row) took the toolkit's keyboard from the field:
    // the shortcuts are the canvas's again.
    if (focused and !r.pressed and !r.focused) w.ch.focus = .none;
    if (w.ch.focus == id and !long) give(w, i, area); // a value's beginning is never given back
}

/// `field` with room for lines. The toolkit places one caret a frame, and an area asks for its own
/// without the keyboard too: that of the field that has it stays.
pub fn textArea(w: *Walk, i: NodeIx, p: Props) void {
    const k = w.f.ctx.kept orelse return field(w, i, p, true);
    const caret = .{ k.caret_node, k.caret_key, k.caret_at };
    field(w, i, p, true);
    if (w.ch.focus != w.m.t.nodes.items(.id)[i]) k.caret_node, k.caret_key, k.caret_at = caret;
}

/// The box of field `i` of class `p`.
fn faceOf(w: *const Walk, i: NodeIx, p: Props, area: bool) lcgf.types.Style {
    var face = look.sized(look.frame(p), p, .{ .row = w.parent().?.row, .stretch = true });
    if (p.get(.width) == 0 and face.size[0].kind == .fit) face.size[0] = .px(120);
    // One whose class grows and has a width is as wide as that, or as the room its row leaves it.
    const own = w.m.t.styles.lookup(w.m.t.nodes.items(.class)[i], .width) orelse 0;
    if (p.get(.grow) != 0 and own != 0) face.max[0] = @floatFromInt(own);
    face.min[1] = p.fontPx() + 8;
    // LCGF's own field style clips its scrolled text; a face of ours must say so too.
    face.clip = true;
    if (area) {
        face.size[1] = .fit; // its lines size it, between the area's own min and max
        return face;
    }
    // A line that its bar stretches stands in the middle, with its caret.
    const was = w.f.lastRect(idOf(w.m.t, i));
    const high = was.y1 - was.y0;
    const over = (high - p.fontPx() * (lcgf.protocol.Mono{}).line) / 2 - face.border;
    if (over > face.pad[1]) face.pad[1] = @round(over);
    return face;
}

/// What the focused field `i` gives back this frame: a change and a submit, each with its text.
fn give(w: *Walk, i: NodeIx, area: bool) void {
    const t = w.m.t;
    const id = t.nodes.items(.id)[i];
    assert(w.ch.focus == id);
    const res = w.ch.edit.result;
    if (res.full) w.out.push(.{ .refused = .{ .bytes = 1 } }); // a new line, in a full buffer
    const txt = w.ch.edit.text();
    if (res.changed and t.nodes.items(.input)[i] != .none) {
        w.out.push(.{ .input = .{ .node = i, .text = txt } });
        if (w.m.dialog != NO_NODE) w.ch.hl = NO_NODE; // other rows: the first of them
    }
    if (res.submitted) {
        // A field may have only an `input` (a live filter): Enter just gives the keyboard back.
        if (overlay.walked(w)) {
            w.out.push(.{ .command = .{ .node = w.ch.hl } });
        } else if (t.nodes.items(.command)[i] != .none) {
            w.out.push(.{ .command = .{ .node = i, .arg = txt } });
        }
        w.ch.focus = .none;
        // A page field's Enter gives the keyboard back; a dialog's field and a text area (the
        // chat's input) keep it for the next line.
        if (w.m.dialog == NO_NODE and !area) w.f.ctx.inter.focus = 0;
    }
    assert(w.ch.focus == .none or w.ch.focus == id);
}

fn inChat(w: *const Walk, id: ui.Sym) bool {
    return std.mem.startsWith(u8, w.m.s.get(id), "agent.");
}

/// What the field with the keyboard holds that its value does not have yet, when its command sets
/// one (`SETS`): the command that would keep it.
pub fn unsaved(m: *const view.Model, ch: *Chrome) ?view.Intent {
    if (ch.focus == .none) return null;
    const nodes = &m.t.nodes;
    const i = nodes.find(ch.focus) orelse return null;
    const command = m.s.get(nodes.items(.command)[i]);
    for (SETS) |set| {
        if (std.mem.eql(u8, set, command)) break;
    } else return null;
    const value = m.s.get(nodes.prop(.value)[i]);
    if (value.len > ui.FIELD_MAX or std.mem.eql(u8, value, ch.edit.text())) return null;
    return .{ .command = .{ .node = i, .arg = ch.edit.text() } };
}

/// Before the rows are drawn: the field that lost the toolkit's keyboard (Tab, a press elsewhere)
/// gives its text back, from a copy: the next field takes the edit buffer in this same frame. A
/// press that takes hold of a divider or a scroll bar leaves the caret where it is.
pub fn leave(w: *Walk) void {
    if (w.focus == NO_NODE) return;
    const id = @backingInt(idOf(w.m.t, w.focus));
    if (w.f.ctx.inter.focus != id and gripped(w)) w.f.ctx.inter.focus = id;
    if (w.f.ctx.inter.focus == id) return;
    var out = unsaved(w.m, w.ch) orelse return;
    const text = out.command.arg;
    assert(text.len <= w.ch.left.len);
    @memcpy(w.ch.left[0..text.len], text);
    out.command.arg = w.ch.left[0..text.len];
    w.out.push(out);
    w.ch.focus = .none;
}

/// Whether this frame's press is on a split's divider or a scroll bar.
fn gripped(w: *const Walk) bool {
    const at = w.f.ctx.inter.pressed;
    if (at == 0) return false;
    for (w.m.t.nodes.items(.kind), 0..) |kind, i| {
        const id = idOf(w.m.t, @intCast(i));
        const grip = switch (kind) {
            .split => id.with(split_view.DIVIDER),
            .scroll => id.with(scroll_view.BAR),
            else => continue,
        };
        if (@backingInt(grip) == at) return true;
    }
    return false;
}

/// The line under field `id`'s value of `len` bytes: why it cannot be edited, and what to do.
fn note(w: *Walk, id: ui.Sym, p: Props, len: usize) void {
    assert(len > ui.FIELD_MAX);
    const chat = inChat(w, id);
    var buf: [LONG.len + LONG_FILE.len + 40]u8 = undefined;
    const args = .{ len >> 10, ui.FIELD_MAX >> 10, if (chat) LONG_CHAT else LONG_FILE };
    const line = std.fmt.bufPrint(&buf, LONG, args) catch @panic("two numbers fit");
    var ts = look.text(p, p.color(.fg));
    ts.wrap = true;
    _ = w.f.textStyled(line, ts, .{ .shrink = true, .size = .{ .fill, .fit } });
}

/// A field's edit buffer.
const Edit = @FieldType(Chrome, "edit");

/// Edits of the focused field that Ctrl+Z takes back, at most.
const STEPS_MAX = 512;
/// The memory of those edits, and of their text. Another text in the field has none of them.
pub const Undo = struct {
    kinds: [STEPS_MAX]History.Kind = undefined,
    nums: [6][STEPS_MAX]u32 = undefined,
    bytes: [ui.FIELD_MAX]u8 = undefined,

    /// A history over it, empty.
    fn history(u: *Undo) History {
        const at, const len, const from, const group, const caret, const anchor =
            .{ &u.nums[0], &u.nums[1], &u.nums[2], &u.nums[3], &u.nums[4], &u.nums[5] };
        return .{ .bytes = &u.bytes, .c = .{
            .kind = &u.kinds,
            .at = at,
            .len = len,
            .from = from,
            .group = group,
            .caret = caret,
            .anchor = anchor,
        } };
    }
};
const History = lcgf.text_history.History;

/// Shows `value` (its beginning, when it is too long) in `ed`, as a field without the keyboard: of
/// one line, from its start.
fn show(ed: *Edit, value: []const u8, area: bool) void {
    ed.ed = .{ .b = .{ .buf = &ed.bytes } };
    ed.set(value);
    if (!area) ed.editor().place(0);
    ed.scroll = 0;
    ed.held = false;
    ed.result = .{};
    assert(ed.text().len == value.len or value.len > ui.FIELD_MAX);
}

/// Keeps the beginning of a too long value out of an edit: `ed`, the focused field's, has it only
/// while the value is `long`, and then nothing else.
fn keepWhole(ed: *Edit, value: []const u8, long: bool) void {
    const was = ed.editor().mode.read_only;
    if (long == was and (!long or std.mem.startsWith(u8, value, ed.text()))) return;
    ed.ed.history = .{};
    ed.set(value);
    assert(long or ed.text().len == value.len);
}

/// Whether `ed` has room for all of `typed`, in place of its selection.
fn fits(ed: *Edit, typed: []const u8) bool {
    const sel = ed.editor().selection();
    const kept = ed.text().len - (sel[1] - sel[0]);
    assert(kept <= ui.FIELD_MAX);
    return typed.len <= ui.FIELD_MAX - kept;
}

const ENTER = 0x28;

/// Whether key `code` went down with exactly `mods` held.
fn chorded(events: []const KeyEvent, code: u8, mods: u8) bool {
    for (events) |e| {
        if (e.kind == .press and e.code == code and @as(u8, @bitCast(e.mods)) == mods) return true;
    }
    return false;
}

/// `events` up to the Enter that submits the line: a key pressed after it is no part of the text.
fn untilEnter(events: []const KeyEvent) []const KeyEvent {
    for (events, 1..) |e, n| if (e.kind == .press and e.code == ENTER) return events[0..n];
    return events;
}

/// Copies `events` to `out` without the presses of the keys that type a character: the editor does
/// nothing at one but end what one Ctrl+Z takes back. A blank ends it, so that is a word.
fn typing(events: []const KeyEvent, out: *[64]KeyEvent) []const KeyEvent {
    const n = @min(events.len, out.len);
    for (events[0..n], out[0..n]) |e, *o| {
        const types = switch (e.code) {
            0x04...0x27, 0x2d...0x38 => !e.mods.ctrl and !e.mods.alt and !e.mods.cmd,
            else => false,
        };
        const press = e.kind == .press or e.kind == .repeat;
        o.* = if (types and press) .{ .kind = .release } else e;
    }
    return out[0..n];
}

/// Copies `events` to `out` with the typed text taken out (an event keeps its place, which the
/// toolkit counts by).
fn withoutText(events: []const KeyEvent, out: *[64]KeyEvent) []const KeyEvent {
    const n = @min(events.len, out.len);
    for (events[0..n], out[0..n]) |e, *o| o.* = if (e.kind == .text) .{ .kind = .release } else e;
    return out[0..n];
}

const KeyEvent = std.meta.Elem(@TypeOf(@as(lcgf.input.Input, undefined).events));

/// The menu's keys (USB HID codes) and the nodes they run, as a click on them does.
const MENU_KEYS = [_]struct { u8, []const u8 }{
    .{ 0x52, "agent.menu.prev" }, .{ 0x51, "agent.menu.next" },
    .{ 0x28, "agent.menu.pick" }, .{ 0x58, "agent.menu.pick" },
    .{ 0x2b, "agent.menu.pick" }, .{ 0x29, "agent.menu.close" },
};

/// Other keys of the composer (USB HID), the modifiers they need, the node they press, as a click
/// does, and whether only an empty composer gives them up. While the menu is up its keys are its
/// own.
const CHAT_KEYS = [_]struct { u8, u8, []const u8, bool }{
    .{ 0x28, CTRL, NOW, false }, // Enter: at the running turn's next step
    .{ 0x28, ALT, NOW, false },
    .{ 0x29, 0, "agent.stop", false }, // Escape
    .{ 0x07, CTRL, "agent.stop", false }, // D
    .{ 0x52, 0, "agent.more.recall", true }, // Up
    .{ 0x2b, SHIFT, "agent.more.mode", false }, // Tab: Agent or Ask, never Dangerously Allow
    .{ 0x09, CTRL, "agent.more.find", false }, // F
};
/// What Alt+Enter and Ctrl+Enter press while a turn runs; with none running Alt+Enter sends as
/// Enter does, and in an empty box it sends the oldest message that waits.
const NOW = "agent.send.now";
const SEND = "agent.send";
const QUEUED = "agent.send.queued";
/// Keys that turn the log: Page Up and Down, and with Ctrl Home and End.
const PAGE_KEYS = [_]struct { u8, u8, f32 }{
    .{ 0x4b, 0, -1 },
    .{ 0x4e, 0, 1 },
    .{ 0x4a, CTRL, -std.math.floatMax(f32) },
    .{ 0x4d, CTRL, std.math.floatMax(f32) },
};
/// Alt+Y and Alt+N answer the pinned ask, wherever the keyboard is: they press its Allow or Deny.
const ASK_KEYS = [_]struct { u8, []const u8 }{
    .{ 0x1c, "core.agent.allow." }, .{ 0x11, "core.agent.deny." },
};
/// The row of the pinned ask's buttons, and how long it must have been on screen before a key
/// answers it: a key the person was pressing anyway answers nothing.
const ASK_ROW = "core.agent.ask.buttons";
pub const ASK_SECONDS = 0.6;
const CTRL: u8 = @bitCast(@FieldType(KeyEvent, "mods"){ .ctrl = true });
const SHIFT: u8 = @bitCast(@FieldType(KeyEvent, "mods"){ .shift = true });
const ALT: u8 = @bitCast(@FieldType(KeyEvent, "mods"){ .alt = true });

/// Copies `events` to `out` with the keys the composer takes blanked (an event keeps its place,
/// which the toolkit counts by) and runs their nodes: the menu's while it is up, else the chat's.
/// False: the area is no composer.
fn chatKeys(w: *Walk, events: []const KeyEvent, out: *[64]KeyEvent) bool {
    assert(w.ch.focus != .none);
    const name = w.m.s.get(w.ch.focus);
    if (!std.mem.startsWith(u8, name, "agent.input.")) return false;
    if (w.m.dialog != NO_NODE) return false; // Escape is the drawer's, not the turn's
    const menu = nodeOf(w, "agent.menu") != null;
    for (events[0..@min(events.len, out.len)], 0..) |e, k| {
        out[k] = e;
        const mods: u8 = @bitCast(e.mods);
        const down = e.kind == .press or e.kind == .repeat;
        if (menu and mods == 0) for (MENU_KEYS) |key| {
            if (e.code != key[0]) continue;
            out[k].code = 0;
            if (down) if (nodeOf(w, key[1])) |n| w.out.push(.{ .command = .{ .node = n } });
        };
        if (out[k].code == 0) continue;
        for (PAGE_KEYS) |key| if (e.code == key[0] and mods == key[1]) {
            out[k].code = 0;
            if (down) scroll_view.page(w, key[2]);
        };
        for (CHAT_KEYS) |key| if (e.code == key[0] and mods == key[1]) {
            if (key[3] and w.ch.edit.text().len > 0) continue;
            // While an ask waits Shift+Tab goes back, to its answers.
            if (mods == SHIFT and nodeOf(w, ASK_ROW) != null) continue;
            const alt_enter = mods == ALT;
            const n = if (alt_enter) immediate(w) orelse {
                out[k].code = 0; // it is this key all the same: no new line
                continue;
            } else nodeOf(w, key[2]) orelse continue;
            out[k].code = 0;
            if (e.kind == .press) w.out.push(.{ .command = .{ .node = n } });
        };
        if (answers(w.ch, e)) out[k].code = 0;
    }
    return true;
}

/// The find bar's field, its keys (USB HID) with their modifiers, and the nodes they press: Enter
/// goes to the match before, Shift+Enter to the one after, Escape shuts the bar.
const FIND = "agent.find.text";
const FIND_KEYS = [_]struct { u8, u8, []const u8 }{
    .{ 0x28, 0, "agent.find.prev" }, .{ 0x58, 0, "agent.find.prev" },
    .{ 0x52, 0, "agent.find.prev" }, .{ 0x28, SHIFT, "agent.find.next" },
    .{ 0x51, 0, "agent.find.next" }, .{ 0x29, 0, "agent.find.close" },
};

/// `chatKeys` of the find bar, which keeps the keyboard. False: the field is another.
fn findKeys(w: *Walk, events: []const KeyEvent, out: *[64]KeyEvent) bool {
    if (!std.mem.eql(u8, w.m.s.get(w.ch.focus), FIND) or w.m.dialog != NO_NODE) return false;
    for (events[0..@min(events.len, out.len)], 0..) |e, k| {
        out[k] = e;
        for (FIND_KEYS) |key| if (e.code == key[0] and @as(u8, @bitCast(e.mods)) == key[1]) {
            out[k].code = 0;
            if (e.kind != .press and e.kind != .repeat) break;
            if (nodeOf(w, key[2])) |n| w.out.push(.{ .command = .{ .node = n } });
        };
    }
    return true;
}

/// What Alt+Enter presses: the words in the box go into the running turn now (or are sent, with
/// none running); in an empty box the first waiting message that is not on its way does.
fn immediate(w: *const Walk) ?NodeIx {
    const empty = std.mem.trim(u8, w.ch.edit.text(), " \t\r\n").len == 0;
    return if (empty) nodeOf(w, QUEUED) else nodeOf(w, NOW) orelse nodeOf(w, SEND);
}

/// The pinned ask's button `<prefix><number>`; null when it has none drawn.
fn askNode(w: *const Walk, prefix: []const u8) ?NodeIx {
    const row = nodeOf(w, ASK_ROW) orelse return null;
    const t = w.m.t;
    for (row + 1..t.nodes.items(.end)[row]) |k| {
        const i: NodeIx = @intCast(k);
        if (oneAsk(prefix, w.m.s.get(t.nodes.items(.id)[i]))) return i;
    }
    return null;
}

/// Whether node `name` is `<prefix><number>`: the answer of one ask. Whatever row it stands in,
/// no other form (Always's `<n>a<hash>`, Deny's `<n>w`, Dangerously Allow's words) is pressed by a
/// key.
fn oneAsk(prefix: []const u8, name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, prefix) or name.len == prefix.len) return false;
    for (name[prefix.len..]) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

test "a key answers one ask, and no other form of the answer" {
    const t = std.testing;
    const allow = "core.agent.allow.";
    try t.expect(oneAsk(allow, allow ++ "7"));
    try t.expect(oneAsk("core.agent.deny.", "core.agent.deny.12"));
    for ([_][]const u8{
        "7a0123456789abcdef", "7w", "7a", "dangerous", "everything", "", "g1", "+7", "7 ", "x7",
    }) |tail| {
        var buf: [64]u8 = undefined;
        try t.expect(!oneAsk(allow, try std.fmt.bufPrint(&buf, allow ++ "{s}", .{tail})));
    }
    try t.expect(!oneAsk(allow, "core.agent.deny.7"));
}

/// Whether key event `e` is the pinned ask's, wherever the keyboard is.
pub fn answers(ch: *const Chrome, e: KeyEvent) bool {
    if (ch.ask_for == .none or @as(u8, @bitCast(e.mods)) != ALT) return false;
    return e.code == ASK_KEYS[0][0] or e.code == ASK_KEYS[1][0];
}

/// Notes since when the ask that is pinned now has been on the screen (each frame), and presses the
/// answer a key of this frame gives.
pub fn askShown(w: *Walk) void {
    const i = askNode(w, "core.agent.allow.");
    const id = if (i) |n| w.m.t.nodes.items(.id)[n] else .none;
    if (id == w.ch.ask_for) {
        for (w.f.in.events) |e| if (e.kind == .press and answers(w.ch, e)) {
            for (ASK_KEYS) |key| if (e.code == key[0]) {
                if (askButton(w, key[1])) |n| w.out.push(.{ .command = .{ .node = n } });
            };
        };
        return;
    }
    w.ch.ask_for = id;
    w.ch.ask_at = w.f.in.time;
}

/// The button a key of the person's presses: only one that has been drawn in the window for
/// `ASK_SECONDS`, with no dialog and no menu over it. No other node is one, so a key never
/// reaches Dangerously Allow's; and only input of the window gets here: a command, a plugin or
/// the agent has no key to press.
fn askButton(w: *const Walk, prefix: []const u8) ?NodeIx {
    const i = askNode(w, prefix) orelse return null;
    if (w.ch.ask_for == .none or w.f.in.time - w.ch.ask_at < ASK_SECONDS) return null;
    if (w.m.dialog != NO_NODE or w.ch.menus_len > 0) return null;
    const r = w.f.lastRect(idOf(w.m.t, i));
    const v = w.f.in.viewport;
    const inside = r.x0 >= 0 and r.y0 >= 0 and r.x1 <= v[0] and r.y1 <= v[1];
    return if (inside and r.x1 > r.x0 and r.y1 > r.y0) i else null;
}

fn nodeOf(w: *const Walk, id: []const u8) ?NodeIx {
    return w.m.t.nodes.find(w.m.s.find(id) orelse return null);
}

/// What an empty field shows, as it fits the field.
fn hint(w: *const Walk, i: NodeIx, p: Props, buf: *[cut.MAX]u8) []const u8 {
    const room = row_mod.room(w.f.lastRect(idOf(w.m.t, i)), p);
    return cut.cut(w.str(i, .label), room, .{ .px = p.fontPx() }, buf);
}

/// Moves the caret of a held field to the letter under the pointer, its text starting at `x0`:
/// LCGF counts `Mono` advances, which run past a proportional face's letters.
fn pointed(f: *const Frame, ed: anytype, r: lcgf.types.Response, x0: f32, px: f32) void {
    const e = ed.editor();
    const text = ed.text();
    var left = f.in.pointer[0] - x0 + ed.scroll;
    var at: usize = 0;
    while (at < text.len) {
        // tidy: allow(swallowed-error) the editor keeps whole characters
        const n = std.unicode.utf8ByteSequenceLength(text[at]) catch 1;
        const wide = cut.extent(text[at..@min(at + n, text.len)], .{ .px = px });
        if (left < wide / 2) break;
        left -= wide;
        at += n;
    }
    e.caret = @intCast(@min(at, text.len));
    if (r.pressed and !f.in.mods.shift) e.anchor = e.caret;
    assert(e.caret <= text.len);
}

/// Puts the caret and the selection of the field `id` just built where the shaper laid its text:
/// LCGF's text field places them by `Mono` advances, which run past a proportional face's text.
/// Its last rows are its selection bands, its text leaf and its caret.
// ponytail: the horizontal scroll still follows `Mono` advances; a laid-out view of the run
// (`widgets_textfield` `s.view`) moves it too, and makes this and `pointed` one line.
fn onRun(f: *Frame, id: Id, e: anytype, px: f32) void {
    const tr = f.tree();
    const bands = lcgf.widgets_textfield.bands;
    const field_row = tr.find(id);
    if (field_row == lcgf.types.none or tr.len < field_row + 3 + bands) return;
    const parents = tr.c.parent;
    assert(parents[tr.len - 1] == field_row); // the caret
    assert(parents[tr.len - 2] == field_row); // the text
    const key = std.hash.Wyhash.hash(1, std.mem.asBytes(&id));
    f.keepText(@fromBackingInt(tr.len - 2), key, null);
    f.keepCaret(@fromBackingInt(tr.len - 1), key, e.shownCaret());
    if (!cut.real_text) return;
    const sel = e.selection();
    const band = tr.len - 2 - bands;
    const from = cut.extent(e.text()[0..sel[0]], .{ .px = px });
    const wide = cut.extent(e.text()[sel[0]..sel[1]], .{ .px = px });
    tr.c.offset[0][band] = from;
    tr.c.min[0][band] = wide;
    tr.c.max[0][band] = wide;
}
