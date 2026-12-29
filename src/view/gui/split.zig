//! Splits of the UI walk: the style of each pane (the kept one at the px the person dragged
//! the divider to, the other taking the rest) and the divider between them.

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
    const dir: usize = if (Props.of(t, split).row()) 0 else 1;
    if (total > 0 and out.size[dir].kind == .px) {
        out.size[dir].v = @max(out.size[dir].v, least(w, split, kept, total));
    }
    if (t.nodes.items(.kind)[beside] != .scroll) return out;
    // Beside a scroll pane the kept one does not give way: LCGF sizes the column by all the
    // scroll pane's rows and would take that overflow from this pane, down to nothing. It is
    // held inside the split here instead, from the split's last rect.
    const sp = Props.of(t, split);
    const along: usize = if (sp.row()) 0 else 1;
    if (out.size[along].kind != .px) return out;
    const most = total - gapOf(sp) - SPLIT_MIN;
    if (total > 0) out.size[along].v = @min(out.size[along].v, @max(most, SPLIT_MIN));
    out.shrink = false;
    return out;
}

/// The divider's px.
fn gapOf(split: Props) f32 {
    return @max(split.px(.gap), 4);
}

/// Px a drag leaves each pane of a split.
const SPLIT_MIN: f32 = 48;
/// Px the agent's pane keeps under the canvas: its composer, with a question and its answers.
const CHAT_MIN: f32 = 300;

/// The least px of split `split`'s pane `kept`, of the `total` there are.
fn least(w: *const Walk, split: NodeIx, kept: NodeIx, total: f32) f32 {
    const t = w.m.t;
    const chat = if (w.m.s.find("agent.pane")) |s| t.nodes.find(s) orelse 0 else 0;
    const holds = chat > kept and chat < t.nodes.items(.end)[kept];
    const min = if (holds and !Props.of(t, split).row()) CHAT_MIN else SPLIT_MIN;
    return std.math.clamp(total - SPLIT_MIN, @min(SPLIT_MIN, total), min);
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
    const px = ch.kept(t.nodes.items(.id)[split], 0);
    // Never dragged, and neither pane has a size of its own this way: half each. In px once the
    // split was laid out: LCGF takes a filling pane or a share for as long as its rows want to be,
    // and cuts the other one by what that is too much.
    const own = look.sized(.{}, Props.of(t, kept), .{ .row = along == 0, .stretch = true });
    if (px == 0 and own.size[along].kind != .px) {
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

/// The divider between a split's panes: `max(gap, 4)` px, painted in `hover-bg` while hovered
/// or dragged; a drag keeps the kept pane's px (from the pointer, not the frame delta).
pub fn splitDivider(w: *Walk, split: NodeIx) void {
    const t = w.m.t;
    assert(t.nodes.items(.kind)[split] == .split);
    const p = Props.of(t, split);
    const row = p.row();
    const gap = gapOf(p);
    assert(gap >= 4);
    const id = idOf(t, split).with(1);
    var s: Style = .{ .fill = p.color(.bg), .cursor = if (row) .col_resize else .row_resize };
    s.size = if (row) .{ .px(gap), .fill } else .{ .fill, .px(gap) };
    const n = w.f.leaf(id, s);
    const r = w.f.interact(n, .any);
    if (r.hovered or r.held) w.f.setFill(n, look.orBase(p.color(.@"hover-bg"), p.color(.bg)));
    // A double click gives the kept pane its own size back.
    const twice = w.f.ctx.inter.double_clicked == @backingInt(id);
    if (twice or r.held) w.ch.sized = t.nodes.items(.id)[split];
    if (twice) {
        w.ch.resized = true;
        return w.ch.keep(t.nodes.items(.id)[split], 0);
    }
    if (!r.held) return;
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
    const min = least(w, split, kept, total);
    const most = @max(total - gap - SPLIT_MIN, min);
    w.ch.keep(t.nodes.items(.id)[split], std.math.clamp(px, min, most));
}
