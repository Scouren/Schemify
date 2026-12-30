//! LCGF only: draws the canvas presenter's `Model` as one `Frame.canvas` node filling its
//! parent, over the palette's background, and the canvas cell of the UI walk around it (its
//! floats, its pointer rows as `Intent.canvas`). Reads no entity. The host must have called
//! `Context.enableCanvas` (the app does it on its first frame with a canvas).

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const presenter = @import("../../presenter/canvas/canvas.zig");
const ui = @import("../../entity/ui/ui.zig");
const look = @import("look.zig");
const view = @import("ui.zig");
const split_view = @import("split.zig");
const layout_view = @import("layout_preview.zig");

const Frame = lcgf.frame.Frame;
const Id = lcgf.types.Id;
const Style = lcgf.types.Style;
const Kind = ui.Kind;
const NodeIx = ui.NodeIx;
const Props = look.Props;
const Walk = view.Walk;
const idOf = view.idOf;
const NO_NODE = ui.NO_NODE;

/// Canvas rows the app hands `Context.enableCanvas`: two frames of `Limits.customs` (64).
pub const Rows = [2 * 64]lcgf.draw_list.CanvasDraw;

/// The overlays' palette (static: the renderer reads it after the frame is built).
const OVERLAY_PENS: lcgf.canvas.Palette = .{ .layers = &presenter.overlay.PENS };

/// The nodes a frame draws the canvas with (`draw`), for `redraw`.
pub const Nodes = struct {
    scene: lcgf.types.Node,
    ghost: lcgf.types.Node,
    /// The overlays' two, once they are ready.
    under: ?lcgf.types.Node = null,
    over: ?lcgf.types.Node = null,
};

/// The canvas node `id` drawing `m`: the grid (`id.with(1)`, over the background), the
/// scene, a move's selection at its offset (`id.with(3)`), then the gesture previews
/// (`id.with(2)`); the overlays float over the scene's rect.
/// The scene node's rect is where the camera's view lies next frame.
pub fn draw(f: *Frame, id: Id, m: *const presenter.Model) Nodes {
    std.debug.assert(f.ctx.canvas_hook != null);
    std.debug.assert(m.scene.ready);
    const bg: lcgf.types.Color = @bitCast(m.background);
    const over: lcgf.types.Style = .{ .size = .{ .pct(1), .pct(1) }, .float = true };
    var under = over;
    under.fill = bg;
    const ready = m.overlays.ready;
    const fill: lcgf.types.Color = if (ready) .transparent else bg;
    const scene: lcgf.types.Style = .{ .size = .{ .fill, .fill }, .fill = fill };
    const gesture = &m.overlays.shapes;
    const o = options(m);
    return .{
        .under = if (ready) f.canvas(id.with(1), under, gesture, o.under) else null,
        .scene = f.canvas(id, scene, &m.scene.shapes, o.scene),
        .ghost = f.canvas(id.with(3), over, &m.scene.shapes, o.ghost),
        .over = if (ready) f.canvas(id.with(2), over, gesture, o.over) else null,
    };
}

/// The nodes of this frame drawing `m` as it is now: it was presented again after they were
/// built, from what the pointer did over them, so a pan, a zoom or a drag shows in the frame of
/// its input and not in the one after.
pub fn redraw(f: *Frame, n: Nodes, m: *const presenter.Model) void {
    assert(m.scene.ready);
    const o = options(m);
    f.setCanvas(n.scene, &m.scene.shapes, o.scene);
    f.setCanvas(n.ghost, &m.scene.shapes, o.ghost);
    if (n.under) |x| f.setCanvas(x, &m.overlays.shapes, o.under);
    if (n.over) |x| f.setCanvas(x, &m.overlays.shapes, o.over);
}

const Options = lcgf.frame.CanvasOptions;

fn options(m: *const presenter.Model) struct {
    under: Options,
    scene: Options,
    ghost: Options,
    over: Options,
} {
    const pens = &OVERLAY_PENS;
    return .{
        .under = .{ .camera = m.camera, .palette = pens, .ranges = &m.overlays.under },
        .scene = .{ .camera = m.camera, .palette = &m.palette, .ranges = &m.ranges },
        .ghost = .{ .camera = m.ghost_camera, .palette = &m.palette, .ranges = m.ghost.items },
        .over = .{ .camera = m.camera, .palette = pens, .ranges = &m.overlays.over },
    };
}

/// A canvas float's distance from the canvas edge.
const FLOAT_INSET = 8;

/// The canvas node that draws the layout's picture; any other draws the schematic or the symbol.
pub const LAYOUT = "layout.canvas";

/// The canvas cell: all the room left, the schematic drawn under its floats (its children,
/// centred on the top edge 8 px below it). Pointer rows go out as `Intent.canvas`.
pub fn canvasNode(w: *Walk, i: NodeIx, p: Props) bool {
    assert(w.depth > 0);
    const t = w.m.t;
    const top = w.parent().?;
    var s = look.sized(.{ .fill = p.color(.bg) }, p, .{ .row = top.row, .stretch = true });
    s.size = .{ .fill, .fill };
    if (top.kind == .split) s = split_view.splitCell(w, top.node, i, s);
    s.clip = true;
    const id = idOf(t, i);
    const picture = std.mem.eql(u8, w.m.s.get(t.nodes.items(.id)[i]), LAYOUT);
    const drawn = picture and w.m.layout != null and w.m.layout.?.ready();
    if (drawn) s.fill = layout_view.ground;
    const n = w.f.open(id, s);
    if (drawn) _ = layout_view.node(w.f, id.with(0), w.m.layout.?);
    if (picture) layoutPointer(w, n) else {
        if (w.m.canvas) |cm| if (cm.scene.ready) {
            w.ch.canvas = draw(w.f, id.with(0), cm);
        };
        canvasPointer(w, n);
    }
    const end = t.nodes.items(.end)[i];
    w.stack[w.depth] = .{ .end = end, .node = i, .kind = .canvas, .row = false, .stretch = false };
    w.depth += 1;
    return true;
}

/// Where a canvas child stands (its `value`): in the middle of an edge, at a side as a form, in
/// the middle of the canvas, or along the top edge beside what is centred there (`topRow`).
const Side = enum { none, left, right, middle, top };

fn sideOf(w: *const Walk, i: NodeIx) Side {
    return std.meta.stringToEnum(Side, w.str(i, .value)) orelse .none;
}

/// A canvas child floats at its content size, centred on the canvas's top edge 8 px below
/// it (a `toolbar`: on the bottom edge 8 px above), from last frame's rects. A child that
/// grows (the diff bar's list) says its `height`: its last rect is clamped by the canvas, so
/// it would never grow from there. A child with a side is a form (`form`), and the others are
/// centred in the room beside it where it would cover them.
pub fn floating(w: *const Walk, i: NodeIx, cv: NodeIx, kind: Kind, s: Style, height: f32) Style {
    const t = w.m.t;
    assert(t.nodes.items(.kind)[cv] == .canvas);
    const box = w.f.lastRect(idOf(t, cv));
    const me = w.f.lastRect(idOf(t, i));
    const side = sideOf(w, i);
    const size = [2]f32{ box.x1 - box.x0, box.y1 - box.y0 };
    if (side == .left or side == .right) return form(s, side, size);
    if (side == .top) return topRow(w, i, cv, s);
    var out = s;
    out.float = true;
    const wide = me.x1 - me.x0;
    var x = @round((box.x1 - box.x0 - wide) / 2);
    if (formRect(w, cv)) |r| {
        const left, const right = .{ r.x0 - box.x0, r.x1 - box.x0 };
        if (x < right and x + wide > left) {
            const after = box.x1 - r.x1; // a form at the left has its room after it
            x = @round(if (after > left) right + (after - wide) / 2 else (left - wide) / 2);
        }
    }
    const high = if (height > 0) height else me.y1 - me.y0;
    const bottom = box.y1 - box.y0 - high - FLOAT_INSET;
    const middle = @round((box.y1 - box.y0 - high) / 2);
    const y = if (side == .middle) middle else if (kind == .toolbar) bottom else FLOAT_INSET;
    out.offset = .{ @max(x, 0), @max(y, 0) };
    return out;
}

/// A row as wide as canvas `cv`, its first child at the left and its last at the right: on the
/// line of what is centred on the top edge (the view strip) where both fit beside that, else under
/// it. Nothing but its children shows, and the presses between them are the canvas's.
fn topRow(w: *const Walk, i: NodeIx, cv: NodeIx, s: Style) Style {
    const t = w.m.t;
    const end = t.nodes.items(.end)[i];
    const box = w.f.lastRect(idOf(t, cv));
    const all = box.x1 - box.x0;
    var strip: [2]f32 = .{ 0, 0 };
    var c = cv + 1;
    while (c < t.nodes.items(.end)[cv]) : (c = t.nodes.next(c)) {
        if (sideOf(w, c) != .none or t.nodes.items(.kind)[c] == .toolbar) continue;
        const r = w.f.lastRect(idOf(t, c));
        strip = .{ r.x1 - r.x0, r.y1 - r.y0 };
    }
    var wide: f32 = 0;
    c = i + 1;
    while (c < end) : (c = t.nodes.next(c)) {
        if (c != i + 1 and t.nodes.next(c) < end) continue; // what is between them
        const r = w.f.lastRect(idOf(t, c));
        wide = @max(wide, r.x1 - r.x0);
    }
    const me = w.f.lastRect(idOf(t, i));
    const beside = wide + 2 * FLOAT_INSET <= (all - strip[0]) / 2;
    const down = if (beside) @round((strip[1] - (me.y1 - me.y0)) / 2) else strip[1] + FLOAT_INSET;
    var out = s;
    out.float = true;
    out.size[0] = .px(@max(all - 2 * FLOAT_INSET, 0));
    out.offset = .{ FLOAT_INSET, FLOAT_INSET + down };
    return out;
}

/// Whether node `i` is such a row.
pub fn isTopRow(w: *const Walk, i: NodeIx) bool {
    return w.m.t.nodes.items(.kind)[i] == .panel and sideOf(w, i) == .top;
}

/// A form at side `side` of a canvas of `size`: its class's width and its rows' height, at most
/// the canvas's less the inset. Only a scroll pane in it gives way (`paneFrame`), so what stands
/// above and below that pane stays in view.
fn form(s: Style, side: Side, size: [2]f32) Style {
    assert(side != .none);
    const wide = @max(@min(s.size[0].v, size[0] - 2 * FLOAT_INSET), 0);
    var out = s;
    out.float = true;
    out.clip = true;
    out.size = .{ .px(wide), .fit };
    out.max = .{ wide, @max(size[1] - 2 * FLOAT_INSET, 0) };
    out.offset = .{ if (side == .left) FLOAT_INSET else size[0] - wide - FLOAT_INSET, FLOAT_INSET };
    return out;
}

/// The rect of the form on canvas `cv` last frame; null when it has none.
fn formRect(w: *const Walk, cv: NodeIx) ?lcgf.types.Rect {
    const t = w.m.t;
    const end = t.nodes.items(.end)[cv];
    assert(end <= t.nodes.len());
    var c = cv + 1;
    while (c < end) : (c = t.nodes.next(c)) {
        if (sideOf(w, c) != .left and sideOf(w, c) != .right) continue;
        const r = w.f.lastRect(idOf(t, c));
        return if (r.x1 > r.x0) r else null;
    }
    return null;
}

/// What the pointer did since last frame. Taken once a frame, whoever reads it: two canvases see
/// the same presses.
pub const Pointing = struct {
    /// Last frame's buttons, pointer and modifiers (middle and right presses are edges of these).
    buttons: [3]bool = @splat(false),
    at: [2]f32 = @splat(0),
    mods: u8 = 0,
    /// The buttons that went down this frame.
    pressed: [3]bool = @splat(false),
    /// Frames left in which it moved: this one, and the next, which says what it is over now.
    moved: u8 = 0,
    /// Last frame had new input, and a canvas move is owed this one. A move with nothing new would
    /// keep a held gesture "changed", and the window drawing, for as long as the button is down.
    /// The frame after the input gets one too: it sees the camera and the tool that input left.
    live: bool = false,
    owed: bool = false,

    /// Moves on to this frame's input `in`.
    pub fn take(p: *Pointing, in: *const lcgf.input.Input) void {
        const now: [3]bool = .{ in.buttons.left, in.buttons.middle, in.buttons.right };
        const mods: u8 = @bitCast(in.mods);
        const still = std.meta.eql(in.pointer, p.at);
        const moved = !still or !std.meta.eql(now, p.buttons);
        const moves = if (still) p.moved -| 1 else 2;
        const wheel = in.wheel[0] != 0 or in.wheel[1] != 0;
        const live = moved or wheel or mods != p.mods or in.events.len > 0;
        for (&p.pressed, now, p.buttons) |*x, is, was| x.* = is and !was;
        p.* = .{
            .buttons = now,
            .at = in.pointer,
            .mods = mods,
            .pressed = p.pressed,
            .moved = moves,
            .live = live,
            .owed = live or p.live,
        };
        assert(!live or p.owed);
    }

    /// Whether any button went down this frame.
    pub fn down(p: *const Pointing) bool {
        return p.pressed[0] or p.pressed[1] or p.pressed[2];
    }
};

/// Pointer rows over the canvas: moves and buttons while hovered (not under a float, popup
/// or dialog) or held from a press there; the wheel only while hovered.
fn canvasPointer(w: *Walk, n: lcgf.types.Node) void {
    const in = w.f.in;
    const r = w.f.interact(n, .any);
    const hovered = r.hovered and w.m.dialog == NO_NODE and w.ch.menus_len == 0;
    const at = in.pointer;
    if (!hovered and w.ch.canvas_held == null) return;
    if (w.ch.ptr.owed) w.out.push(.{ .canvas = .{ .move = at } });
    if (w.ch.canvas_held) |b| {
        // LCGF's interaction reports the left button only: middle and right release here.
        const up = if (b == 0) r.released else !w.ch.ptr.buttons[b];
        if (up) {
            w.ch.canvas_held = null;
            w.out.push(.{ .canvas = .{ .up = .{ .at = at, .button = b } } });
        }
    } else for (0..3) |k| {
        const b: u8 = @intCast(k);
        const down = if (b == 0) r.pressed else hovered and w.ch.ptr.pressed[b];
        if (!down) continue;
        w.ch.canvas_held = b;
        w.out.push(.{ .canvas = .{ .down = .{ .at = at, .button = b } } });
        break;
    }
    // LCGF's wheel is positive up, as the gesture's `dy` (up zooms in).
    if (hovered and in.wheel[1] != 0) {
        w.out.push(.{ .canvas = .{ .wheel = .{ .at = at, .dy = in.wheel[1] } } });
    }
}

/// Pointer rows over the layout's picture: the wheel, and a drag of the left or the middle button.
fn layoutPointer(w: *Walk, n: lcgf.types.Node) void {
    const in = w.f.in;
    const r = w.f.interact(n, .any);
    const hovered = r.hovered and w.m.dialog == NO_NODE and w.ch.menus_len == 0;
    const at = in.pointer;
    if (hovered and in.wheel[1] != 0) {
        w.out.push(.{ .layout = .{ .wheel = .{ .at = at, .dy = in.wheel[1] } } });
    }
    if (w.ch.layout_held) |b| {
        w.out.push(.{ .layout = .{ .move = at } });
        if (!w.ch.ptr.buttons[b]) w.ch.layout_held = null;
        return;
    }
    for ([_]u8{ 0, 1 }) |b| {
        if (!hovered or !w.ch.ptr.pressed[b]) continue;
        w.ch.layout_held = b;
        w.out.push(.{ .layout = .{ .down = .{ .at = at, .button = b } } });
        return;
    }
}
