//! The one place every label, button, item, tab, checkbox, dropdown and menu row is painted: a
//! framed row of [check] [swatch] [icon] [text] [accel] [arrow] with colours picked from its state.
//! LCGF's own buttons paint from one page theme, so a row builds its nodes from tier-0 calls with
//! the colours of its class.
//!
//! Colour pick: active (a checked tab or button, an open menu) → `active-*`; hovered and
//! clickable → `hover-*`; a pick whose alpha is 0 falls back to `bg`/`fg`. Disabled: fg alpha
//! × 102/256, no hover, no click. A text wider than its row is clipped.

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const cut = @import("cut.zig");
const look = @import("look.zig");

const Frame = lcgf.frame.Frame;
const Id = lcgf.types.Id;
const Color = lcgf.types.Color;
const Style = lcgf.types.Style;
const Response = lcgf.types.Response;
const Props = look.Props;

/// The triangle after a row's text: a cascade's (right) or a dropdown's (down).
const Arrow = enum(u8) { none, right, down };

/// What a row shows and how it sits in its parent.
// tidy: allow-fn(bool-heavy-struct) one call's arguments, never stored in a table
pub const Row = struct {
    id: Id,
    props: Props,
    label: []const u8,
    /// Px the label may take (`room`); a longer label is cut (`cut.zig`).
    room: f32 = std.math.inf(f32),
    /// Px a row as wide as its words may take; 0: as many as they need.
    cap: f32 = 0,
    /// Right-aligned key text (items), or a dropdown's second word (`beside`).
    accel: []const u8 = "",
    /// The accel comes straight after the label, not at the row's right edge.
    beside: bool = false,
    /// A check column: null when not checkable, else whether it is checked.
    check: ?bool = null,
    /// The tick of a checked row, from the atlas; none: a filled square.
    tick: ?lcgf.widgets_icon.Icon = null,
    /// A colour the row stands for (a canvas layer's), before its label.
    swatch: ?Color = null,
    disabled: bool = false,
    /// Painted in `active-*` (a checked tab or button, an open menu or dropdown).
    active: bool = false,
    /// Takes clicks (it has a command, opens a menu, or is an item).
    clickable: bool = false,
    /// The keyboard marks another row of its list: the pointer resting on this one does not light
    /// it.
    unmarked: bool = false,
    /// The keyboard goes past it.
    mouse_only: bool = false,
    /// It only says whether the pointer rests on it (a label with a tooltip).
    rests: bool = false,
    arrow: Arrow = .none,
    /// The arrow as an icon of the atlas; none (no atlas): a glyph, which a face may not have.
    arrow_icon: ?lcgf.widgets_icon.Icon = null,
    /// The row's icon: it stands for the label (the accessible name), or before the label in
    /// a label row (`lead`).
    icon: ?lcgf.widgets_icon.Icon = null,
    lead: bool = false,
    /// The parent lays its children along x; it stretches them across.
    parent_row: bool = false,
    stretch: bool = false,
    /// Rows of its own follow at its end: the caller builds them and closes it.
    open: bool = false,
};

/// Builds row `r`; returns what input did to it (clicks only when clickable, not disabled).
pub fn row(f: *Frame, r: Row) Response {
    assert(r.id != .none);
    const p = r.props;
    const s = frameStyle(r);
    const node = f.open(r.id, s);
    const live = r.clickable and !r.disabled;
    const resp: Response = if (live)
        f.interact(node, if (r.mouse_only) .{ .hover = true, .click = true } else .button)
    else if (r.rests) f.interact(node, .{ .hover = true }) else .{};
    const c = colors(r, resp.hovered and live and !r.unmarked);
    const fg = c[1];
    f.setFill(node, c[0]);
    const px = p.fontPx();
    if (r.active and p.get(.mark) > 0) markBar(f, p, fg);
    if (r.active and p.get(.underline) > 0) underlineBar(f, p, f.lastRect(r.id));
    // A checkable row with an icon is the box itself: its frame, and the icon when it is on.
    if (r.icon == null) if (r.check) |on| checkBox(f, px, fg, .{ .on = on, .tick = r.tick });
    if (r.swatch) |c0| swatch(f, px, c0, p.color(.@"border-color"));
    if (r.icon) |ic| if (r.check orelse true) {
        _ = f.leaf(.none, iconStyle(ic, fg));
    };
    var accel_buf: [cut.MAX]u8 = undefined;
    const accel = cut.cut(r.accel, accelRoom(r), typeOf(p), &accel_buf);
    if (r.label.len > 0 and (r.icon == null or r.lead)) {
        var buf: [cut.MAX]u8 = undefined;
        const words = cut.cut(r.label, labelRoom(r, s, accel), typeOf(p), &buf);
        // One as wide as its words, with room for none of them, says nothing.
        if (r.cap == 0 or !cut.isBare(words)) _ = f.text(words, look.text(p, fg));
    }
    if (accel.len > 0) {
        const least: f32 = if (s.gap == 0) 2 * p.px(.gap) else 0;
        if (!r.beside) _ = f.leaf(.none, .{ .size = .{ .fill, .fit }, .min = .{ least, 0 } });
        const dim = look.orBase(p.color(.@"accel-fg"), fg);
        const afg = if (r.active and !r.beside) fg else dim;
        _ = f.text(accel, look.text(p, if (r.disabled) look.dimmed(afg) else afg));
    }
    if (r.arrow != .none) {
        // A row as wide as its words has the arrow right after them.
        const wide = s.size[0].kind != .fit and (r.accel.len == 0 or r.beside);
        if (wide) _ = f.leaf(.none, .{ .size = .{ .fill, .fit } });
        if (r.arrow_icon) |ic| {
            _ = f.leaf(.none, iconStyle(ic, fg));
        } else _ = f.text(if (r.arrow == .right) " ▸" else " ▾", look.text(p, fg));
    }
    if (!r.open) f.close();
    var out = resp;
    out.clicked = resp.clicked and live;
    assert(!out.clicked or live);
    return out;
}

/// The row's frame: its class's frame sized in its parent, children along x, centred
/// across, clipped, filled with its colour at rest (`colors`).
fn frameStyle(r: Row) Style {
    const p = r.props;
    var s = look.sized(look.frame(p), p, .{ .row = r.parent_row, .stretch = r.stretch });
    s.dir = .x;
    s.cross = .center;
    s.clip = true;
    const lead = r.icon != null and r.lead;
    const tail = r.accel.len > 0 or r.arrow != .none;
    // The gap keeps a key or an arrow off the label; a checkable row's box sits at its label, so
    // there the filler before the key or the arrow is the gap (`row`).
    const boxed = r.check != null and tail;
    s.gap = if (tail and !boxed) p.px(.gap) else if (lead) @max(p.px(.gap), 4) else 0;
    s.main = if (p.get(.@"align") == 1) .center else .start;
    if (r.icon != null and !r.lead) {
        // An icon standing for the label centres in its row. A fixed side drops its padding
        // there: a 16 px icon button with the kind's 5 px pad would push the icon past its
        // clipped edge (LCGF never centres a child that overflows).
        s.main = .center;
        for (0..2) |a| if (s.size[a].kind == .px) {
            s.pad[a] = 0;
            s.pad[a + 2] = 0;
        };
    }
    s.role = if (r.check != null) .checkbox else if (r.clickable) .button else .label;
    s.fill = colors(r, false)[0];
    assert(s.dir == .x);
    return s;
}

/// The px a row of class `p` laid out at `rect` last frame leaves its label: its width less
/// its padding and border; unbounded before it was laid out.
pub fn room(rect: lcgf.types.Rect, p: Props) f32 {
    const w = rect.x1 - rect.x0;
    if (!(w > 0)) return std.math.inf(f32);
    return w - 2 * (@min(p.px(.pad), 127) + p.px(.border));
}

/// Px between a label and a text cut for it, at least.
const ACCEL_GAP = 16;

/// The px an item's right-hand text may take: beside a label that is short, what that leaves; else
/// half the row (a key is always shorter, what a cell says about itself is not).
fn accelRoom(r: Row) f32 {
    if (r.beside or r.accel.len == 0) return std.math.inf(f32);
    const gap = @max(2 * r.props.px(.gap), ACCEL_GAP);
    return @max(r.room / 2, r.room - cut.extent(r.label, typeOf(r.props)) - gap);
}

/// Fixed-width rows reserve room for trailing text (`accel`, as it is drawn) and its gaps; fit rows
/// size to their content, up to their `cap`, which their icons take from too.
fn labelRoom(r: Row, st: Style, accel: []const u8) f32 {
    const fit = st.size[0].kind == .fit;
    assert(r.cap >= 0);
    if (fit and r.cap == 0) return std.math.inf(f32);
    const gap = r.props.px(.gap);
    var all = r.room;
    if (fit) {
        all = r.cap - st.pad[0] - st.pad[2] - 2 * st.border;
        if (r.arrow_icon) |ic| all -= ic.size[0] + gap;
        if (r.lead) if (r.icon) |ic| {
            all -= ic.size[0] + gap;
        };
    }
    if (accel.len == 0) return @max(0, all);
    return @max(0, all - cut.extent(accel, typeOf(r.props)) - 2 * gap);
}

fn typeOf(p: Props) cut.Type {
    return .{ .px = p.fontPx(), .bold = p.get(.face) == 1, .mono = p.get(.face) == 3 };
}

/// An icon's leaf: its size, its atlas cell, tinted `fg` (as the text beside it would be).
fn iconStyle(ic: lcgf.widgets_icon.Icon, fg: Color) Style {
    const th: lcgf.widgets_base.Theme = .{ .text = fg };
    return lcgf.widgets_icon.style(&th, ic);
}

/// The row's background and text colours, `hot` when hovered and live.
pub fn colors(r: Row, hot: bool) [2]Color {
    const p = r.props;
    const bg = pick(r.active, hot, p.color(.bg), p.color(.@"active-bg"), p.color(.@"hover-bg"));
    const fg = pick(r.active, hot, p.color(.fg), p.color(.@"active-fg"), p.color(.@"hover-fg"));
    return .{ bg, if (r.disabled) look.dimmed(fg) else fg };
}

/// The row's colour in its state (`orBase` against the base colour).
// tidy: allow-fn(bool-parameters) the two states the row picks by, named at each call
pub fn pick(active: bool, hot: bool, base: Color, act: Color, hover: Color) Color {
    if (active) return look.orBase(act, base);
    if (hot) return look.orBase(hover, base);
    return base;
}

/// A full-height bar `mark` px wide at the row's left edge (an active activity button).
fn markBar(f: *Frame, p: Props, fg: Color) void {
    const st = markStyle(p, fg, true) orelse return;
    _ = f.leaf(.none, st);
}

/// A bar `underline` px tall along an active row's bottom edge, in its `border-color` (a tab);
/// `rect` is the row as last laid out.
fn underlineBar(f: *Frame, p: Props, rect: lcgf.types.Rect) void {
    const w = rect.x1 - rect.x0;
    const h = p.px(.height);
    const u = p.px(.underline);
    if (w <= 0 or h <= u) return;
    const pad = @min(p.px(.pad), 127);
    _ = f.leaf(.none, .{
        .float = true,
        .offset = .{ -pad, h - @min(p.px(.@"pad-y"), 127) - u },
        .size = .{ .px(w), .px(u) },
        .fill = p.color(.@"border-color"),
    });
}

/// The mark bar's leaf in an `active` row of class `p` (`mark` > 0); null when it has none.
fn markStyle(p: Props, fg: Color, active: bool) ?Style {
    const h = p.px(.height);
    assert(p.get(.mark) > 0);
    if (h <= 0 or !active) return null;
    const pad = @min(p.px(.pad), 127);
    return .{
        .float = true,
        .offset = .{ -pad, -@min(p.px(.@"pad-y"), 127) },
        .size = .{ .px(p.px(.mark)), .px(h) },
        .fill = fg,
    };
}

const Check = struct { on: bool, tick: ?lcgf.widgets_icon.Icon };

/// The check column: 1.2 font sizes wide, a tick when checked.
fn checkBox(f: *Frame, px: f32, fg: Color, c: Check) void {
    assert(px > 0);
    const side_w = @round(px * 1.2);
    const col: Style = .{ .size = .{ .px(side_w), .px(px) }, .main = .center, .cross = .center };
    _ = f.open(.none, col);
    defer f.close();
    if (!c.on) return;
    const side = @round(px * 0.5);
    var mark: Style = .{ .size = .{ .px(side), .px(side) }, .fill = fg };
    if (c.tick) |ic| {
        mark = iconStyle(ic, fg);
        mark.size = .{ .px(px), .px(px) };
    }
    _ = f.leaf(.none, mark);
}

/// A colour's square before a label, with an edge that shows it on a ground of its own colour.
fn swatch(f: *Frame, px: f32, c: Color, edge: Color) void {
    const side = @round(px * 0.9);
    const cell: Style = .{ .size = .{ .px(@round(px * 1.5)), .px(px) }, .cross = .center };
    _ = f.open(.none, cell);
    const size: [2]lcgf.types.Size = .{ .px(side), .px(side) };
    _ = f.leaf(.none, .{ .size = size, .fill = c, .border = 1, .border_color = edge, .radius = 2 });
    f.close();
}

/// A separator: a 1 px line in `fg` across a cell `height` (≥ 1) tall (wide in a row).
pub fn separator(f: *Frame, p: Props, parent_row: bool) void {
    const thick = @max(p.px(.height), 1);
    const along: usize = if (parent_row) 1 else 0;
    var cell: Style = .{ .main = .center, .cross = .center, .dir = if (parent_row) .x else .y };
    cell.size[along] = .fill;
    cell.size[1 - along] = .px(thick);
    _ = f.open(.none, cell);
    var line: Style = .{ .fill = p.color(.fg) };
    line.size[along] = .fill;
    line.size[1 - along] = .px(1);
    _ = f.leaf(.none, line);
    f.close();
}

test "a narrow row keeps the trailing age beside a long title" {
    const props: Props = .{ .v = @splat(0) };
    const r: Row = .{
        .id = .from("past"),
        .props = props,
        .label = "Differential amplifier sizing across all corners",
        .accel = "10m",
        .room = 140,
    };
    var buf: [cut.MAX]u8 = undefined;
    const room_px = labelRoom(r, .{ .size = .{ .fill, .fit } }, r.accel);
    const label = cut.cut(r.label, room_px, typeOf(props), &buf);
    const taken = cut.extent(label, typeOf(props)) + cut.extent(r.accel, typeOf(props));
    try std.testing.expect(taken <= r.room);
    try std.testing.expect(std.mem.endsWith(u8, label, "..."));
}

test "a cell's name is whole beside a long text about it, which is cut" {
    const props: Props = .{ .v = @splat(0) };
    const r: Row = .{
        .id = .from("cell"),
        .props = props,
        .label = "asap7:nmos_slvt",
        .accel = "asap7 nmos_slvt (N-channel), generated by the store of design kits",
        .room = 400,
    };
    var bufs: [2][cut.MAX]u8 = undefined;
    const about = cut.cut(r.accel, accelRoom(r), typeOf(props), &bufs[0]);
    try std.testing.expect(std.mem.endsWith(u8, about, "..."));
    const room_px = labelRoom(r, .{ .size = .{ .fill, .fit } }, about);
    try std.testing.expectEqualStrings(r.label, cut.cut(r.label, room_px, typeOf(props), &bufs[1]));
}

test "a row's colour falls back to its base when a state colour is unset" {
    const t = std.testing;
    const base = Color.rgb(1, 1, 1);
    try t.expectEqual(base, pick(true, false, base, .transparent, .rgb(2, 2, 2)));
    try t.expectEqual(Color.rgb(2, 2, 2), pick(false, true, base, .transparent, .rgb(2, 2, 2)));
    try t.expectEqual(Color.rgb(3, 3, 3), pick(true, true, base, .rgb(3, 3, 3), .rgb(2, 2, 2)));
    try t.expectEqual(base, pick(false, false, base, .rgb(3, 3, 3), .rgb(2, 2, 2)));
}
