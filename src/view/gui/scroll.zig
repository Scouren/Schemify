//! Scroll panes of the UI walk: the style a pane gets and the rows it builds (a windowed pane's
//! `first..end`, a culled pane's boxes for rows out of sight), the wheel, and the bar over its
//! right edge. Rows are measured from last frame's tree; nothing here keeps state of its own
//! (the offsets are the chrome's `kept`).

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const ui = @import("../../entity/ui/ui.zig");
const look = @import("look.zig");
const overlay = @import("overlay.zig");
const row_mod = @import("row.zig");
const tall = @import("tall.zig");
const keyed = @import("keyed.zig");
const ui_view = @import("ui.zig");

const Frame = lcgf.frame.Frame;
const Id = lcgf.types.Id;
const Style = lcgf.types.Style;
const NodeIx = ui.NodeIx;
const Props = look.Props;
const Walk = ui_view.Walk;
const Open = ui_view.Open;
const idOf = ui_view.idOf;

/// Wheel notches to px.
pub const WHEEL_PX = 40;

/// Px kept between a field the keyboard goes to and its pane's edge: two lines of a problem.
const REVEAL_PX = 40;

/// Px a scroll pane builds past its edges.
const CULL_PX = 64;

/// Rows a windowed pane inside another scroll pane keeps visible however much follows it.
const NESTED_ROWS = 8;

/// The strip a scroll bar is taken by, the thumb drawn in it and its shortest length, and the
/// thumb's colours at rest, hovered and dragged, which read over both dark and light panes.
pub const BAR_PX = 10;
const THUMB_PX = 5;
const BAR_MIN = 24;
const BAR_COLORS = [3]u32{ 0x8a8a8a50, 0x8a8a8ab0, 0x8a8a8ad8 };

/// The rows of a windowed scroll pane that are built: its children `first..end` of `count`,
/// the pane showing them `rest` px below the first one's top.
pub const Window = struct {
    first: u32 = 0,
    end: u32 = std.math.maxInt(u32),
    pitch: f32 = 0,
    rest: f32 = 0,
    total: f32 = 0,
};

/// Scroll panes whose children are equal rows, built only where the scroll offset shows them
/// (the checks, a bench's jobs, the chooser), by node id, with the row pitch to
/// assume before one was measured: so 100,000 rows cost a screenful, not a list.
pub const WINDOWED = [_]struct { id: []const u8, pitch: f32 }{
    .{ .id = "checks.list", .pitch = 19 },
    .{ .id = "results.jobs", .pitch = 19 },
    .{ .id = "waves.signals", .pitch = 18 },
    .{ .id = "dialog.choose.list", .pitch = 22 },
    .{ .id = "dialog.palette.list", .pitch = 22 },
};

/// Whether child `i` of the container on top of the stack is outside its window: counted, and
/// `i` moved past it (past the container's last row once the window ended).
pub fn outside(w: *Walk, i: *NodeIx) bool {
    const o = &w.stack[w.depth - 1];
    const k = o.child;
    if (k >= o.win_first and k < o.win_end) return false;
    o.child += 1;
    i.* = if (k >= o.win_end) o.end else w.m.t.nodes.items(.end)[i.*];
    return true;
}

/// Whether row `i` of the scroll pane on top of the stack is out of sight this frame: then an
/// empty box of the height it had stands for it, and `i` moved past it. The place is where the
/// pane's offset puts it now (rows keep their distance from the first one), so a long drag
/// shows no gap. The row with the keyboard is always built.
pub fn culled(w: *Walk, i: *NodeIx) bool {
    const o = &w.stack[w.depth - 1];
    if (w.ch.fresh or o.kind != .scroll or o.row or o.win_total > 0) return false;
    const t = w.m.t;
    const end = t.nodes.items(.end)[i.*];
    if (w.focus >= i.* and w.focus < end) return false;
    const prev = w.f.prevTree();
    if (o.cull == null) {
        const v = w.f.lastRect(idOf(t, o.node));
        const h = w.f.lastRect(idOf(t, o.node + 1));
        const head = if (h.y1 > h.y0) h.y0 else std.math.nan(f32);
        o.cull = .{ .high = v.y1 - v.y0, .head = head };
        o.cull_pad = @min(Props.of(t, o.node).px(.@"pad-y"), 127);
    }
    const pane = o.cull.?;
    if (!(pane.high > 0) or std.math.isNan(pane.head)) return false;
    // The pane's rows are in last frame's tree in order: each is just past the one before.
    const id = @backingInt(idOf(t, i.*));
    const ids = prev.c.id[0..prev.len];
    const next = std.mem.indexOfScalarPos(u32, ids, @min(o.cull_from, prev.len), id);
    const k: u32 = if (next) |n| @intCast(n) else prev.find(idOf(t, i.*));
    if (k >= prev.len) return false;
    o.cull_from = k + 1;
    const r = prev.rect(k);
    if (r.y1 <= r.y0) return false;
    const top = o.cull_pad - o.scroll + (r.y0 - pane.head);
    const h = prev.c.size[1][k]; // not its rect's: rects are whole px, and rows would drift
    if (top + h > -CULL_PX and top < pane.high + CULL_PX) return false;
    _ = w.f.leaf(idOf(t, i.*), .{ .size = .{ .fill, .px(h) } });
    o.child += 1;
    i.* = end;
    return true;
}

/// Windowed pane `i` (rows `dflt` px apart before measured): the children its offset shows,
/// plus a spare either side. The pitch is a built row's height from last frame plus the gap;
/// the pane's height is its last rect's (a screenful of 32 rows before it exists). Counting
/// the children walks the rows once, which costs far less than building them.
fn windowed(w: *Walk, i: NodeIx, dflt: f32, gap: f32) Window {
    const t = w.m.t;
    const ends = t.nodes.items(.end);
    var count: u32 = 0;
    var j = i + 1;
    while (j < ends[i]) : (count += 1) j = ends[j];
    const shown = w.f.lastRect(idOf(t, i));
    const room = if (shown.y1 > shown.y0) shown.y1 - shown.y0 else 32 * dflt;
    const cur = w.ch.kept(t.nodes.items(.id)[i], 0);
    // A row built last frame, one a screen in: its height and the gap are the pitch.
    var pitch = dflt;
    const probe: u32 = @min(@as(u32, @intFromFloat(@floor(cur / dflt))) +| 1, count -| 1);
    j = i + 1;
    for (0..probe) |_| j = ends[j];
    if (count > 0) {
        const r = w.f.lastRect(idOf(t, j));
        if (r.y1 > r.y0) pitch = r.y1 - r.y0 + gap;
    }
    const total = @as(f32, @floatFromInt(count)) * pitch;
    const off = std.math.clamp(cur, 0, @max(total - room, 0));
    const first: u32 = @intFromFloat(@floor(off / pitch));
    const visible: u32 = @intFromFloat(@ceil(room / pitch));
    const end = @min(count, first +| visible +| 2);
    assert(first <= end or count == 0);
    return .{
        .first = @min(first, count),
        .end = end,
        .pitch = pitch,
        .rest = off - @as(f32, @floatFromInt(first)) * pitch,
        .total = total,
    };
}

/// The pitch a windowed pane assumes (`WINDOWED`), or 0 for any other node.
fn windowPitch(w: *const Walk, i: NodeIx) f32 {
    const name = w.m.s.get(w.m.t.nodes.items(.id)[i]);
    for (WINDOWED) |e| if (std.mem.eql(u8, e.id, name)) return e.pitch;
    return 0;
}

/// Scrolls windowed pane `i` so that its child `row` is in sight.
pub fn show(w: *Walk, i: NodeIx, row: NodeIx) void {
    const t = w.m.t;
    const pitch = windowPitch(w, i);
    const view = w.f.lastRect(idOf(t, i));
    if (pitch == 0 or view.y1 <= view.y0) return; // it opens at its first row
    var k: f32 = 0;
    var j = i + 1;
    while (j < row) : (j = t.nodes.next(j)) k += 1;
    assert(j == row);
    const id = t.nodes.items(.id)[i];
    const off = w.ch.kept(id, 0);
    const last = (k + 1) * pitch - (view.y1 - view.y0);
    w.ch.keep(id, std.math.clamp(off, @max(last, 0), @max(k * pitch, last, 0)));
}

/// Scroll pane `i`'s style `s` and its window of built rows (`top` holds it): a viewport that
/// may be smaller than its rows, offset by the chrome's kept px; a windowed pane (`WINDOWED`, or
/// `tall`'s) builds only the rows its offset shows.
pub fn paneFrame(w: *Walk, i: NodeIx, p: Props, top: *const Open, s: *Style) Window {
    assert(w.m.t.nodes.items(.kind)[i] == .scroll);
    var win: Window = .{};
    s.clip = true;
    // A scroll pane is a viewport: it may be smaller than its rows (else it takes their
    // whole height and spills over what lies under it, the chooser's Cancel button).
    s.shrink = true;
    // One that grows and has a height is as tall as its rows, up to that, and gives way.
    if (p.get(.grow) != 0 and p.get(.height) != 0) s.max[1] = p.px(.height);
    s.scroll[1] = w.ch.kept(w.m.t.nodes.items(.id)[i], 0);
    // Beside its bar, once it has one: a key at a row's right edge is not under it.
    const bar = w.f.lastRect(idOf(w.m.t, i).with(BAR));
    if (bar.y1 > bar.y0) s.pad[2] = @max(s.pad[2], BAR_PX);
    const pitch = windowPitch(w, i);
    if (pitch > 0) {
        // What is above it may have changed its height with its rows: one more frame sees that.
        if (w.ch.fresh) w.f.ctx.waker.post();
        win = windowed(w, i, pitch, p.px(.gap));
        s.scroll[1] = win.rest;
        // Inside another scroll pane its siblings (a job's log under the job rows) may
        // overflow that pane, and as its only shrinkable child it would give all of the
        // overflow up, down to no height: it keeps up to NESTED_ROWS rows (the outer pane
        // scrolls past them).
        const pad = 2 * @min(p.px(.@"pad-y"), 127);
        const keep = @min(win.total, NESTED_ROWS * win.pitch) + pad;
        if (top.kind == .scroll) s.min[1] = @max(s.min[1], keep);
    } else if (tall.windowed(w.m.s.get(w.m.t.nodes.items(.id)[i]))) {
        const off = w.ch.kept(w.m.t.nodes.items(.id)[i], 0);
        const pad = 2 * @min(p.px(.@"pad-y"), 127);
        const found, _ = lookOf(w);
        const seen = w.ch.select.mark;
        const mark = if (seen) |m| (if (m.look == found) m.y else null) else null;
        const place: tall.Place = .{
            .off = off,
            .gap = p.px(.gap),
            .pad = pad,
            // By its text: a value may be another handle of the same words than the node's id.
            .to = w.m.s.find(w.str(i, .value)) orelse .none,
            .look = found,
            .mark = mark,
        };
        const v = tall.window(w.f, w.m.t, i, &w.ch.tall, place);
        if (v.at != off) w.ch.keep(w.m.t.nodes.items(.id)[i], v.at);
        // The scroll range is the rows' with the padding (`scrollEnd` against the rect).
        win = .{ .first = v.first, .end = v.end, .rest = v.rest, .total = v.total + pad };
        s.scroll[1] = win.rest;
    }
    return win;
}

/// Which match the chat's find bar shows, as a number no other has, and which of its row's it is;
/// zeros while the bar is shut.
pub fn lookOf(w: *const Walk) struct { u64, u32 } {
    const said = struct {
        fn of(x: *const Walk, id: []const u8) ?[]const u8 {
            const sym = x.m.s.find(id) orelse return null;
            return x.str(x.m.t.nodes.find(sym) orelse return null, .value);
        }
    }.of;
    const nth = said(w, "agent.find") orelse return .{ 0, 0 };
    var h: std.hash.Wyhash = .init(1);
    for ([_][]const u8{ nth, said(w, LOG) orelse "", said(w, "agent.find.text") orelse "" }) |x| {
        h.update(x);
        h.update("\n");
    }
    return .{ h.final(), std.fmt.parseInt(u32, nth, 10) catch 0 };
}

/// The box of what an install prints.
pub const OUTPUT = "core.program.output";

/// The log of the chat, the button that goes to its end, and the class of the number on it.
const LOG = "agent.log";
const JUMP = "agent.jump";
const JUMP_N = "chat-jump-n";
/// Px between the button and the log's end, and how far the number stands over its corner.
const JUMP_GAP = 16;
const JUMP_OUT = 6;

/// Whether row `i` is the log's Scroll to bottom.
pub fn jumps(w: *const Walk, i: NodeIx) bool {
    return std.mem.eql(u8, w.m.s.get(w.m.t.nodes.items(.id)[i]), JUMP);
}

/// Scroll to bottom: a round button over the log's end while that is out of sight, with how many
/// messages came since it was in sight (of the `value` there are); a click goes there. It takes no
/// room: the log is as tall without it.
pub fn jump(w: *Walk, i: NodeIx, p: Props) void {
    const log = w.m.s.find(LOG) orelse return;
    const hs = &w.ch.tall;
    assert(jumps(w, i));
    const all = std.fmt.parseInt(u32, w.str(i, .value), 10) catch 0;
    if (hs.pane != log or w.ch.kept(log, 0) >= hs.max - 1) {
        hs.seen = all;
        return;
    }
    const at = w.f.lastRect(idOf(w.m.t, w.m.t.nodes.find(log) orelse return));
    const in = w.f.lastRect(idOf(w.m.t, w.parent().?.node));
    if (at.y1 <= at.y0) return;
    const side = p.px(.width);
    const x = @round((at.x0 + at.x1 - side) / 2) - in.x0;
    const id = idOf(w.m.t, i);
    _ = w.f.open(id.with(1), .{
        .float = true,
        .offset = .{ x, at.y1 - JUMP_GAP - p.px(.height) - in.y0 },
        .size = .{ .px(side), .px(p.px(.height)) },
    });
    defer w.f.close();
    const r = row_mod.row(w.f, .{
        .id = id,
        .props = p,
        .label = w.str(i, .label),
        .icon = if (w.ch.icons) |ic| ic.get(w.str(i, .icon)) else null,
        .clickable = true,
    });
    overlay.tipTarget(w, i, r);
    if (all > hs.seen) jumpCount(w, side, all - hs.seen);
    if (!r.clicked) return;
    w.ch.keep(log, hs.max);
    w.f.ctx.waker.post();
}

/// The number on the button's corner.
fn jumpCount(w: *Walk, side: f32, new: u32) void {
    const row = w.m.t.styles.row(w.m.s.find(JUMP_N) orelse return);
    if (row == ui.NO_STYLE) return;
    assert(new > 0);
    const p = Props.ofClass(w.m.t, row, .label);
    var buf: [8]u8 = undefined;
    // tidy: allow(swallowed-error) two digits fit
    const n = if (new > 99) "99+" else std.fmt.bufPrint(&buf, "{d}", .{new}) catch return;
    var s = look.frame(p);
    s.float = true;
    s.offset = .{ side - p.px(.height) + JUMP_OUT, -JUMP_OUT };
    s.size = .{ .fit, .px(p.px(.height)) };
    s.min[0] = p.px(.height);
    s.main = .center;
    s.cross = .center;
    s.dir = .x;
    _ = w.f.open(.none, s);
    _ = w.f.text(n, look.text(p, p.color(.fg)));
    w.f.close();
}

/// Turns the log: pages up (negative) or down, or to an end (`inf`).
pub fn page(w: *Walk, pages: f32) void {
    const log = w.m.s.find(LOG) orelse return;
    const hs = &w.ch.tall;
    const i = w.m.t.nodes.find(log) orelse return;
    if (hs.pane != log) return;
    const r = w.f.lastRect(idOf(w.m.t, i));
    const step = @max((r.y1 - r.y0) * 0.9, WHEEL_PX);
    const to = w.ch.kept(log, 0) + pages * step;
    w.ch.keep(log, std.math.clamp(to, 0, hs.max));
    w.f.ctx.waker.post();
}

/// A scroll pane takes the wheel while hovered: its offset moves `WHEEL_PX` per notch, kept
/// between 0 and what puts the last row's bottom at the pane's (from last frame's rects).
pub fn scrollEnd(w: *Walk, i: NodeIx) void {
    const t = w.m.t;
    const id = t.nodes.items(.id)[i];
    const cur = w.ch.kept(id, 0);
    var off = cur;
    const dy = if (w.f.in.mods.shift) 0 else w.f.in.wheel[1]; // with Shift it goes sideways
    if (dy != 0 and takesWheel(w.f, idOf(t, i))) off -= dy * WHEEL_PX;
    const o = w.parent().?;
    const view = w.f.lastRect(idOf(t, i));
    const room = view.y1 - view.y0;
    var limit: f32 = 0;
    if (o.win_total > 0) { // a windowed pane: the range is its rows' (`windowed`, `tall`)
        limit = @max(o.win_total - room, 0);
    } else {
        // The last drawn row's bottom is the content's (the row, whose descendants may not be
        // built: `culled`).
        var last = t.nodes.items(.end)[i] - 1;
        var tail = w.f.lastRect(idOf(t, last));
        while (last > i and tail.y1 <= tail.y0) : (tail = w.f.lastRect(idOf(t, last))) last -= 1;
        if (last == i or room <= 0) return;
        const parents = t.nodes.items(.parent);
        while (parents[last] != i) last = parents[last]; // bounded: a parent is before its child
        tail = w.f.lastRect(idOf(t, last));
        // Both ends from the same layout: the range does not depend on the offset it was at.
        var head = w.f.lastRect(idOf(t, i + 1));
        var k = i + 1;
        while (k < last and head.y1 <= head.y0) : (head = w.f.lastRect(idOf(t, k))) k += 1;
        const pad = @min(Props.of(t, i).px(.@"pad-y"), 127);
        limit = @max(tail.y1 - head.y0 + pad - room, 0);
    }
    off += reveal(w, i, view);
    if (std.mem.eql(u8, w.m.s.get(id), OUTPUT)) { // it follows its end until it is turned back
        if (off >= @min(w.ch.output_end, limit) - 2) off = limit;
        w.ch.output_end = limit;
    }
    if (room > 0) off = scrollBar(w, i, @min(off, limit), limit, view) orelse @min(off, limit);
    off = @max(0, off);
    if (std.mem.eql(u8, w.m.s.get(id), OUTPUT)) w.ch.output_held = off < limit - 2;
    if (off != cur) w.ch.keep(id, off);
}

/// Px pane `i` at `view` scrolls for what is to be seen in it: the field or button of the
/// properties form or of the chat that just got the keyboard (Tab and a refused value go to rows
/// out of sight), or the node its `value` names (a menu's highlighted row). Once each: the wheel
/// may leave it.
fn reveal(w: *Walk, i: NodeIx, view: lcgf.types.Rect) f32 {
    const t = w.m.t;
    const at = toSee(w, i) orelse return 0;
    const id = t.nodes.items(.id)[at];
    const r = w.f.lastRect(idOf(t, at));
    if (w.ch.revealed == id or r.y1 <= r.y0) return 0; // not laid out yet: the next frame
    w.ch.revealed = id;
    assert(view.y1 >= view.y0);
    const gap: f32 = if (keyed.inForm(w, at)) REVEAL_PX else 4;
    const over = r.y0 - gap - view.y0;
    const under = r.y1 + gap - view.y1;
    const by = if (over < 0) over else @max(under, 0);
    if (by != 0) w.f.ctx.waker.post();
    return by;
}

fn toSee(w: *const Walk, i: NodeIx) ?NodeIx {
    const t = w.m.t;
    const name = t.nodes.items(.id)[i];
    const named = t.nodes.prop(.value)[i];
    if (named != .none and !tall.windowed(w.m.s.get(name))) return t.nodes.find(named);
    const at = if (w.ch.keyed != ui.NO_NODE) w.ch.keyed else w.focus;
    if (at == ui.NO_NODE or at <= i or at >= t.nodes.items(.end)[i]) return null;
    return if (w.ch.keyed != ui.NO_NODE or keyed.reveals(w, at)) at else null;
}

/// A scroll bar's id in its pane's.
pub const BAR = 3;

/// Pane `i`'s scroll bar over its right edge when its rows overflow it by `limit` px: a thumb
/// at offset `off` in `view`. Returns the offset it is dragged to, null when not dragged.
fn scrollBar(w: *Walk, i: NodeIx, off: f32, limit: f32, view: lcgf.types.Rect) ?f32 {
    assert(off <= limit);
    const id = idOf(w.m.t, i).with(BAR);
    const was = w.f.lastRect(id);
    // It came or went: the rows take the room it leaves them next (`paneFrame`), and after that
    // their words are cut for it.
    if ((limit >= 1) != (was.y1 > was.y0)) w.ch.owed = 2;
    if (limit < 1) return null;
    const room = view.y1 - view.y0;
    const p = Props.of(w.m.t, i);
    const s = thumb(p, off, limit, view, w.parent().?.scroll);
    const h = s.size[1].v;
    const r = grip(w, id, s, 1);
    if (r.pressed) w.ch.grab = w.f.in.pointer[1] - w.f.lastRect(id).y0;
    if (!r.held or room <= h) return null;
    const at = (w.f.in.pointer[1] - view.y0 - w.ch.grab) / (room - h);
    return std.math.clamp(at, 0, 1) * limit;
}

/// The bar `id` in its strip `s`, along axis `axis`: the thumb in the strip's middle, coloured by
/// what the pointer does to the strip.
fn grip(w: *Walk, id: Id, s: Style, axis: usize) lcgf.types.Response {
    assert(axis < 2);
    var strip = s;
    strip.dir = if (axis == 1) .x else .y;
    strip.main = .center;
    const n = w.f.open(id, strip);
    const r = w.f.interact(n, .any);
    const state: usize = if (r.held) 2 else if (r.hovered) 1 else 0;
    var line: Style = .{ .fill = .hex(BAR_COLORS[state]), .radius = THUMB_PX / 2 };
    line.size[axis] = .fill;
    line.size[1 - axis] = .px(THUMB_PX);
    _ = w.f.leaf(.none, line);
    w.f.close();
    return r;
}

/// The box whose rows may be wider than it is: a table with a column per output. The wheel turned
/// sideways, or with Shift held, moves it, and so does a bar at its bottom.
// ponytail: one such box a window (`Chrome.side`); a second one needs a row each, as `kept` has.
const SIDEWAYS = "results.list";

/// Whether container `i` is that box.
pub fn sideways(w: *const Walk, i: NodeIx) bool {
    return std.mem.eql(u8, w.m.s.get(w.m.t.nodes.items(.id)[i]), SIDEWAYS);
}

/// The style `s` of container `i` in container `top`: the box moved by its offset, and what is in
/// it as wide as its widest row, so that a list in it does not cut its rows.
pub fn sideFrame(w: *const Walk, i: NodeIx, top: NodeIx, s: *Style) void {
    if (sideways(w, i)) {
        s.clip = true;
        s.scroll[0] = w.ch.side.off;
        const bar = w.f.lastRect(idOf(w.m.t, i).with(5));
        if (bar.y1 > bar.y0) s.pad[3] += BAR_PX; // under the rows, not over the last one
    } else if (sideways(w, top)) s.min[0] = @max(s.min[0], w.ch.side.wide);
}

/// After the rows of box `i`: how wide they are, and its offset for the next frame.
pub fn sideEnd(w: *Walk, i: NodeIx) void {
    const t = w.m.t;
    const ends = t.nodes.items(.end);
    const at = &w.ch.side;
    const view = w.f.lastRect(idOf(t, i));
    var wide: f32 = 0;
    var c = i + 1;
    while (c < ends[i]) : (c = ends[c]) { // the rows among its children: the header is one
        if (ends[c] == c + 1 or !Props.of(t, c).row()) continue;
        var last = c + 1;
        while (ends[last] < ends[c]) last = ends[last];
        const from = w.f.lastRect(idOf(t, c + 1));
        wide = @max(wide, w.f.lastRect(idOf(t, last)).x1 - from.x0);
    }
    const p = Props.of(t, i);
    const pad = @min(p.px(.pad), 127);
    const room = view.x1 - view.x0 - 2 * pad;
    const limit = @max(wide - room, 0);
    const in = w.f.in;
    const x, const y = in.pointer;
    const over = x >= view.x0 and x < view.x1 and y >= view.y0 and y < view.y1;
    var off = at.off;
    if (over and w.m.dialog == ui.NO_NODE and w.ch.menus_len == 0) {
        off -= (in.wheel[0] + if (in.mods.shift) in.wheel[1] else 0) * WHEEL_PX + in.scroll[0];
    }
    if (limit >= 1 and room > 0) {
        const long = @max(room * room / wide, BAR_MIN);
        const id = idOf(t, i).with(5);
        const was = w.f.lastRect(id);
        if (was.y1 <= was.y0) w.f.ctx.waker.post(); // new: the rows make room for it next
        const r = grip(w, id, .{
            .float = true,
            .offset = .{
                at.off / limit * (room - long) + at.off,
                view.y1 - view.y0 - BAR_PX - @min(p.px(.@"pad-y"), 127) + w.parent().?.scroll,
            },
            .size = .{ .px(long), .px(BAR_PX) },
        }, 0);
        if (r.pressed) w.ch.grab = x - was.x0;
        if (r.held and room > long) off = (x - view.x0 - pad - w.ch.grab) / (room - long) * limit;
    }
    off = std.math.clamp(off, 0, limit);
    if (off != at.off or wide != at.wide) w.f.ctx.waker.post();
    at.* = .{ .off = off, .wide = wide };
}

/// The thumb of a box of class `p` at `view` whose rows overflow it by `limit` px and are turned by
/// `off`, laid out among rows scrolled by `scrolled`: the strip it is taken by.
pub fn thumb(p: Props, off: f32, limit: f32, view: lcgf.types.Rect, scrolled: f32) Style {
    assert(limit > 0);
    const room = view.y1 - view.y0;
    const h = @min(@max(room * room / (room + limit), BAR_MIN), room);
    return .{
        .float = true,
        .offset = .{
            view.x1 - view.x0 - BAR_PX - @min(p.px(.pad), 127) - p.px(.border),
            off / limit * (room - h) - @min(p.px(.@"pad-y"), 127) - p.px(.border) + scrolled,
        },
        .size = .{ .px(BAR_PX), .px(h) },
    };
}

/// Whether scroll pane `id` is the innermost one around the hovered widget (or is it): LCGF
/// reports hover for the topmost widget alone, and a list's clickable rows cover their pane.
pub fn takesWheel(f: *const Frame, id: Id) bool {
    const tr = f.prevTree();
    const pane: u8 = @bitCast(lcgf.types.Sense{ .hover = true }); // `container`'s, a pane's only
    var i = f.ctx.inter.hot_node;
    // Bounded: a parent's row is before its child's.
    while (i < tr.len) : (i = tr.c.parent[i]) {
        if (tr.c.id[i] == @backingInt(id)) return true;
        if (@as(u8, @bitCast(tr.c.sense[i])) == pane) return false;
        if (i == 0) return false; // the root is its own parent
        assert(tr.c.parent[i] < i);
    }
    return false;
}
