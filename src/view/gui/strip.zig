//! A `tabs` row with more tabs than room: it stays one line of whole tabs and scrolls sideways.
//! The wheel over it moves it (either axis, so a plain wheel, Shift and a touchpad all do), an
//! arrow over a fade stands at each side that has hidden tabs, and the open tab is brought into
//! view when it opens and when the room changes. The offset is the chrome's `kept`; widths are
//! last frame's.

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const ui = @import("../../entity/ui/ui.zig");
const look = @import("look.zig");
const scroll_view = @import("scroll.zig");
const ui_view = @import("ui.zig");

const Props = look.Props;
const Walk = ui_view.Walk;
const idOf = ui_view.idOf;

/// Font sizes a tab takes at most, the buttons in it aside: a longer name is cut in its middle, and
/// its tooltip says it whole.
pub const TAB_MAX = 200.0 / 13.0;
/// Px the pointer moves before a pressed tab is dragged, and the width of the bar where it lands.
const DRAG_PX = 6;
const DROP_PX = 2;

/// The arrow's width, and the fade beside it: this many steps of this many px.
const ARROW_PX = 20;
const FADE = 5;
const FADE_PX = 4;
/// Px kept between the open tab and the strip's edge: the arrow and its fade.
const MARGIN = ARROW_PX + FADE * FADE_PX;

/// What a strip last brought into view: its open tab, and the room it had then.
pub const Shown = struct {
    strip: ui.Sym = .none,
    tab: ui.Sym = .none,
    room: f32 = 0,
    /// Drawn this frame: one that was not is new when it is drawn again.
    live: bool = true,
    /// The offsets this frame and the last one are laid out at: a rect is the last one's.
    at: f32 = 0,
    was: f32 = 0,
};

/// Before a frame's rows: a strip the last one did not draw is forgotten.
pub fn begin(ch: *ui_view.Chrome) void {
    for (&ch.strips) |*x| {
        if (!x.live) x.* = .{};
        x.live = false;
    }
}

/// The style of strip `i`: a window on its tabs.
pub fn frame(w: *Walk, i: ui.NodeIx, s: *lcgf.types.Style) void {
    assert(w.m.t.nodes.items(.kind)[i] == .tabs);
    const id = w.m.t.nodes.items(.id)[i];
    s.clip = true;
    s.scroll[0] = w.ch.kept(id, 0);
    // ponytail: four strips a window; a fifth scrolls, but its open tab is not brought into view.
    const slot = slotOf(w, id) orelse return;
    slot.strip = id;
    slot.live = true;
    slot.was = slot.at;
    slot.at = s.scroll[0];
}

fn slotOf(w: *Walk, id: ui.Sym) ?*Shown {
    for (&w.ch.strips) |*x| if (x.strip == id) return x;
    for (&w.ch.strips) |*x| if (x.strip == .none) return x;
    return null;
}

/// After strip `i`'s tabs: its offset for the next frame, and the arrows.
pub fn end(w: *Walk, i: ui.NodeIx) void {
    const t = w.m.t;
    assert(t.nodes.items(.kind)[i] == .tabs);
    const id = t.nodes.items(.id)[i];
    const view = w.f.lastRect(idOf(t, i));
    const room = view.x1 - view.x0;
    const cur = w.ch.kept(id, 0);
    if (w.ch.drop_x) |x| {
        const p = Props.of(t, i);
        _ = w.f.leaf(.none, .{
            .float = true,
            .offset = .{ x - view.x0 + cur - @min(p.px(.pad), 127) - p.px(.border), 0 },
            .size = .{ .px(DROP_PX), .px(view.y1 - view.y0) },
            .fill = p.color(.fg),
        });
        w.ch.drop_x = null;
    }
    const limit = @max(width(w, i) - room, 0);
    if (room <= 0) return;
    var off = cur;
    const in = w.f.in;
    const turned = [2]f32{
        in.wheel[0] * scroll_view.WHEEL_PX + in.scroll[0],
        in.wheel[1] * scroll_view.WHEEL_PX + in.scroll[1],
    };
    const by = if (turned[0] != 0) turned[0] else turned[1];
    if (by != 0 and scroll_view.takesWheel(w.f, idOf(t, i))) off -= by;
    off = reveal(w, i, view, off);
    // Laid out wider by `cur`: the arrows of this frame stand where this frame shows tabs.
    if (cur > 0.5 and arrow(w, i, 0, view)) off -= room * 0.6;
    if (cur < limit - 0.5 and arrow(w, i, 1, view)) off += room * 0.6;
    off = std.math.clamp(off, 0, limit);
    if (off == cur) return;
    w.ch.keep(id, off);
    w.f.ctx.waker.post();
}

/// Tab `i`, one that can be closed, answered `r`: while it is dragged a bar shows where it would
/// land, and let go it lands there.
pub fn drag(w: *Walk, i: ui.NodeIx, r: lcgf.types.Response) void {
    const t = w.m.t;
    const ends = t.nodes.items(.end);
    assert(t.nodes.items(.kind)[i] == .tab);
    const at = w.f.in.pointer;
    if (r.pressed) w.ch.drag_from = at;
    if (ends[i] == i + 1 or !(r.held or r.released)) return;
    const from = w.ch.drag_from orelse return;
    defer if (r.released) {
        w.ch.drag_from = null;
    };
    if (@abs(at[0] - from[0]) < DRAG_PX) return;
    // The tab the pointer is over, or the nearest: the first or the last one.
    const strip = t.nodes.items(.parent)[i];
    var to = i;
    var k = strip + 1;
    while (k < ends[strip]) : (k = ends[k]) {
        const b = w.f.lastRect(idOf(t, k));
        if (t.nodes.items(.kind)[k] != .tab or b.x1 <= b.x0) continue;
        if (at[0] < b.x0 and k > i) break;
        to = k;
        if (at[0] < b.x1) break;
    }
    if (to == i) return;
    if (r.released) return w.out.push(.{ .drop = .{ .node = i, .to = to } });
    const b = w.f.lastRect(idOf(t, to));
    w.ch.drop_x = if (to > i) b.x1 - DROP_PX else b.x0; // drawn over the tabs (`end`)
}

/// The px of strip `i`'s tabs, from its left edge, as last laid out.
fn width(w: *const Walk, i: ui.NodeIx) f32 {
    const t = w.m.t;
    const ends = t.nodes.items(.end);
    var lo: f32 = std.math.inf(f32);
    var hi: f32 = -std.math.inf(f32);
    var k = i + 1;
    while (k < ends[i]) : (k = ends[k]) {
        const r = w.f.lastRect(idOf(t, k));
        if (r.x1 <= r.x0) continue;
        lo = @min(lo, r.x0);
        hi = @max(hi, r.x1);
    }
    if (hi < lo) return 0;
    return hi - lo + 2 * @min(Props.of(t, i).px(.pad), 127);
}

/// The offset with the open tab in view, when it is another one than before or the room changed.
fn reveal(w: *Walk, i: ui.NodeIx, view: lcgf.types.Rect, off: f32) f32 {
    const t = w.m.t;
    const ends = t.nodes.items(.end);
    const room = view.x1 - view.x0;
    var open: ui.NodeIx = ui.NO_NODE;
    var k = i + 1;
    while (k < ends[i]) : (k = ends[k]) {
        if (w.flag(k, .checked)) open = k;
    }
    if (open == ui.NO_NODE) return off;
    const tab = t.nodes.items(.id)[open];
    const slot = slotOf(w, t.nodes.items(.id)[i]) orelse return off;
    if (slot.tab == tab and slot.room == room) return off;
    const r = w.f.lastRect(idOf(t, open));
    if (r.x1 <= r.x0) { // not laid out yet: the next frame
        w.f.ctx.waker.post();
        return off;
    }
    slot.tab = tab;
    slot.room = room;
    assert(room > 0);
    const left = r.x0 - view.x0 + slot.was;
    const least = left + (r.x1 - r.x0) + MARGIN - room;
    return @min(@max(off, least), left - MARGIN);
}

/// The arrow at side `side` (0 left, 1 right) of strip `i` over a fade; whether it was pressed.
fn arrow(w: *Walk, i: ui.NodeIx, side: u1, view: lcgf.types.Rect) bool {
    const room = view.x1 - view.x0;
    assert(room > 0);
    const high = view.y1 - view.y0;
    const p = Props.of(w.m.t, i);
    const at = w.ch.kept(w.m.t.nodes.items(.id)[i], 0) - @min(p.px(.pad), 127) - p.px(.border);
    const y = -@min(p.px(.@"pad-y"), 127) - p.px(.border);
    var bg = ground(w);
    for (0..FADE) |k| { // the fade, from the arrow outwards
        const out = ARROW_PX + @as(f32, @floatFromInt(k)) * FADE_PX;
        var c = bg;
        c.a = @intCast(255 - (k + 1) * 255 / (FADE + 1));
        const x = if (side == 0) out else room - out - FADE_PX;
        _ = w.f.leaf(.none, .{
            .float = true,
            .offset = .{ at + x, y },
            .size = .{ .px(FADE_PX), .px(high) },
            .fill = c,
        });
    }
    const n = w.f.open(idOf(w.m.t, i).with(11 + @as(u32, side)), .{
        .float = true,
        .offset = .{ at + if (side == 0) 0 else room - ARROW_PX, y },
        .size = .{ .px(ARROW_PX), .px(high) },
        .main = .center,
        .cross = .center,
        .dir = .x,
        .fill = bg,
    });
    const r = w.f.interact(n, .button);
    bg = p.color(.@"hover-fg");
    const fg = if (r.hovered) bg else p.color(.fg);
    _ = w.f.text(if (side == 0) "\u{2039}" else "\u{203a}", .{ .px = 18, .color = fg });
    w.f.close();
    return r.clicked;
}

/// The colour the strip stands on: its own, or that of the nearest box that has one.
fn ground(w: *const Walk) lcgf.types.Color {
    var k = w.depth;
    while (k > 0) {
        k -= 1;
        const c = Props.of(w.m.t, w.stack[k].node).color(.bg);
        if (c.a == 255) return c;
    }
    return .hex(0);
}
