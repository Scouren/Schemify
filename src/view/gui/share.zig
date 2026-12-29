//! What a node takes of its parent by its class's `max-share`, whether one with `reveal` is seen,
//! whether one with `stack` has room for a row, and the lines of one with `wrap`. They read last
//! frame's rects: what they say follows the layout by a frame.

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const ui = @import("../../entity/ui/ui.zig");
const look = @import("look.zig");
const overlay = @import("overlay.zig");
const scroll = @import("scroll.zig");
const view = @import("ui.zig");

const NodeIx = ui.NodeIx;
const Props = look.Props;
const Walk = view.Walk;
const idOf = view.idOf;
const NO_NODE = ui.NO_NODE;

/// Lays the two props of class `p` over the style `s` of container `i` in container `top`: it is as
/// wide in a row, or as tall in a column, as its content up to its share, but its `min-width` at
/// least (its first frame has no cap), and unseen, its room kept, unless it is revealed.
pub fn box(w: *const Walk, i: NodeIx, p: Props, top: NodeIx, s: *lcgf.types.Style) void {
    const part = p.px(.@"max-share");
    assert(part <= 100);
    const all = rectOf(w, top);
    const down = !Props.of(w.m.t, top).row();
    if (part > 0 and down) {
        const most = room(w, i, top, p, .y);
        if (most > 0) s.max[1] = most;
    } else if (part > 0 and all.x1 > all.x0) {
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

/// Before child `i` of the open container, which wraps: its first line, or the next one where the
/// px `i` had last frame have no room beside the children before it.
pub fn line(w: *Walk, i: NodeIx) void {
    const o = &w.stack[w.depth - 1];
    const p = Props.of(w.m.t, o.node);
    const id = idOf(w.m.t, o.node);
    const all = w.f.lastRect(id);
    const was = w.f.lastRect(idOf(w.m.t, i));
    const wide = was.x1 - was.x0;
    if (wide <= 0) w.f.ctx.waker.post(); // not laid out yet: the next frame breaks the lines
    const inner = all.x1 - all.x0 - 2 * (@min(p.px(.pad), 127) + p.px(.border));
    const taken = o.line.? + p.px(.gap) + wide;
    if (o.child > 0) {
        if (inner <= 0 or taken <= inner + 0.5) {
            o.line = taken;
            return;
        }
        w.f.close();
    }
    o.line = wide;
    _ = w.f.open(id.with(o.child + 1), .{
        .dir = .x,
        .gap = p.px(.gap),
        .size = .{ .fill, .fit },
    });
}

/// Px row `i` may take of its parent's row of children; 0: its class has no share, so all it needs.
pub fn row(w: *const Walk, i: NodeIx, p: Props) f32 {
    if (p.get(.@"max-share") == 0) return 0;
    return room(w, i, w.parent().?.node, p, .x);
}

/// Px child `i` of `top` may take along `axis`: its `max-share` of the room, less what the others
/// took last frame (what grows gives way, so it takes nothing); 0 before there was one.
fn room(w: *const Walk, i: NodeIx, top: NodeIx, p: Props, axis: enum { x, y }) f32 {
    const t = w.m.t;
    const o = Props.of(t, top);
    assert(p.px(.@"max-share") <= 100);
    const length = struct {
        fn of(r: lcgf.types.Rect, a: @TypeOf(axis)) f32 {
            return if (a == .x) r.x1 - r.x0 else r.y1 - r.y0;
        }
    }.of;
    const all = length(w.f.lastRect(idOf(t, top)), axis);
    if (all <= 0) return 0;
    const pad = if (axis == .x) o.px(.pad) else o.px(.@"pad-y");
    const inner = all - 2 * (@min(pad, 127) + o.px(.border));
    var left = inner * p.px(.@"max-share") / 100;
    const gap = o.px(.gap);
    var c: NodeIx = top + 1;
    while (c < t.nodes.items(.end)[top]) : (c = t.nodes.next(c)) {
        if (c == i or scroll.jumps(w, c)) continue; // that floats
        left -= gap;
        if (Props.of(t, c).get(.grow) > 0) continue;
        left -= length(w.f.lastRect(idOf(t, c)), axis);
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
