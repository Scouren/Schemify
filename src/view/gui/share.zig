//! What a node takes of its parent by its class's `max-share`, whether one with `reveal` is seen,
//! and whether one with `stack` has room for a row. They read last frame's rects: what they say
//! follows the layout by a frame.

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const ui = @import("../../entity/ui/ui.zig");
const look = @import("look.zig");
const overlay = @import("overlay.zig");
const view = @import("ui.zig");

const NodeIx = ui.NodeIx;
const Props = look.Props;
const Walk = view.Walk;
const idOf = view.idOf;
const NO_NODE = ui.NO_NODE;

/// Lays the two props of class `p` over the style `s` of a container in container `top`: it is as
/// wide as its content up to its share, but its `min-width` at least (its first frame has no cap),
/// and unseen, its room kept, unless it is revealed.
pub fn box(w: *const Walk, p: Props, top: NodeIx, s: *lcgf.types.Style) void {
    const part = p.px(.@"max-share");
    assert(part <= 100);
    const all = rectOf(w, top);
    if (part > 0 and all.x1 > all.x0) {
        s.max[0] = @max(@round((all.x1 - all.x0) * part / 100), p.px(.@"min-width"));
    }
    if (p.get(.reveal) != 0 and !revealed(w, top)) s.opacity = 0;
}

/// Where container `top` was drawn last frame; a dialog that is a page, where it is.
fn rectOf(w: *const Walk, top: NodeIx) lcgf.types.Rect {
    const page = w.m.t.nodes.items(.kind)[top] == .dialog and Props.of(w.m.t, top).get(.grow) != 0;
    return if (page) overlay.pageRect(w) else w.f.lastRect(idOf(w.m.t, top));
}

/// Whether a container of class `p` in container `top` lays its children along x: a `dir row` one,
/// but where `top` is narrower than its `stack`.
pub fn along(w: *const Walk, p: Props, top: NodeIx) bool {
    if (!p.row() or p.get(.stack) == 0) return p.row();
    const all = rectOf(w, top);
    return all.x1 <= all.x0 or all.x1 - all.x0 >= p.px(.stack);
}

/// Px row `i` may take of its parent's row of children: its `max-share`, less what the others took
/// last frame (a spacer gives way, so it takes nothing). 0: its class has no share.
pub fn row(w: *const Walk, i: NodeIx, p: Props) f32 {
    if (p.get(.@"max-share") == 0) return 0;
    const t = w.m.t;
    const top = w.parent().?.node;
    const all = w.f.lastRect(idOf(t, top));
    assert(p.px(.@"max-share") <= 100);
    if (all.x1 <= all.x0) return 0;
    const o = Props.of(t, top);
    const inner = all.x1 - all.x0 - 2 * (@min(o.px(.pad), 127) + o.px(.border));
    var left = inner * p.px(.@"max-share") / 100;
    const gap = o.px(.gap);
    var c: NodeIx = top + 1;
    while (c < t.nodes.items(.end)[top]) : (c = t.nodes.next(c)) {
        if (c == i) continue;
        left -= gap;
        if (Props.of(t, c).get(.grow) > 0) continue;
        const r = w.f.lastRect(idOf(t, c));
        left -= r.x1 - r.x0;
    }
    return @max(left, 1);
}

/// Whether the pointer or the keyboard is in container `top`: what it `reveal`s is seen then.
fn revealed(w: *const Walk, top: NodeIx) bool {
    const at = w.f.in.pointer;
    const r = w.f.lastRect(idOf(w.m.t, top));
    const k = w.ch.was_keyed;
    assert(top < w.m.t.nodes.len());
    if (k != NO_NODE and k > top and k < w.m.t.nodes.items(.end)[top]) return true;
    return at[0] >= r.x0 and at[0] < r.x1 and at[1] >= r.y0 and at[1] < r.y1;
}
