//! Keyboard focus on the rows, cards, buttons and dropdowns of the chat, and on the properties
//! form's buttons, check boxes and dropdowns: Tab moves it (the toolkit's), a ring shows where it
//! is, Enter or Space presses what has it. A press is the person's key event on a node drawn this
//! frame, and leaves as the click on it does. What allows more than one ask (Dangerously Allow,
//! Always in this chat) takes a click only, in a dropdown's list too (`takes`).

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const ui = @import("../../entity/ui/ui.zig");
const view = @import("ui.zig");

const NodeIx = ui.NodeIx;
const Walk = view.Walk;

/// USB HID codes of Enter and Space.
const KEYS = [_]u8{ 0x28, 0x2c };
/// The nodes that answer an ask yes.
const ALLOW = "core.agent.allow.";
/// The properties form's nodes (`presenter/editor/props_form.zig`).
const FORM = "props.form.";

/// Whether a key of this frame presses node `i`, whose response is `r`.
pub fn pressed(w: *Walk, i: NodeIx, r: lcgf.types.Response) bool {
    if (!r.focused or !live(w)) return false;
    const name = w.m.s.get(w.m.t.nodes.items(.id)[i]);
    if (!takes(name)) return false;
    w.ch.keyed = i;
    for (w.f.in.events) |e| {
        if (e.kind != .press or @as(u8, @bitCast(e.mods)) != 0) continue;
        if (std.mem.indexOfScalar(u8, &KEYS, e.code) != null) return true;
    }
    return false;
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

/// Whether key `code` is the focused chat node's, not the canvas's.
pub fn own(ch: *const view.Chrome, code: u8) bool {
    return ch.keyed != ui.NO_NODE and std.mem.indexOfScalar(u8, &KEYS, code) != null;
}

/// Whether keys press nodes now: the keyboard moved focus, and no field, dialog or menu has it.
fn live(w: *const Walk) bool {
    if (!w.f.ctx.focus.visible or w.ch.focus != .none) return false;
    return w.m.dialog == ui.NO_NODE and w.ch.menus_len == 0;
}

/// Whether a key may press node `name`.
fn takes(name: []const u8) bool {
    if (clickOnly(name)) return false;
    for ([_][]const u8{ "agent.", "core.agent.", FORM }) |x| {
        if (std.mem.startsWith(u8, name, x)) return true;
    }
    return false;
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

test "a key presses the chat's nodes, never those that turn Dangerously Allow on" {
    const t = std.testing;
    const pressed_ = [_][]const u8{
        "agent.r3", "core.agent.allow.7", "core.agent.accept.0", "props.form.ok",
    };
    for (pressed_) |n| {
        try t.expect(takes(n) and !clickOnly(n));
    }
    const never = ALLOW ++ "dangerous|" ++ ALLOW ++ "everything|" ++ ALLOW ++ "|" ++
        ALLOW ++ "7a0123456789abcdef|" ++ ALLOW ++ "7w|" ++ ALLOW ++ "7a|" ++
        "core.trust|menu.file|";
    var names = std.mem.splitScalar(u8, never, '|');
    while (names.next()) |n| {
        try t.expect(!takes(n));
    }
}
