//! Windowed scroll panes whose rows differ in height (the agent's log: paragraphs, lists,
//! tables, code, cards): only the rows the scroll offset shows are built, so a transcript of
//! any length costs a screenful of nodes and texts, not the frame's `LIMITS`.
//!
//! Each row's height is measured when it is built (its last rect, plus the pane's gap) and
//! kept by index in `Heights`; a row not measured yet counts as the measured rows' mean (or
//! `GUESS` before any). The offset is px over those heights, so the window is the rows whose
//! running sum crosses it, and the pane shows `rest` px into the first. An offset at the
//! bottom stays at the bottom as rows are measured or added, and a pane opens at the bottom
//! (a chat shows its newest message), and so do other rows in it (another `label`). A pane whose
//! `value` names a node inside it goes to that node's row, once for each value, or to the match of
//! find's words in that row (`Place.look`), unless that is in sight. One pane at a time keeps
//! heights (`Heights.pane`); switching panes measures again.
// ponytail: rows past `ROWS_MAX` all count as the mean, and a row whose height changes while
// off screen (a card that collapsed) is remeasured only when it shows again: the scroll bar's
// length is off by that much until then.

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const ui = @import("../../entity/ui/ui.zig");
const view = @import("ui.zig");

/// Scroll panes windowed by `window`, by node id.
const IDS = [_][]const u8{"agent.log"};
/// Rows whose heights are kept.
pub const ROWS_MAX = 4096;
/// The height of a row before any was measured, px.
const GUESS = 60;

/// Measured row heights of one pane, and the rows it built last frame.
pub const Heights = struct {
    pane: ui.Sym = .none,
    h: [ROWS_MAX]f32 = @splat(0),
    first: u32 = 0,
    end: u32 = 0,
    /// Last frame's largest offset: an offset there follows the bottom (a pane opens there,
    /// on the newest row).
    max: f32 = 0,
    /// The node the pane was last sent to (its `value`) and find's match there, what its rows are
    /// of (its `label`), and how many messages there were when it was last at its end (`scroll.zig`
    /// `jump`).
    sent: ui.Sym = .none,
    look: u64 = 0,
    /// Frames it is still sent there: what just grew in the row is measured in the next one.
    sending: u3 = 0,
    of: ui.Sym = .none,
    seen: u32 = 0,
};

/// What `window` builds: children `first..end` of `count`, `rest` px into the first, over
/// `total` px of rows, at offset `at` (the caller keeps it).
pub const Window = struct { first: u32, end: u32, count: u32, rest: f32, total: f32, at: f32 };

/// Whether pane `name` is windowed here.
pub fn windowed(name: []const u8) bool {
    for (IDS) |id| if (std.mem.eql(u8, id, name)) return true;
    return false;
}

/// Where a pane is scrolled: `off` px, its rows `gap` apart inside `pad` px of top and bottom
/// padding. The node it goes to (its `value`), and the match of find's words there (0: none), with
/// how far under its row's top that was drawn last (null: it was not).
pub const Place = struct {
    off: f32,
    gap: f32,
    pad: f32,
    to: ui.Sym = .none,
    look: u64 = 0,
    mark: ?f32 = null,
};

/// The window of pane `i` at `place`: measures the rows built last frame into `hs`, then
/// walks the heights. O(rows).
pub fn window(
    f: *const lcgf.frame.Frame,
    t: *const ui.UiTables,
    i: ui.NodeIx,
    hs: *Heights,
    place: Place,
) Window {
    const off, const gap, const pad = .{ place.off, place.gap, place.pad };
    const ends = t.nodes.items(.end);
    const of = t.nodes.items(.label)[i];
    const same = hs.pane == t.nodes.items(.id)[i] and hs.of == of;
    if (!same) hs.* = .{ .pane = t.nodes.items(.id)[i], .of = of };
    var count: u32 = 0;
    var moved = false;
    var j = i + 1;
    while (j < ends[i]) : (count += 1) {
        if (count >= hs.first and count < hs.end and count < ROWS_MAX) {
            const r = f.lastRect(view.idOf(t, j));
            const h = r.y1 - r.y0;
            moved = moved or (h > 0 and h != hs.h[count]);
            if (h > 0) hs.h[count] = h;
        }
        j = ends[j];
    }
    const kept = @min(count, ROWS_MAX);
    @memset(hs.h[kept..], 0); // a shorter list (a new chat): its old rows go
    var known: f32 = 0;
    var n: f32 = 0;
    for (hs.h[0..kept]) |h| if (h > 0) {
        known += h;
        n += 1;
    };
    const mean = if (n > 0) known / n else GUESS;
    const total = known + (@as(f32, @floatFromInt(count)) - n) * mean +
        gap * @as(f32, @floatFromInt(count -| 1));
    const shown = f.lastRect(view.idOf(t, i));
    const room = if (shown.y1 > shown.y0) @max(shown.y1 - shown.y0 - pad, 0) else 16 * GUESS;
    // At the bottom last frame, it stays there as rows grow or arrive (a chat follows its
    // newest message); else the offset holds.
    const max = @max(total - room, 0);
    const pinned = !same or off >= hs.max - 0.5;
    const to = sentTo(t, i, hs, mean, place, room);
    // A row measured otherwise than assumed moves the window: one more frame settles it.
    if (moved or hs.sending > 0) f.ctx.waker.post();
    const at = if (pinned and to == null) max else std.math.clamp(to orelse off, 0, max);
    hs.max = max;
    var acc: f32 = 0;
    var first: u32 = 0;
    while (first < count) : (first += 1) {
        const h = rowH(hs, first, mean) + gap;
        if (acc + h > at) break;
        acc += h;
    }
    var end = first;
    var below: f32 = acc - at;
    while (end < count and below < room) : (end += 1) below += rowH(hs, end, mean) + gap;
    end = @min(count, end + 1); // a spare row below
    // A row built for the first time stands at a guess: one more frame measures it. Without it a
    // row that arrives with a chat's last frame leaves the pane at the guess, past its end.
    for (first..end) |k| {
        const built = k >= hs.first and k < hs.end;
        if (!built and k < ROWS_MAX and hs.h[k] == 0) f.ctx.waker.post();
    }
    hs.first = first;
    hs.end = end;
    assert(first <= end);
    assert(end <= count);
    const rest = at - acc;
    return .{ .first = first, .end = end, .count = count, .rest = rest, .total = total, .at = at };
}

/// The offset of the row pane `i`'s `value` names, when it names another than before, or another
/// match in it: the match in the upper part of the `room`, or the offset the pane has while the
/// match is in sight. Rows not measured are `mean` high.
fn sentTo(
    t: *const ui.UiTables,
    i: ui.NodeIx,
    hs: *Heights,
    mean: f32,
    place: Place,
    room: f32,
) ?f32 {
    const to = place.to;
    if (to != hs.sent or place.look != hs.look) hs.sending = SENDING;
    if (hs.sending == 0) return null;
    hs.sending -= 1;
    hs.sent = to;
    hs.look = place.look;
    const k = rowOf(t, i, to) orelse return null;
    var top: f32 = 0;
    for (0..k) |j| top += rowH(hs, @intCast(j), mean) + place.gap;
    assert(top >= 0);
    const mark = place.mark orelse {
        // Built, it says in the next frames where the match is; a call's line never does.
        const built = place.look > 0 and k >= hs.first and k < hs.end;
        return if (built and hs.sending >= SENDING / 2) place.off else top;
    };
    const at = top + mark;
    const seen = at >= place.off and at + LINE <= place.off + room;
    return if (seen) place.off else top + @max(mark - room / 3, 0);
}

/// Frames a pane is sent to a row, and what of a match's line must be in sight, px.
const SENDING = 6;
const LINE = 24;

/// The child of pane `i` that is or holds the node named `to`; null when none does.
fn rowOf(t: *const ui.UiTables, i: ui.NodeIx, to: ui.Sym) ?u32 {
    if (to == .none) return null;
    const n = t.nodes.find(to) orelse return null;
    const ends = t.nodes.items(.end);
    if (n <= i or n >= ends[i]) return null;
    var k: u32 = 0;
    var j = i + 1;
    while (ends[j] <= n) : (k += 1) j = ends[j];
    return k;
}

fn rowH(hs: *const Heights, k: u32, mean: f32) f32 {
    if (k < ROWS_MAX and hs.h[k] > 0) return hs.h[k];
    return mean;
}
