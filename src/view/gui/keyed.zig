//! Keyboard focus on the page's buttons, check boxes, dropdowns and rows, and on the chat's rows
//! and cards: Tab moves it (the toolkit's), the arrows move it inside a list, a ring shows where it
//! is, Enter or Space presses what has it. A press is the person's key event on a node drawn this
//! frame, and leaves as the click on it does. What says yes to more than one ask (Dangerously
//! Allow, Always in this chat) or trusts something (`core.trust`, `core.grants`) takes a click
//! only, in a dropdown's list too (`takes`).

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const ui = @import("../../entity/ui/ui.zig");
const view = @import("ui.zig");

const NodeIx = ui.NodeIx;
const Walk = view.Walk;

/// USB HID codes of Enter and Space.
const ENTER = 0x28;
const KEYS = [_]u8{ ENTER, 0x2c };
/// The nodes that answer an ask yes.
const ALLOW = "core.agent.allow.";
/// The properties form's nodes (`presenter/editor/props_form.zig`).
const FORM = "props.form.";
/// The nodes a key presses, by what their id starts with: the chat's and the form's, then the ones
/// that wait for Tab, as Space and Enter are the canvas's while the pointer works there.
const CHAT = [_][]const u8{ "agent.", "core.agent.", FORM };
const TABBED = [_][]const u8{
    "dialog.", "core.store.", "activity.", "dock.", "explorer.", "search.", "docs.", "cell.",
};
/// The lists the arrows walk, one stop for Tab.
const LISTS = [_][]const u8{ "explorer.list", "explorer.cell", "search.list" };
/// Down, Up, Right, Left, Home and End: a list's.
const LIST_KEYS = [_]u8{ 0x51, 0x52, 0x4f, 0x50, 0x4a, 0x4d };
const Focus = lcgf.focus.Focus;

/// Notes, as a frame begins, whether the keyboard is what moves the focus now.
pub fn begin(w: *Walk) void {
    const focus: *const Focus = &w.f.ctx.focus;
    if (focus.taken != 0) w.ch.tabbed = true;
    if (!focus.visible) w.ch.tabbed = false; // a press took it back
    w.ch.in_list = false;
}

/// Whether a key of this frame presses node `i`, whose response is `r`.
pub fn pressed(w: *Walk, i: NodeIx, r: lcgf.types.Response) bool {
    if (!r.focused or !live(w)) return false;
    const name = w.m.s.get(w.m.t.nodes.items(.id)[i]);
    const tabbed = starts(name, &TABBED);
    // The page's nodes are not pressed under a dialog, nor before Tab went to them.
    if (w.m.dialog != ui.NO_NODE and !tabbed) return false;
    if (!takes(name) or (tabbed and !w.ch.tabbed)) return false;
    w.ch.keyed = i;
    w.ch.in_list = starts(name, &.{ "explorer.", "search." });
    for (w.f.in.events) |e| {
        if (e.kind != .press or @as(u8, @bitCast(e.mods)) != 0) continue;
        if (std.mem.indexOfScalar(u8, &KEYS, e.code) == null) continue;
        // Enter in the form is OK, as from its fields: a check box is turned with Space.
        const box = w.m.t.nodes.items(.kind)[i] == .checkbox;
        if (e.code != ENTER or !box or !inForm(w, i)) return true;
        const ok = w.m.t.nodes.find(w.m.s.find(FORM ++ "ok") orelse return false);
        if (ok) |n| w.out.push(.{ .command = .{ .node = n } });
        return false;
    }
    return false;
}

/// Whether a key of this frame opens dropdown `i` or folds section `i`, whose response is `r`. The
/// chat's hold what takes a click only.
pub fn opens(w: *Walk, i: NodeIx, r: lcgf.types.Response) bool {
    const name = w.m.s.get(w.m.t.nodes.items(.id)[i]);
    return (inForm(w, i) or starts(name, &TABBED)) and pressed(w, i, r);
}

/// Whether scroll pane `i` is a list the arrows walk.
pub fn isList(w: *const Walk, i: NodeIx) bool {
    const name = w.m.s.get(w.m.t.nodes.items(.id)[i]);
    for (LISTS) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

/// Whether Tab and the arrows go past button `i`: a tree row's chevron, which does what the name
/// beside it does.
pub fn passes(w: *const Walk, i: NodeIx) bool {
    return std.mem.endsWith(u8, w.m.s.get(w.m.t.nodes.items(.id)[i]), ".arrow");
}

/// Whether node `i`, which has the keyboard, is brought into sight by the pane it is in: the
/// chat's log keeps its own place.
pub fn reveals(w: *const Walk, i: NodeIx) bool {
    const name = w.m.s.get(w.m.t.nodes.items(.id)[i]);
    return inForm(w, i) or (w.ch.tabbed and starts(name, &TABBED));
}

/// What row `i` with a command senses: Tab does not stop at one that only a click runs.
pub fn sense(w: *const Walk, i: NodeIx) lcgf.types.Sense {
    const name = w.m.s.get(w.m.t.nodes.items(.id)[i]);
    return if (clickOnly(name)) .{ .hover = true, .click = true } else .button;
}

/// Whether node `i` is the properties form's.
pub fn inForm(w: *const Walk, i: NodeIx) bool {
    return std.mem.startsWith(u8, w.m.s.get(w.m.t.nodes.items(.id)[i]), FORM);
}

/// Whether key `code` is the focused node's, not the canvas's.
pub fn own(ch: *const view.Chrome, code: u8) bool {
    if (ch.keyed == ui.NO_NODE) return false;
    if (ch.in_list and std.mem.indexOfScalar(u8, &LIST_KEYS, code) != null) return true;
    return std.mem.indexOfScalar(u8, &KEYS, code) != null;
}

/// Whether keys press nodes now: a key showed the focus, and no field or menu has it.
fn live(w: *const Walk) bool {
    return w.f.ctx.focus.visible and w.ch.focus == .none and w.ch.menus_len == 0;
}

fn starts(name: []const u8, with: []const []const u8) bool {
    for (with) |x| if (std.mem.startsWith(u8, name, x)) return true;
    return false;
}

/// Whether a key may press node `name`.
fn takes(name: []const u8) bool {
    if (clickOnly(name)) return false;
    return starts(name, &CHAT) or starts(name, &TABBED);
}

/// Whether only a click runs node `name`. Of the nodes that give a yes to an ask, a key takes the
/// plain Allow of one ask (`<number>`) and no other: what allows more than once, whatever it is
/// called.
pub fn clickOnly(name: []const u8) bool {
    const ask = std.mem.cutPrefix(u8, name, ALLOW) orelse return false;
    for (ask) |c| if (!std.ascii.isDigit(c)) return true;
    return ask.len == 0;
}

/// The ring around the node that has the keyboard, over the page, where its scroll panes show it.
pub fn ring(w: *Walk) void {
    if (w.ch.keyed == ui.NO_NODE) return;
    const t = w.m.t;
    var r = w.f.lastRect(view.idOf(t, w.ch.keyed));
    r = .{ .x0 = r.x0 - 1, .y0 = r.y0 - 1, .x1 = r.x1 + 1, .y1 = r.y1 + 1 };
    var i = t.nodes.items(.parent)[w.ch.keyed];
    while (i != ui.NO_NODE) : (i = t.nodes.items(.parent)[i]) { // bounded: a parent is before it
        if (t.nodes.items(.kind)[i] != .scroll) continue;
        const pane = w.f.lastRect(view.idOf(t, i));
        r.y0 = @max(r.y0, pane.y0);
        r.y1 = @min(r.y1, pane.y1);
    }
    if (r.x1 - r.x0 <= 2 or r.y1 - r.y0 <= 2) return;
    const sym = w.m.s.find("chat-focus");
    const row = if (sym) |s| w.m.t.styles.row(s) else ui.NO_STYLE;
    const p = @import("look.zig").Props.ofClass(w.m.t, row, .panel);
    _ = w.f.leaf(.none, .{
        .float = true,
        .offset = .{ r.x0, r.y0 },
        .size = .{ .px(r.x1 - r.x0), .px(r.y1 - r.y0) },
        .border = 2,
        .border_color = p.color(.@"border-color"),
        .radius = 4,
    });
    assert(r.x1 > r.x0);
}

test "a key presses a page's nodes, never those that turn Dangerously Allow on or trust" {
    const t = std.testing;
    const pressed_ = [_][]const u8{
        "agent.r3",       "core.agent.allow.7",    "core.agent.accept.0", "props.form.ok",
        "explorer.lib.0", "dialog.settings.val.3", "core.store.disable",
    };
    for (pressed_) |n| {
        try t.expect(takes(n) and !clickOnly(n));
    }
    const never = ALLOW ++ "dangerous|" ++ ALLOW ++ "everything|" ++ ALLOW ++ "|" ++
        ALLOW ++ "7a0123456789abcdef|" ++ ALLOW ++ "7w|" ++ ALLOW ++ "7a|" ++
        "core.trust|core.grants.ok|menu.file|";
    var names = std.mem.splitScalar(u8, never, '|');
    while (names.next()) |n| {
        try t.expect(!takes(n));
    }
}
