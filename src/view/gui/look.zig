//! How a composed UI node looks: its style row resolved (class row → kind row → `*` row → 0,
//! `UiStyles.get`) into LCGF's `Style` and `TextStyle`, by the view rules: colours are RGBA8 with
//! red in the top byte, lengths logical px; a frame's radius is capped at 255 and its margins at
//! 127; text is 13 px (`FONT_PX`) unless `font` sets it. Pure: reads the tables, writes nothing.

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const ui = @import("../../entity/ui/ui.zig");

const Color = lcgf.types.Color;
const Style = lcgf.types.Style;
const TextStyle = lcgf.types.TextStyle;
const Size = lcgf.types.Size;
const Kind = ui.Kind;
const P = ui.StyleProp;

/// Text size when no `font` is set.
const FONT_PX: u32 = 13;
/// A disabled row's text alpha factor, of 256.
const DISABLED_ALPHA: u32 = 102;

/// The window's bold and monospace faces (`prose.FONTS`): `face bold`, `face mono`.
pub const BOLD: lcgf.types.Font = @fromBackingInt(2);
const MONO: lcgf.types.Font = @fromBackingInt(1);

/// Every style prop of one node, resolved once (`UiStyles.get` per prop).
pub const Props = struct {
    v: [P.COUNT]u32,

    /// Resolves node `i`'s props.
    pub fn of(t: *const ui.UiTables, i: ui.NodeIx) Props {
        assert(i < t.nodes.len());
        const class = t.nodes.items(.class)[i];
        const kind = t.nodes.items(.kind)[i];
        var p: Props = undefined;
        inline for (0..P.COUNT) |k| p.v[k] = t.styles.get(class, kind, @fromBackingInt(k));
        assert(p.v.len == P.COUNT);
        return p;
    }

    /// Resolves prop `k` for kind `kind` with class row `class` alone (a menu title's look).
    pub fn ofClass(t: *const ui.UiTables, class: u16, kind: Kind) Props {
        assert(class == ui.NO_STYLE or class < t.styles.rows.len);
        var p: Props = undefined;
        inline for (0..P.COUNT) |k| p.v[k] = t.styles.get(class, kind, @fromBackingInt(k));
        return p;
    }

    /// One prop's raw value (0: unset).
    pub fn get(p: Props, k: P) u32 {
        return p.v[@backingInt(k)];
    }

    /// One colour prop.
    pub fn color(p: Props, k: P) Color {
        assert(@backingInt(k) <= @backingInt(P.@"border-color"));
        return .hex(p.get(k));
    }

    /// One length prop, px.
    pub fn px(p: Props, k: P) f32 {
        assert(@backingInt(k) > @backingInt(P.@"border-color"));
        return @floatFromInt(p.get(k));
    }

    /// The text size: `font`, else `FONT_PX`.
    pub fn fontPx(p: Props) f32 {
        const f = p.get(.font);
        return @floatFromInt(if (f == 0) FONT_PX else f);
    }

    /// Children run along x (`dir row`).
    pub fn row(p: Props) bool {
        return p.get(.dir) == 1;
    }
};

/// `base`, or `pick` when its alpha byte is not 0.
pub fn orBase(pick: Color, base: Color) Color {
    return if (pick.a != 0) pick else base;
}

/// A disabled row's colour: alpha × `DISABLED_ALPHA` / 256.
pub fn dimmed(c: Color) Color {
    var out = c;
    out.a = @intCast(@as(u32, c.a) * DISABLED_ALPHA / 256);
    assert(out.a <= c.a);
    return out;
}

/// The frame of a container: fill `bg`, border, radius ≤ 255, margins `pad` × `pad-y` ≤ 127,
/// children along `dir` with `gap`; sized in its parent by `size` (`sized`).
pub fn frame(p: Props) Style {
    const pad = @min(p.px(.pad), 127);
    const pad_y = @min(p.px(.@"pad-y"), 127);
    const s: Style = .{
        .dir = if (p.row()) .x else .y,
        .pad = .{ pad, pad_y, pad, pad_y },
        .gap = p.px(.gap),
        .fill = p.color(.bg),
        .border = p.px(.border),
        .border_color = p.color(.@"border-color"),
        .radius = @min(p.px(.radius), 255),
        .cross = if (p.row() and p.get(.stretch) == 0) .center else .start,
    };
    assert(s.pad[0] <= 127);
    assert(s.pad[1] <= 127);
    return s;
}

/// Where a child sits: its parent lays children along x (`row`); it stretches them across.
pub const In = struct { row: bool, stretch: bool };

/// `s` sized in a parent laid out along `in.row`: `grow` takes that axis's free space,
/// a fixed `width`/`height` wins on an axis that does not grow, `min-width` is a minimum, and
/// a column parent (or a row parent with `stretch`) stretches the child across.
pub fn sized(s: Style, p: Props, in: In) Style {
    var out = s;
    const main: usize = if (in.row) 0 else 1;
    const cross: usize = 1 - main;
    const fixed = [2]u32{ p.get(.width), p.get(.height) };
    for (0..2) |a| {
        if (fixed[a] != 0) out.size[a] = .px(@floatFromInt(fixed[a]));
    }
    const grow = p.get(.grow);
    if (grow != 0) {
        out.size[main] = .grow(@floatFromInt(grow));
        // A growing box also gives way when its rows are taller than the room: a pane stays
        // inside its dock and a list inside its dialog, and the scroll pane inside scrolls.
        out.shrink = true;
    }
    if (in.stretch and fixed[cross] == 0) out.size[cross] = .fill;
    out.min[0] = @max(out.min[0], p.px(.@"min-width"));
    assert(out.min[1] >= 0);
    return out;
}

/// The text style of a row: size `font` (else 13), colour `fg` (state pick done by the caller).
pub fn text(p: Props, fg: Color) TextStyle {
    const font: lcgf.types.Font = switch (p.get(.face)) { // `ui.kinds.FACES`
        1 => BOLD,
        3 => MONO,
        else => .default,
    };
    const ts: TextStyle = .{ .px = p.fontPx(), .color = fg, .font = font };
    assert(ts.px > 0);
    return ts;
}

test "props resolve class over kind over *, lengths and colours convert" {
    const t = std.testing;
    const gpa = t.allocator;
    var strings: ui.Strings = .{};
    defer strings.deinit(gpa);
    var c: ui.Contribution = .{};
    defer c.deinit(gpa);
    var rej: std.ArrayList(ui.Reject) = .empty;
    defer rej.deinit(gpa);
    const src =
        \\style *
        \\  fg 102030
        \\style button
        \\  pad 5
        \\  height 24
        \\style big
        \\  font 20
        \\  bg ff000080
        \\node w window
        \\node b button
        \\  parent w
        \\  style big
        \\
    ;
    try ui.records.parse(gpa, &strings, src, &c, &rej);
    try t.expectEqual(@as(usize, 0), rej.items.len);
    var tables = try ui.compose(gpa, &strings, &c, &.{}, false);
    defer tables.deinit(gpa);
    const b = tables.nodes.find(try strings.intern(gpa, "b")).?;
    const p = Props.of(&tables, b);
    try t.expectEqual(@as(f32, 20), p.fontPx());
    try t.expectEqual(Color.rgba(255, 0, 0, 0x80), p.color(.bg));
    try t.expectEqual(Color.rgb(0x10, 0x20, 0x30), p.color(.fg));
    const s = sized(frame(p), p, .{ .row = true, .stretch = false });
    try t.expectEqual(Size.px(24), s.size[1]);
    try t.expectEqual([4]f32{ 5, 0, 5, 0 }, s.pad);
    try t.expectEqual(Color.rgba(1, 2, 3, 0), dimmed(Color.rgba(1, 2, 3, 1)));
    try t.expectEqual(Color.rgb(9, 9, 9), orBase(.transparent, .rgb(9, 9, 9)));
}
