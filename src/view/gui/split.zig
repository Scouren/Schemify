//! Splits of the UI walk: the style of each pane (the kept one at what the person dragged the
//! divider to, the other taking the rest) and the divider between them. A dock keeps px, the same
//! in any window; any other split keeps the share of its room, 1 at most, so in a smaller window
//! both panes give way.

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const ui = @import("../../entity/ui/ui.zig");
const look = @import("look.zig");
const view = @import("ui.zig");

const Style = lcgf.types.Style;
const NodeIx = ui.NodeIx;
const Props = look.Props;
const Walk = view.Walk;
const Chrome = view.Chrome;
const idOf = view.idOf;

/// A child of a split: the kept pane (the first, unless only the second does not grow) at
/// its kept px when the person dragged the divider, the other taking the rest.
pub fn splitCell(w: *const Walk, split: NodeIx, i: NodeIx, s: Style) Style {
    const t = w.m.t;
    const box = w.f.lastRect(idOf(t, split));
    const total = if (Props.of(t, split).row()) box.x1 - box.x0 else box.y1 - box.y0;
    var out = splitSize(t, w.ch, split, i, s, total);
    const kept = keptPane(t, split);
    const beside = if (kept == split + 1) t.nodes.next(kept) else split + 1;
    if (i != kept or beside >= t.nodes.items(.end)[split]) return out;
    const along: usize = if (Props.of(t, split).row()) 0 else 1;
    if (out.size[along].kind != .px) return out;
    // It is held to the room the pane beside it leaves, from the split's last rect; the px it is
    // kept at stay, for when there is room again.
    if (total > 0) out.size[along].v = held(w, split, out.size[along].v, total);
    // Beside a scroll pane it does not give way either: LCGF sizes the column by all the scroll
    // pane's rows and would take that overflow from this pane, down to nothing.
    if (t.nodes.items(.kind)[beside] == .scroll) out.shrink = false;
    return out;
}

/// The divider's px.
fn gapOf(split: Props) f32 {
    return @max(split.px(.gap), 4);
}

/// The divider's id in its split's.
pub const DIVIDER = 1;

/// Px a pane has at least beside another one, and above or below one: its names can be read, its
/// head and a few rows seen. And the same of the pane that takes what room there is, the drawing's.
const PANE_MIN = [2]f32{ 150, 80 };
const MAIN_MIN = [2]f32{ 320, 200 };

/// The same of the agent's pane: the buttons under its message box, and under the canvas also a
/// question with its answers.
const CHAT_MIN = [2]f32{ 278, 340 };

/// The px pane `kept` has at least along axis `along`.
fn least(w: *const Walk, kept: NodeIx, along: usize) f32 {
    const t = w.m.t;
    const chat = if (w.m.s.find("agent.pane")) |s| t.nodes.find(s) orelse 0 else 0;
    const holds = chat > kept and chat < t.nodes.items(.end)[kept];
    return if (holds) CHAT_MIN[along] else PANE_MIN[along];
}

/// `px` of the kept pane of `split`, which is `total` px long, inside what both its panes need;
/// where there is no room for both, the kept one has its least.
fn held(w: *const Walk, split: NodeIx, px: f32, total: f32) f32 {
    const t = w.m.t;
    const sp = Props.of(t, split);
    const along: usize = if (sp.row()) 0 else 1;
    const kept = keptPane(t, split);
    const beside = if (kept == split + 1) t.nodes.next(kept) else split + 1;
    const low = @min(least(w, kept, along), total);
    assert(beside < t.nodes.items(.end)[split]);
    return std.math.clamp(px, low, @max(total - gapOf(sp) - need(w, beside, along), low));
}

/// The px pane `i` needs: a split along the same axis needs those of both its panes.
fn need(w: *const Walk, i: NodeIx, along: usize) f32 {
    const t = w.m.t;
    var px: f32 = 0;
    var at = i;
    // Bounded: a pane comes after its split.
    while (t.nodes.items(.kind)[at] == .split) {
        const kept = keptPane(t, at);
        const other = if (kept == at + 1) t.nodes.next(kept) else at + 1;
        const two = other < t.nodes.items(.end)[at];
        if (two and Props.of(t, at).row() == (along == 0)) {
            px += gapOf(Props.of(t, at)) + least(w, kept, along);
        }
        assert(kept > at);
        at = if (two) other else kept;
    }
    // Beside a pane with a size of its own the one that grows is the drawing's.
    const kept = keptPane(t, t.nodes.items(.parent)[at]);
    const main = at != kept and Props.of(t, kept).get(.grow) == 0;
    const alone = at == kept and Props.of(t, at).get(.grow) != 0;
    return px + if (main or alone) MAIN_MIN[along] else PANE_MIN[along];
}

/// The style `s` of pane `i` of split `split` as the split lays it out with chrome `ch`; it was
/// `total` px long last frame (0: not laid out yet).
fn splitSize(
    t: *const ui.UiTables,
    ch: *const Chrome,
    split: NodeIx,
    i: NodeIx,
    s: Style,
    total: f32,
) Style {
    assert(t.nodes.items(.kind)[split] == .split);
    assert(t.nodes.items(.parent)[i] == split);
    const along: usize = if (Props.of(t, split).row()) 0 else 1;
    var out = s;
    out.shrink = true; // a pane has the split's room, not its rows' height
    out.size[1 - along] = .fill; // a width of its own is for a split across
    // A split with one pane (its other one removed: a closed dock) keeps nothing: the pane has
    // all of it, not the px the closed dock was kept at.
    const one = t.nodes.next(split + 1) >= t.nodes.items(.end)[split];
    if (one) {
        out.size[along] = .fill;
        return out;
    }
    const kept = keptPane(t, split);
    const drawn = ch.kept(t.nodes.items(.id)[split], 0);
    const px = if (drawn <= 1) drawn * total else drawn;
    // Never dragged, and neither pane has a size of its own this way: half each. In px once the
    // split was laid out: LCGF takes a filling pane or a share for as long as its rows want to be,
    // and cuts the other one by what that is too much.
    const own = look.sized(.{}, Props.of(t, kept), .{ .row = along == 0, .stretch = true });
    if (drawn == 0 and own.size[along].kind != .px) {
        const gap = gapOf(Props.of(t, split));
        out.size[along] = if (total > gap) .px((total - gap) / 2) else .pct(0.5);
    } else if (i != kept) {
        out.size[along] = .fill;
    } else if (px > 0) out.size[along] = .px(px);
    return out;
}

/// The pane a split keeps: the first, unless only the second grows (a sidebar keeps its
/// width ahead of the canvas: `lead`).
fn keptPane(t: *const ui.UiTables, split: NodeIx) NodeIx {
    const a = split + 1;
    const b = t.nodes.next(a);
    if (b >= t.nodes.items(.end)[split]) return a;
    const ga = Props.of(t, a).get(.grow) != 0;
    const gb = Props.of(t, b).get(.grow) != 0;
    return if (gb and !ga) a else b;
}

/// The divider between a split's panes: `max(gap, 4)` px of `bg`, or with a `mark` a line that wide
/// in its middle; painted in `hover-bg` while hovered or dragged. A drag keeps the kept pane's px
/// (from the pointer, not the frame delta).
pub fn splitDivider(w: *Walk, split: NodeIx) void {
    const t = w.m.t;
    assert(t.nodes.items(.kind)[split] == .split);
    const p = Props.of(t, split);
    const row = p.row();
    const gap = gapOf(p);
    assert(gap >= 4);
    const id = idOf(t, split).with(DIVIDER);
    var s: Style = .{ .fill = p.color(.bg), .cursor = if (row) .col_resize else .row_resize };
    s.size = if (row) .{ .px(gap), .fill } else .{ .fill, .px(gap) };
    const mark = p.px(.mark);
    if (mark > 0) {
        s.fill = .transparent;
        s.dir = if (row) .x else .y;
        s.main = .center;
    }
    const n = w.f.open(id, s);
    const r = w.f.interact(n, .any);
    if (mark > 0) {
        var line: Style = .{ .fill = p.color(.bg), .size = .{ .fill, .fill } };
        line.size[if (row) 0 else 1] = .px(mark);
        _ = w.f.leaf(.none, line);
    }
    w.f.close();
    if (r.hovered or r.held) w.f.setFill(n, look.orBase(p.color(.@"hover-bg"), p.color(.bg)));
    // A double click gives the kept pane its own size back.
    const twice = w.f.ctx.inter.double_clicked == @backingInt(id);
    if (twice or r.held) w.ch.sized = t.nodes.items(.id)[split];
    if (twice) {
        w.ch.resized = true;
        return w.ch.keep(t.nodes.items(.id)[split], 0);
    }
    // The frame of the release has the pointer's last steps, which no frame before it saw.
    if (!r.held and !r.released) return;
    w.ch.resized = true;
    const box = w.f.lastRect(idOf(t, split));
    const kept = keptPane(t, split);
    const lead = kept == split + 1;
    const a: usize = if (row) 0 else 1;
    const lo = if (row) box.x0 else box.y0;
    const hi = if (row) box.x1 else box.y1;
    const at = w.f.in.pointer[a];
    const px = if (lead) at - lo - gap / 2 else hi - at - gap / 2;
    const total = hi - lo;
    const to = held(w, split, px, total);
    const dock = std.mem.startsWith(u8, w.m.s.get(t.nodes.items(.id)[split]), "dock.");
    w.ch.keep(t.nodes.items(.id)[split], if (dock or total <= 0) to else to / total);
}
