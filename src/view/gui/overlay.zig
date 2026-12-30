//! The UI's overlays, built after the page at the root so they paint above it: the open dialog
//! (LCGF `dialog.beginFace`: backdrop, focus trap, Escape) and the open popup chain (a menubar
//! title's or a dropdown's items, then cascades), then the tooltip of the row the pointer rests on.
//! LCGF's `menu` and `menubar` fix their items when compiling, so popups are floats of `row.zig`
//! rows; the tooltip times itself with LCGF's `widgets_tooltip` (0.5 s) and draws in the popup's
//! look.
//!
//! The rules: the popup frame uses the `menu` kind's style; a cascade opens on hover;
//! clicking an item runs its command and closes every popup; a press outside or Escape closes them;
//! hovering another menubar title while a menu is open switches to it. F10 opens the menubar's
//! first menu. The keyboard walks the deepest popup (APG menu): Up and Down move the highlight over
//! its enabled items, Right opens a cascade (or the next menubar menu), Left closes one (or opens
//! the previous menubar menu), Enter runs the highlighted item; the rows of a dialog's list and of
//! a context menu are walked the same way. A dialog is centred unless shown at a point; a backdrop
//! click closes only a light or placed one. A page (a dialog that grows) has no backdrop: what is
//! beside it takes its clicks.

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const ui = @import("../../entity/ui/ui.zig");
const icon = @import("../../presenter/ui/icon.zig");
const cut = @import("cut.zig");
const keyed = @import("keyed.zig");
const look = @import("look.zig");
const row_mod = @import("row.zig");
const scroll = @import("scroll.zig");
const view = @import("ui.zig");

const Frame = lcgf.frame.Frame;
const Id = lcgf.types.Id;
const NodeIx = ui.NodeIx;
const Props = look.Props;
const dialog_w = lcgf.widgets_dialog;
const popover = lcgf.widgets_popover;
const tooltip_w = lcgf.widgets_tooltip;

/// Popups open at once: the menu and its cascades.
pub const MENU_DEPTH = 4;
/// LCGF name of the one open dialog (one at a time, router `dialog.open`).
const DIALOG = "sfy.dialog";
const SCRIM: Id = .from("sfy.popup.scrim");

/// Draws dialog `d`'s node with its subtree as the modal over the page.
pub fn dialog(w: *view.Walk, d: NodeIx) void {
    const t = w.m.t;
    assert(t.nodes.items(.kind)[d] == .dialog);
    const vp = w.f.in.viewport;
    const p = Props.of(t, d);
    var face = look.frame(p);
    face.max = .{ vp[0] * 0.96, vp[1] * 0.9 };
    face.min[0] = @min(p.px(.@"min-width"), vp[0] * 0.96);
    face.clip = true;
    // One of a size of its own keeps it whatever its rows say, as far as the window has room.
    if (p.px(.width) > 0) face.size[0] = .px(@min(p.px(.width), vp[0] * 0.96));
    if (p.px(.height) > 0) face.size[1] = .px(@min(p.px(.height), face.max[1]));
    if (p.get(.grow) != 0) cover(w, &face);
    if (w.m.dialog_at) |at| {
        // At the pointer, moved up and left by what last frame's panel stuck out of the
        // window (a context menu opened near the bottom or right edge). Its first frame lays it
        // out off screen to learn its size.
        const r = w.f.lastRect(popover.partId(.from(DIALOG), .panel));
        const size: [2]f32 = .{ r.x1 - r.x0, r.y1 - r.y0 };
        face.float = true;
        face.offset = .{
            @max(0, @min(at[0], vp[0] - size[0])),
            @max(0, @min(at[1], vp[1] - size[1])),
        };
        if (size[0] <= 0) {
            face.offset = .{ -OFF_SCREEN, -OFF_SCREEN };
            w.f.ctx.waker.post();
        }
    }
    // The dialog class's own `active-bg` only; the `*` row's hover colour is no scrim.
    const own = t.styles.lookup(t.nodes.items(.class)[d], .@"active-bg");
    const scrim: lcgf.types.Color = if (own) |v| .hex(v) else .transparent;
    const id = w.m.s.get(t.nodes.items(.id)[d]);
    const right = std.mem.eql(u8, id, "dialog.chat_activity");
    const drawer = right or std.mem.eql(u8, id, "dialog.chats");
    if (drawer) placeDrawer(w, &face, p, scrim, right);
    if (p.get(.grow) != 0) return page(w, d, face);
    const th: lcgf.widgets_base.Theme = .{};
    var open = true;
    const backdrop = if (drawer) lcgf.types.Color.transparent else scrim;
    // The keys of a popup above it are the popup's, its Escape too.
    const in = w.f.in;
    var quiet = in.*;
    quiet.events = &.{};
    quiet.text = "";
    const list_open = w.ch.menus_len > 0;
    if (list_open) w.f.in = &quiet;
    defer w.f.in = in;
    const goes_on = dialog_w.beginFace(w.f, &th, .from(DIALOG), &open, face, backdrop);
    if (!goes_on) return w.out.push(.close_dialog);
    const back = w.f.ctx.inter.response(popover.partId(.from(DIALOG), .backdrop));
    if (back.clicked and (w.m.light or w.m.dialog_at != null)) w.out.push(.close_dialog);
    if (!list_open) walkList(w, d); // else the highlight is the popup's
    const typing = w.ch.focus != .none; // Enter is the field's then
    view.walkChildren(w, d);
    const at = if (w.ch.hl != ui.NO_NODE) w.ch.hl else defaultOf(w, d);
    if (!typing and !list_open and popover.keyPressed(w.f.in, popover.keys.enter)) if (at) |b| {
        w.out.push(.{ .command = .{ .node = b } });
    };
    dialog_w.end(w.f);
    assert(w.depth == 0);
}

/// Px a row of kind `kind` has in container `i` when that is a dialog as wide as its words and the
/// row a label: it is not cut to the width its last words made the dialog. Null for any other.
pub fn room(w: *const view.Walk, i: NodeIx, kind: ui.Kind) ?f32 {
    const t = w.m.t;
    if (kind != .label or t.nodes.items(.kind)[i] != .dialog) return null;
    const p = Props.of(t, i);
    if (p.px(.width) != 0 or p.get(.grow) != 0) return null;
    return w.f.in.viewport[0] * 0.9;
}

/// Dialog `d` as a page, laid out by `face`: the menus, the toolbar and the icon bar beside it
/// stay live (`dispatch.zig` closes the page when one of their commands runs).
fn page(w: *view.Walk, d: NodeIx, face: lcgf.types.Style) void {
    if (w.ch.menus_len == 0 and popover.keyPressed(w.f.in, popover.keys.escape)) {
        return w.out.push(.close_dialog);
    }
    const n = w.f.open(popover.partId(.from(DIALOG), .panel), face);
    _ = w.f.interact(n, popover.overlay_sense);
    w.f.tree().c.role[n.ix()] = @backingInt(dialog_w.role);
    w.f.focusScope(n, lcgf.focus.Scopes.trap);
    view.walkChildren(w, d);
    w.f.close();
    assert(w.depth == 0);
}

/// The rows of dialog `d` that Up and Down walk: its `<id>.list`, or its own (a context menu).
fn listOf(w: *const view.Walk, d: NodeIx) NodeIx {
    var buf: [64]u8 = undefined;
    const id = w.m.s.get(w.m.t.nodes.items(.id)[d]);
    const name = std.fmt.bufPrint(&buf, "{s}.list", .{id}) catch return d;
    return w.m.t.nodes.find(w.m.s.find(name) orelse return d) orelse d;
}

/// Moves the highlight of dialog `d` (`Chrome.hl`) over its rows. A list that scrolls under a field
/// to type in always has one, at first the first row, which is what Enter in the field takes.
fn walkList(w: *view.Walk, d: NodeIx) void {
    const t = w.m.t;
    const ch = w.ch;
    const list = listOf(w, d);
    if (ch.hl != ui.NO_NODE and t.nodes.items(.parent)[ch.hl] != list) ch.hl = ui.NO_NODE;
    const down = popover.keyCount(w.f.in, popover.keys.down, .{}, false);
    const up = popover.keyCount(w.f.in, popover.keys.up, .{}, false);
    const filtered = t.nodes.items(.kind)[list] == .scroll;
    if (filtered and ch.hl == ui.NO_NODE) {
        ch.hl = step(t, w.m.s, list, ui.NO_NODE, true);
        if (ch.hl != ui.NO_NODE) scroll.show(w, list, ch.hl);
    }
    for (0..down) |_| ch.hl = step(t, w.m.s, list, ch.hl, true);
    for (0..up) |_| ch.hl = step(t, w.m.s, list, ch.hl, false);
    if (filtered and down + up > 0 and ch.hl != ui.NO_NODE) scroll.show(w, list, ch.hl);
    assert(ch.hl == ui.NO_NODE or t.nodes.items(.parent)[ch.hl] == list);
}

/// Whether Enter in the dialog's field takes the row the person walked to, not the field's own
/// first match.
pub fn walked(w: *const view.Walk) bool {
    const hl = w.ch.hl;
    if (w.m.dialog == ui.NO_NODE or hl == ui.NO_NODE) return false;
    const list = w.m.t.nodes.items(.parent)[hl];
    return hl != step(w.m.t, w.m.s, list, ui.NO_NODE, true);
}

/// The button of dialog `d` that Enter presses: the first of class `dialog-default`, while no
/// other has the keyboard.
fn defaultOf(w: *const view.Walk, d: NodeIx) ?NodeIx {
    if (w.ch.keyed != ui.NO_NODE) return null;
    const t = w.m.t;
    const class = t.styles.row(w.m.s.find("dialog-default") orelse return null);
    for (d + 1..t.nodes.items(.end)[d]) |i| {
        const button = t.nodes.items(.kind)[i] == .button and t.nodes.items(.class)[i] == class;
        if (button and !w.flag(@intCast(i), .disabled)) return @intCast(i);
    }
    return null;
}

/// Anchors either drawer to its edge of the live dock, including after a resize.
fn placeDrawer(
    w: *view.Walk,
    face: *lcgf.types.Style,
    p: Props,
    dim: lcgf.types.Color,
    right: bool,
) void {
    const sym = w.m.s.find("agent.pane") orelse return;
    const i = w.m.t.nodes.find(sym) orelse return;
    const r = w.f.lastRect(view.idOf(w.m.t, i));
    const width = r.x1 - r.x0;
    const height = r.y1 - r.y0;
    if (width <= 0 or height <= 0) return;
    face.float = true;
    const drawer_width = @min(p.px(.width), width);
    face.offset = .{ if (right) r.x1 - drawer_width else r.x0, r.y0 };
    face.min = .{ 0, 0 };
    face.max = .{ width, height };
    face.size = .{ .px(drawer_width), .px(height) };
    _ = w.f.leaf(.none, .{
        .float = true,
        .offset = .{ r.x0, r.y0 },
        .size = .{ .px(width), .px(height) },
        .fill = dim,
    });
    assert(face.size[0].v <= width);
}

/// The node a growing dialog leaves in view: the icon bar.
const BESIDE = "activity";

/// A dialog whose class grows is a page: it covers the area right of the icon bar, as tall as
/// it (the whole window in a UI without one).
fn cover(w: *const view.Walk, face: *lcgf.types.Style) void {
    const r = pageRect(w);
    face.float = true;
    face.offset = .{ r.x0, r.y0 };
    face.size = .{ .px(r.x1 - r.x0), .px(r.y1 - r.y0) };
    face.min = .{ 0, 0 };
    face.max = .{ w.f.in.viewport[0], w.f.in.viewport[1] };
}

/// Where a page is.
pub fn pageRect(w: *const view.Walk) lcgf.types.Rect {
    const vp = w.f.in.viewport;
    var at: lcgf.types.Rect = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = vp[1] };
    if (w.m.s.find(BESIDE)) |sym| if (w.m.t.nodes.find(sym)) |i| {
        const r = w.f.lastRect(view.idOf(w.m.t, i));
        if (r.y1 > r.y0) at = r;
    };
    assert(at.y1 >= at.y0);
    return .{ .x0 = at.x1, .y0 = at.y0, .x1 = @max(vp[0], at.x1), .y1 = at.y1 };
}

/// Draws the open popup chain over a transparent scrim; a press on the scrim or Escape
/// closes every popup.
pub fn popups(w: *view.Walk) void {
    const ch = w.ch;
    const bar_key = popover.keyPressed(w.f.in, popover.keys.f10);
    if (ch.menus_len == 0) {
        if (bar_key and w.m.dialog_at == null) openBar(w);
        return;
    }
    assert(ch.menus_len <= MENU_DEPTH);
    const pressed_out = w.f.ctx.inter.response(SCRIM).pressed;
    const before = ch.menus[0];
    const title = titleUnder(w);
    // A press outside closes; on the open menu's own title too (the title toggles).
    const toggled = pressed_out and title != null and title.? == before;
    const escape = bar_key or popover.keyPressed(w.f.in, popover.keys.escape);
    if (escape or (pressed_out and title == null) or toggled) {
        ch.menus_len = 0;
        return;
    }
    if (title) |c| if (c != before) {
        ch.menus[0] = c;
        ch.menus_len = 1;
    };
    if (keyboard(w)) return;
    aim(w);
    const vp = w.f.in.viewport;
    const s = w.f.open(SCRIM, popover.scrimStyle(vp));
    _ = w.f.interact(s, popover.overlay_sense);
    var k: u8 = 0;
    while (k < ch.menus_len) : (k += 1) panel(w, k);
    w.f.close();
}

/// Opens the first menu of the menubar with its first item highlighted, for the keyboard.
fn openBar(w: *view.Walk) void {
    const t = w.m.t;
    const kinds = t.nodes.items(.kind);
    const bar = std.mem.indexOfScalar(ui.Kind, kinds, .menubar) orelse return;
    const first = std.mem.indexOfScalarPos(ui.Kind, kinds, bar + 1, .menu) orelse return;
    if (first >= t.nodes.items(.end)[bar]) return;
    w.ch.menus[0] = @intCast(first);
    w.ch.menus_len = 1;
    w.ch.hl = step(t, w.m.s, @intCast(first), ui.NO_NODE, true);
    w.f.ctx.waker.post();
}

/// Seconds a cascade stays while the pointer rests on another row on its way to it.
const AIM_S = 0.4;

/// Keeps the open cascade while the pointer goes to it: the straight way there may lead over rows
/// that open another one, or none.
fn aim(w: *view.Walk) void {
    const ch = w.ch;
    const from = ch.aim_from;
    const to = w.f.in.pointer;
    ch.aim_from = to;
    if (std.meta.eql(from, to)) return;
    ch.aim_until = 0;
    if (ch.menus_len < 2) return;
    const r = w.f.lastRect(panelId(w.m.t, ch.menus[ch.menus_len - 1]));
    if (!aimed(from, to, r)) return;
    ch.aim_until = w.f.in.time + AIM_S;
    _ = lcgf.scheduler.timer(w.f, .from("sfy.popup.aim"), AIM_S, .once);
}

/// Whether the pointer's way from `from` to `to`, carried on, meets the near side of `r`.
fn aimed(from: [2]f32, to: [2]f32, r: lcgf.types.Rect) bool {
    const dx = to[0] - from[0];
    if (r.x1 <= r.x0 or dx == 0) return false;
    const near = if (dx > 0) r.x0 else r.x1;
    const left = (near - to[0]) / dx; // how many times that way is left
    const y = to[1] + (to[1] - from[1]) * left;
    return left >= 0 and y >= r.y0 and y < r.y1;
}

test "a pointer on its way to a cascade is told from one that walks the rows" {
    const t = std.testing;
    const r: lcgf.types.Rect = .{ .x0 = 300, .y0 = 100, .x1 = 500, .y1 = 200 };
    try t.expect(aimed(.{ 200, 220 }, .{ 220, 205 }, r)); // up to it, from a row below it
    try t.expect(!aimed(.{ 200, 220 }, .{ 200, 205 }, r)); // up the rows
    try t.expect(!aimed(.{ 200, 220 }, .{ 220, 230 }, r)); // past it
    try t.expect(!aimed(.{ 220, 150 }, .{ 200, 150 }, r)); // away from it
    try t.expect(aimed(.{ 600, 150 }, .{ 580, 150 }, r)); // one opened to the left
}

/// The menubar title under the pointer, when the open popup is a menubar menu.
fn titleUnder(w: *const view.Walk) ?NodeIx {
    const t = w.m.t;
    const bar = t.nodes.items(.parent)[w.ch.menus[0]];
    if (bar == ui.NO_NODE or t.nodes.items(.kind)[bar] != .menubar) return null;
    const at = w.f.in.pointer;
    var c: NodeIx = bar + 1;
    while (c < t.nodes.items(.end)[bar]) : (c = t.nodes.next(c)) {
        if (t.nodes.items(.kind)[c] != .menu) continue;
        const r = w.f.lastRect(view.idOf(t, c));
        if (at[0] >= r.x0 and at[0] < r.x1 and at[1] >= r.y0 and at[1] < r.y1) return c;
    }
    return null;
}

/// The look of a popup or a tooltip of node `i`: the `menu` kind's, and the chat's own for its.
fn popupProps(w: *const view.Walk, i: NodeIx) Props {
    const t = w.m.t;
    const name = w.m.s.get(t.nodes.items(.id)[i]);
    const of_chat = for ([_][]const u8{ "agent.", "core.agent.", "dialog.chat" }) |x| {
        if (std.mem.startsWith(u8, name, x)) break true;
    } else false;
    const sym = if (of_chat) w.m.s.find("chat-popup") else null;
    return Props.ofClass(t, if (sym) |s| t.styles.row(s) else ui.NO_STYLE, .menu);
}

/// The id of popup `m`'s panel, so its last frame's size is known.
pub fn panelId(t: *const ui.UiTables, m: NodeIx) Id {
    return view.idOf(t, m).with(0xD0);
}

/// Popup `k` of the chain: below its title (or dropdown), kept inside the window as a tooltip is
/// (`tipOffset`: above the dropdown when it would run off the bottom), or beside the popup its
/// cascade row is in (`cascadeOffset`). One taller than its room is cut to it and scrolls (`turn`).
/// Its first frame lays it out off screen to learn its size and asks for the next.
fn panel(w: *view.Walk, k: u8) void {
    const t = w.m.t;
    assert(k < w.ch.menus_len);
    const m = w.ch.menus[k];
    const anchor = w.f.lastRect(view.idOf(t, m));
    const p = popupProps(w, m);
    var s = look.frame(p);
    s.dir = .y;
    s.float = true;
    const id = panelId(t, m);
    const was = w.f.lastRect(id);
    const vp = w.f.in.viewport;
    s.clip = true;
    s.max[1] = if (k == 0) @max(vp[1] - anchor.y1, anchor.y0) else vp[1];
    var limit: f32 = 0;
    if (was.x1 > was.x0) {
        limit = turn(w, k, was);
        if (limit >= 1) s.pad[2] = @max(s.pad[2], scroll.BAR_PX); // no key is under the bar
        const size: [2]f32 = .{ was.x1 - was.x0, was.y1 - was.y0 };
        s.offset = if (k == 0)
            tipOffset(.{ anchor.x0, anchor.y1 }, anchor, size, vp, 0)
        else
            cascadeOffset(w.f.lastRect(panelId(t, w.ch.menus[k - 1])), anchor, size, vp);
    } else {
        w.ch.menus_off[k] = 0;
        s.offset = .{ -OFF_SCREEN, -OFF_SCREEN };
        _ = lcgf.scheduler.timer(w.f, .from("sfy.popup.fit"), 0.001, .once);
    }
    s.scroll[1] = w.ch.menus_off[k];
    s.min[0] = p.px(.@"min-width");
    // A dropdown's popup is as wide as the dropdown (a select's list).
    if (t.nodes.items(.kind)[m] == .dropdown) s.min[0] = @max(s.min[0], anchor.x1 - anchor.x0);
    _ = w.f.open(id, s);
    var c: NodeIx = m + 1;
    // A clicked row closes the chain (`menus_len` 0) and a hovered one may shorten it: the
    // rest of this popup is not drawn once the chain no longer reaches it.
    while (c < t.nodes.items(.end)[m] and k < w.ch.menus_len) : (c = t.nodes.next(c)) item(w, k, c);
    // It says that there is more, and how much.
    const off = s.scroll[1];
    if (limit >= 1) _ = w.f.leaf(.none, scroll.thumb(p, @min(off, limit), limit, was, off));
    w.f.close();
}

/// Popup `k`'s scroll offset, from last frame's rects (`was`: its panel's): the wheel over it moves
/// it, a highlight the keyboard moved is brought into sight, and it ends at its last row. Returns
/// what it can be scrolled by.
fn turn(w: *view.Walk, k: u8, was: lcgf.types.Rect) f32 {
    const t = w.m.t;
    const m = w.ch.menus[k];
    const in = w.f.in;
    const off = &w.ch.menus_off[k];
    assert(was.x1 > was.x0);
    const end = t.nodes.items(.end)[m];
    if (end == m + 1) return 0; // no rows
    var last = m + 1;
    while (t.nodes.next(last) < end) last = t.nodes.next(last);
    const first = w.f.lastRect(view.idOf(t, m + 1));
    const pad = first.y0 + off.* - was.y0; // as much below the last row as above the first
    const limit = @max(w.f.lastRect(view.idOf(t, last)).y1 + off.* + pad - was.y1, 0);
    const over = in.pointer[0] >= was.x0 and in.pointer[0] < was.x1 and
        in.pointer[1] >= was.y0 and in.pointer[1] < was.y1;
    if (over) off.* -= in.wheel[1] * scroll.WHEEL_PX + in.scroll[1];
    const moved = popover.keyPressed(in, popover.keys.down) or
        popover.keyPressed(in, popover.keys.up);
    const hl = w.ch.hl;
    if (moved and hl != ui.NO_NODE and t.nodes.items(.parent)[hl] == m) {
        const r = w.f.lastRect(view.idOf(t, hl));
        if (r.y0 < was.y0 + pad) off.* -= was.y0 + pad - r.y0;
        if (r.y1 > was.y1 - pad) off.* += r.y1 + pad - was.y1;
    }
    off.* = std.math.clamp(off.*, 0, limit);
    return limit;
}

/// One row of popup `k`: an item, a cascade, a separator, or any other row.
fn item(w: *view.Walk, k: u8, c: NodeIx) void {
    const t = w.m.t;
    const kind = t.nodes.items(.kind)[c];
    assert(k < w.ch.menus_len);
    assert(c > w.ch.menus[k]);
    if (kind == .separator) return row_mod.separator(w.f, Props.of(t, c), false);
    const cascade = kind == .menu;
    const p = if (cascade) Props.ofClass(t, t.nodes.items(.class)[c], .item) else Props.of(t, c);
    const open = cascade and w.ch.menus_len > k + 1 and w.ch.menus[k + 1] == c;
    const checked = t.nodes.items(.checked)[c] != .none;
    pointed(w, c);
    const r = row_mod.row(w.f, .{
        .id = view.idOf(t, c),
        .props = p,
        .label = w.m.s.get(t.nodes.items(.label)[c]),
        .accel = w.m.s.get(t.nodes.items(.accel)[c]),
        .check = if (checked) t.nodes.isTrue(w.m.s, c, .checked) else null,
        .tick = if (w.ch.icons) |ic| ic.get(icon.TICK) else null,
        .swatch = view.swatchOf(w, c),
        .disabled = t.nodes.isTrue(w.m.s, c, .disabled),
        .active = open or w.ch.hl == c,
        .unmarked = w.ch.hl != ui.NO_NODE,
        .clickable = true,
        .rests = t.nodes.isTrue(w.m.s, c, .disabled),
        .arrow = if (cascade) .right else .none,
        .arrow_icon = if (w.ch.icons) |ic| ic.get(icon.SHUT) else null,
        .stretch = true,
    });
    // The rows of the deepest popup are nobody's way to another one.
    const passed = r.hovered and !open and w.ch.menus_len > k + 1 and
        w.f.in.time < w.ch.aim_until;
    if (passed and !r.clicked) return;
    if (cascade) {
        if ((r.hovered or r.clicked) and k + 1 < MENU_DEPTH) {
            w.ch.menus[k + 1] = c;
            w.ch.menus_len = k + 2;
        }
        return;
    }
    tipTarget(w, c, r);
    if (r.hovered and w.ch.menus_len > k + 1) w.ch.menus_len = k + 1;
    if (!r.clicked) return;
    if (t.nodes.items(.command)[c] != .none) w.out.push(.{ .command = .{ .node = c } });
    w.ch.menus_len = 0;
}

/// The row of dropdown `m` that is picked now, where the keys start from; none for a menu.
fn picked(w: *const view.Walk, m: NodeIx) NodeIx {
    const t = w.m.t;
    if (t.nodes.items(.kind)[m] != .dropdown) return ui.NO_NODE;
    var c: NodeIx = m + 1;
    while (c < t.nodes.items(.end)[m]) : (c = t.nodes.next(c)) {
        if (t.nodes.isTrue(w.m.s, c, .checked)) return c;
    }
    return ui.NO_NODE;
}

/// Row `c` of a menu, about to be drawn: the pointer that moved onto it takes the mark from the row
/// the keyboard left it on, so one row is lit, the one Enter runs.
pub fn pointed(w: *view.Walk, c: NodeIx) void {
    if (w.flag(c, .disabled) or (w.ch.ptr.moved == 0 and w.ch.hl != ui.NO_NODE)) return;
    if (w.f.ctx.inter.response(view.idOf(w.m.t, c)).hovered) w.ch.hl = c;
}

/// The popups' keys (module doc); true when they closed every popup.
fn keyboard(w: *view.Walk) bool {
    const ch = w.ch;
    const t = w.m.t;
    const in = w.f.in;
    const k = ch.menus_len - 1;
    const m = ch.menus[k];
    assert(ch.menus_len > 0);
    const down = popover.keyPressed(in, popover.keys.down);
    if (down or popover.keyPressed(in, popover.keys.up)) {
        const mine_ = ch.hl != ui.NO_NODE and t.nodes.items(.parent)[ch.hl] == m;
        ch.hl = step(t, w.m.s, m, if (mine_) ch.hl else picked(w, m), down);
    }
    const mine = ch.hl != ui.NO_NODE and t.nodes.items(.parent)[ch.hl] == m;
    const hl = if (mine) ch.hl else ui.NO_NODE;
    const cascade = hl != ui.NO_NODE and t.nodes.items(.kind)[hl] == .menu;
    const enter = popover.keyPressed(in, popover.keys.enter);
    if ((popover.keyPressed(in, popover.keys.right) or enter) and cascade and k + 1 < MENU_DEPTH) {
        ch.menus[k + 1] = hl;
        ch.menus_len += 1;
        ch.hl = step(t, w.m.s, hl, ui.NO_NODE, true);
        return false;
    }
    if (popover.keyPressed(in, popover.keys.left) and k > 0) {
        ch.menus_len -= 1;
        ch.hl = m;
        return false;
    }
    const right = popover.keyPressed(in, popover.keys.right);
    const sideways: i2 = if (right) 1 else if (popover.keyPressed(in, popover.keys.left)) -1 else 0;
    if (sideways != 0 and k == 0) if (beside(t, ch.menus[0], sideways)) |next| {
        ch.menus[0] = next;
        ch.hl = step(t, w.m.s, next, ui.NO_NODE, true);
        return false;
    };
    // What takes a click only is not run by a key: the list stays open.
    const runs = hl != ui.NO_NODE and !keyed.clickOnly(w.m.s.get(t.nodes.items(.id)[hl]));
    if (enter and runs) {
        if (t.nodes.items(.command)[hl] != .none) w.out.push(.{ .command = .{ .node = hl } });
        ch.menus_len = 0;
        ch.hl = ui.NO_NODE;
        return true;
    }
    return false;
}

/// The next (or previous) enabled item of popup or list `m` after `from`, wrapping; `from` outside
/// it starts at its first (or last) item.
fn step(t: *const ui.UiTables, s: *const ui.Strings, m: NodeIx, from: NodeIx, down: bool) NodeIx {
    var first = ui.NO_NODE;
    var last = ui.NO_NODE;
    var before = ui.NO_NODE;
    var after = ui.NO_NODE;
    var met = false;
    var c: NodeIx = m + 1;
    while (c < t.nodes.items(.end)[m]) : (c = t.nodes.next(c)) {
        const kind = t.nodes.items(.kind)[c];
        if ((kind != .item and kind != .menu) or t.nodes.isTrue(s, c, .disabled)) continue;
        if (first == ui.NO_NODE) first = c;
        if (c == from) before = last else if (met and after == ui.NO_NODE) after = c;
        met = met or c == from;
        last = c;
    }
    const next = if (down) after else before;
    if (met and next != ui.NO_NODE) return next;
    return if (down) first else last; // wrapped, or from outside
}

/// The menubar title beside `title` (`dir` -1 left, 1 right), wrapping; null outside a menubar.
fn beside(t: *const ui.UiTables, title: NodeIx, dir: i2) ?NodeIx {
    const bar = t.nodes.items(.parent)[title];
    if (bar == ui.NO_NODE or t.nodes.items(.kind)[bar] != .menubar) return null;
    var menus: [64]NodeIx = undefined;
    var n: usize = 0;
    var at: usize = 0;
    var c: NodeIx = bar + 1;
    while (c < t.nodes.items(.end)[bar] and n < menus.len) : (c = t.nodes.next(c)) {
        if (t.nodes.items(.kind)[c] != .menu) continue;
        if (c == title) at = n;
        menus[n] = c;
        n += 1;
    }
    assert(n > 0);
    return menus[if (dir > 0) (at + 1) % n else (at + n - 1) % n];
}

/// Where the tooltip of row `i` at `at` starts when it is a row of a list: beside its pane, for
/// under it are the other rows. Null for another node, and with no room of `need` px there.
fn besideList(w: *const view.Walk, i: NodeIx, at: lcgf.types.Rect, need: f32) ?f32 {
    const t = w.m.t;
    var pane = t.nodes.items(.parent)[i];
    while (pane != ui.NO_NODE and t.nodes.items(.kind)[pane] != .scroll) {
        pane = t.nodes.items(.parent)[pane];
    }
    if (pane == ui.NO_NODE) return null;
    const r = w.f.lastRect(view.idOf(t, pane));
    if (at.x1 - at.x0 < (r.x1 - r.x0) / 2) return null; // a button in a row
    if (r.x1 + need <= w.f.in.viewport[0]) return r.x1 + TIP_GAP;
    return if (r.x0 >= need) r.x0 - need else null;
}

/// Px between a row and its tooltip.
const TIP_GAP = 4;

/// Where an unmeasured tooltip is laid out, its first frame: far off the window's top left.
const OFF_SCREEN: f32 = 1 << 15;

/// The id of row `i`'s tooltip bubble, so its last frame's size is known.
pub fn tipId(t: *const ui.UiTables, i: NodeIx) Id {
    return view.idOf(t, i).with(0x71);
}

/// Where a bubble of `size` goes, from `below` (under the row `at`): flipped to end at the
/// row's right edge, or to sit above the row, when it would leave the window `vp`; then
/// clamped into it (a bubble larger than the window keeps its top left in view).
fn tipOffset(below: [2]f32, at: lcgf.types.Rect, size: [2]f32, vp: [2]f32, gap: f32) [2]f32 {
    assert(size[0] >= 0);
    assert(size[1] >= 0);
    var o = below;
    if (o[0] + size[0] > vp[0]) o[0] = at.x1 - size[0];
    if (o[1] + size[1] > vp[1]) o[1] = at.y0 - gap - size[1];
    return .{
        std.math.clamp(o[0], 0, @max(0, vp[0] - size[0])),
        std.math.clamp(o[1], 0, @max(0, vp[1] - size[1])),
    };
}

/// Where a cascade of `size` goes: at the right of the popup `of` it opens from, its first row
/// level with the row `at`, or at the left where the window `vp` has no room at the right. With
/// room at neither it keeps to the side that has more, over as little of `of` as it can.
fn cascadeOffset(of: lcgf.types.Rect, at: lcgf.types.Rect, size: [2]f32, vp: [2]f32) [2]f32 {
    assert(size[0] >= 0);
    assert(size[1] >= 0);
    const right = of.x1 + size[0] <= vp[0] or vp[0] - of.x1 >= of.x0;
    const x = if (right) of.x1 else of.x0 - size[0];
    const pad = at.x0 - of.x0; // a popup's rows are as far from its top as from its side
    return .{
        std.math.clamp(x, 0, @max(0, vp[0] - size[0])),
        std.math.clamp(at.y0 - pad, 0, @max(0, vp[1] - size[1])),
    };
}

test "cascadeOffset: beside its popup, at the side with room, never over it while it fits" {
    const t = std.testing;
    const vp: [2]f32 = .{ 800, 600 };
    const size: [2]f32 = .{ 200, 150 };
    const row: lcgf.types.Rect = .{ .x0 = 104, .y0 = 300, .x1 = 296, .y1 = 324 };
    const of: lcgf.types.Rect = .{ .x0 = 100, .y0 = 200, .x1 = 300, .y1 = 400 };
    try t.expectEqual([2]f32{ 300, 296 }, cascadeOffset(of, row, size, vp));
    // At the window's right edge: to the left. At its bottom: up as far as it takes.
    const edge: lcgf.types.Rect = .{ .x0 = 590, .y0 = 400, .x1 = 790, .y1 = 598 };
    const last: lcgf.types.Rect = .{ .x0 = 594, .y0 = 570, .x1 = 786, .y1 = 594 };
    try t.expectEqual([2]f32{ 390, 450 }, cascadeOffset(edge, last, size, vp));
    // Room at neither side: over a part of it.
    const tight: lcgf.types.Rect = .{ .x0 = 150, .y0 = 0, .x1 = 290, .y1 = 90 };
    const o = cascadeOffset(tight, last, size, .{ 380, 600 });
    try t.expectEqual(@as(f32, 0), o[0]);
}

test "tipOffset: below the row, flipped left and up at the window's edges, never outside" {
    const vp: [2]f32 = .{ 800, 600 };
    // Room below and right: unchanged.
    const mid: lcgf.types.Rect = .{ .x0 = 100, .y0 = 100, .x1 = 120, .y1 = 120 };
    const free = tipOffset(.{ 100, 124 }, mid, .{ 80, 20 }, vp, 4);
    try std.testing.expectEqual([2]f32{ 100, 124 }, free);
    // At the bottom right corner: ends at the row's right edge, above the row.
    const corner: lcgf.types.Rect = .{ .x0 = 770, .y0 = 570, .x1 = 790, .y1 = 590 };
    const o = tipOffset(.{ 770, 594 }, corner, .{ 120, 24 }, vp, 4);
    try std.testing.expectEqual([2]f32{ 670, 542 }, o);
    try std.testing.expect(o[0] + 120 <= vp[0] and o[1] + 24 <= vp[1]);
    // Wider than the window: pinned to its left edge.
    const wide = tipOffset(.{ 700, 10 }, corner, .{ 900, 20 }, vp, 4);
    try std.testing.expectEqual(@as(f32, 0), wide[0]);
}

/// What the tooltip of node `i` says, in `buf`: its own words. An icon that stands alone has its
/// name for them, or before the reason it is off, and the key of its command after. Empty: none.
fn tipText(w: *const view.Walk, i: NodeIx, buf: *[TIP_MAX]u8) []const u8 {
    const t = w.m.t;
    const own = w.str(i, .tooltip);
    const button = t.nodes.items(.kind)[i] == .button;
    const alone = button and t.nodes.items(.icon)[i] != .none and
        Props.of(t, i).px(.gap) == 0;
    const off = w.flag(i, .disabled);
    const key = if (alone and !off) w.str(i, .accel) else "";
    var out: std.Io.Writer = .fixed(buf);
    const named = alone and (own.len == 0 or off);
    if (named) out.writeAll(w.str(i, .label)) catch return own;
    if (named and own.len > 0) out.writeAll(": ") catch return own;
    out.writeAll(own) catch return own;
    if (out.end > 0 and key.len > 0) out.print(" ({s})", .{key}) catch return own;
    return out.buffered();
}

/// Bytes of a tooltip with its key; a longer one is shown without.
const TIP_MAX = 512;

/// Row `i` answered `r`: while the pointer rests on it, its tooltip (if it has one) is timed.
pub fn tipTarget(w: *view.Walk, i: NodeIx, r: lcgf.types.Response) void {
    if (!r.hovered) return;
    var buf: [TIP_MAX]u8 = undefined;
    if (tipText(w, i, &buf).len > 0) rest(w, i, r);
}

/// The pointer is on a link of text node `i`: its address, which the text does not say, is timed as
/// a tooltip under it.
pub fn tipLink(w: *view.Walk, i: NodeIx, address: []const u8) void {
    assert(address.len > 0);
    const r = w.f.ctx.inter.response(view.idOf(w.m.t, i));
    if (!r.hovered) return;
    w.ch.tip_link = address;
    rest(w, i, r);
}

fn rest(w: *view.Walk, i: NodeIx, r: lcgf.types.Response) void {
    if (!r.hovered) return;
    if (w.ch.tip_node != i) {
        w.ch.tip_node = i;
        w.ch.tip = .{};
    }
    // Pressed, it did what the tooltip told of: gone until the pointer comes back.
    if (r.pressed or r.clicked) w.ch.tip.dismissed = true;
    tooltip_w.update(w.f, &w.ch.tip, r);
    w.ch.tip_seen = true;
    if (!w.ch.tip.shown and !w.ch.tip.dismissed) {
        const left = @max(tooltip_w.delay - w.ch.tip.rested, 0.01);
        _ = lcgf.scheduler.timer(w.f, .from("sfy.tip"), left, .once);
    }
}

/// The tooltip bubble of the row the pointer rests on, once its time is up: below the row,
/// in the popup's look, kept inside the window (`tipOffset`). Its first frame lays it out off
/// screen to learn its size and asks for the next. A frame where no row reported the pointer
/// forgets the timer.
pub fn tooltip(w: *view.Walk) void {
    const ch = w.ch;
    defer ch.tip_seen = false;
    defer ch.tip_link = "";
    if (!ch.tip_seen) {
        ch.tip_node = ui.NO_NODE;
        ch.tip = .{};
        return;
    }
    if (!ch.tip.shown) return;
    const t = w.m.t;
    const i = ch.tip_node;
    assert(i < t.nodes.len());
    const p = popupProps(w, i);
    const th: lcgf.widgets_base.Theme = .{ .gap = TIP_GAP };
    var face = look.frame(p);
    face.dir = .x;
    face.pad = .{ 8, 4, 8, 4 }; // the popup's own is for rows, which have theirs
    var at = w.f.lastRect(view.idOf(t, i));
    if (ch.tip_link.len > 0) { // the line it is in, not the whole text
        const v = w.f.in.pointer;
        at = .{ .x0 = v[0], .y0 = v[1] - 8, .x1 = v[0] + 1, .y1 = v[1] + 12 };
    }
    const id = tipId(t, i);
    const was = w.f.lastRect(id);
    var placed = tooltip_w.bubbleStyle(&th, at);
    // Beside a button of the window's own left bar: under it are the other buttons.
    const bar = if (w.m.s.find(BESIDE)) |sym| t.nodes.find(sym) else null;
    if (bar) |b| if (i > b and i < t.nodes.items(.end)[b]) {
        placed.offset = .{ at.x1 + th.gap, at.y0 };
    };
    if (was.x1 > was.x0) {
        const size: [2]f32 = .{ was.x1 - was.x0, was.y1 - was.y0 };
        if (besideList(w, i, at, size[0] + th.gap)) |x| placed.offset = .{ x, at.y0 };
        placed.offset = tipOffset(placed.offset, at, size, w.f.in.viewport, th.gap);
    } else {
        placed.offset = .{ -OFF_SCREEN, -OFF_SCREEN };
        _ = lcgf.scheduler.timer(w.f, .from("sfy.tip.fit"), 0.001, .once);
    }
    const b = w.f.open(id, popover.anchored(face, placed));
    w.f.tree().c.role[b.ix()] = @backingInt(tooltip_w.role);
    var buf: [TIP_MAX]u8 = undefined;
    const words = if (ch.tip_link.len > 0) ch.tip_link else tipText(w, i, &buf);
    var ts = look.text(p, p.color(.fg));
    const wide = @min(TIP_WIDE, w.f.in.viewport[0] - 32);
    if (cut.extent(words, .{ .px = ts.px }) > wide) {
        ts.wrap = true;
        _ = w.f.textStyled(words, ts, .{ .size = .{ .px(wide), .fit } });
    } else _ = w.f.text(words, ts);
    w.f.close();
}

/// Px a tooltip's lines have at most.
const TIP_WIDE = 480;
