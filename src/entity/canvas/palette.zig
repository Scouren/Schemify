//! How rows are coloured: the per-layer `Palette` (what LCGF's per-layer palette uniform is filled
//! from), the built-in xschem dark scheme, and the composition of a theme's canvas styles over it.
//! Layer numbering follows xschem's Layers menu for 0..21; `layer` names the scene's, the decor's
//! and the diff's above. Nothing here fails or allocates.

const std = @import("std");
const assert = std.debug.assert;

const LAYERS = @import("canvas.zig").LAYERS;

/// Per-layer drawing style: one entry per layer.
pub const Palette = struct {
    /// Stroke, fill and text colour per layer, `0xRRGGBBAA`; alpha 0 hides the layer.
    color: [LAYERS]u32,
    /// Stroke width per layer, logical px.
    width: [LAYERS]f32,
    /// Bit `l` set: closed shapes on layer `l` also fill.
    fill: u64,
    /// Canvas background.
    background: u32,
    /// Grid dots.
    grid: u32,

    /// The xschem dark scheme as it appears on screen: pins (layer 5) fill, every width is
    /// 1 px, layers past 21 are grey.
    pub fn xschemDark() Palette {
        var color: [LAYERS]u32 = @splat(0x888888ff);
        color[0..XSCHEM_DARK.len].* = XSCHEM_DARK;
        const p: Palette = .{
            .color = color,
            .width = @splat(1.0),
            .fill = 1 << layer.PIN,
            .background = 0x000000ff,
            .grid = 0x707070ff,
        };
        for (p.color) |c| assert(c & 0xff == 0xff);
        return p;
    }

    /// The palette of a theme's canvas styles `s` (dark or light, already looked up by the
    /// caller): xschem dark under the numbered layers and the roles, then the scene's,
    /// decor's and diff's fixed layers. Returns the palette and the selection colour.
    pub fn themed(s: *const Styles) Themed {
        var p = xschemDark();
        var sel: u32 = 0xe0e0e0ff;
        for (s.layer, 0..) |c, l| if (c) |v| {
            p.color[l] = v;
        };
        if (s.grid) |c| p.grid = c;
        if (s.sel) |c| sel = c;
        for (s.role, ROLE_LAYERS) |c, l| if (c) |v| {
            p.color[l] = v;
        };
        if (s.role_grid) |c| p.grid = c;
        if (s.role_select) |c| sel = c;
        p.background = p.color[0];
        p.color[layer.JUNCTION] = p.color[1];
        p.color[layer.BUS] = p.color[1];
        p.color[layer.MISSING] = 0xff4040ff;
        p.color[layer.SEL] = sel;
        for (s.decor, DECOR) |c, d| {
            p.color[d.layer] = c orelse d.color;
            p.width[d.layer] = d.width;
        }
        for (s.diff, DIFF) |c, d| {
            p.color[d.layer] = (c orelse d.color) | 0xff;
            p.width[d.layer] = 1.5;
        }
        const del = p.color[layer.DIFF_DEL];
        const modified = p.color[layer.DIFF_MOD];
        p.color[layer.DIFF_DEL] = (del & ~@as(u32, 0xff)) | 0xa0;
        p.color[layer.DIFF_GHOST] = (del & ~@as(u32, 0xff)) | 0x88;
        p.color[layer.DIFF_NET] = (modified & ~@as(u32, 0xff)) | 0x50;
        p.width[layer.DIFF_NET] = 6.0;
        p.color[layer.TIP] = 0xf0f0f0ff;
        p.color[layer.TIP_BG] = 0x202024e8;
        p.width[layer.BUS] = 3.0;
        p.fill = (1 << layer.PIN) | (1 << layer.JUNCTION) | (1 << layer.TIP_BG);
        assert(p.color[layer.SEL] == sel);
        assert(p.background == p.color[0]);
        return .{ .palette = p, .sel = sel };
    }
};

/// `Palette.themed`'s answer.
const Themed = struct { palette: Palette, sel: u32 };

/// A theme's canvas colours for one of dark or light, each null when no style sets it. The caller
/// looks them up: `canvas.<theme>.<name>` for `layer`, `grid`, `sel` and `decor`; for `role*` and
/// `diff`, `canvas.<name>.light` (light only) else `canvas.<name>`.
pub const Styles = struct {
    /// `canvas.<theme>.0` .. `.21`.
    layer: [22]?u32 = @splat(null),
    grid: ?u32 = null,
    sel: ?u32 = null,
    /// Roles `bg`, `wire`, `text`, `symbol`, `pin` (layers 0, 1, 3, 4, 5).
    role: [5]?u32 = @splat(null),
    /// Role `grid`.
    role_grid: ?u32 = null,
    /// Role `select`.
    role_select: ?u32 = null,
    /// `hilite`, `error`, `warning`, `info`, `annot`.
    decor: [5]?u32 = @splat(null),
    /// Roles `diff.add`, `diff.del`, `diff.mod`.
    diff: [3]?u32 = @splat(null),
};

/// Layer numbers above xschem's 0..21 (all `< LAYERS`; 38 and 39 are unused).
pub const layer = struct {
    pub const BG: u8 = 0;
    pub const WIRE: u8 = 1;
    pub const GRID: u8 = 2;
    pub const TEXT: u8 = 3;
    pub const SYMBOL: u8 = 4;
    pub const PIN: u8 = 5;
    pub const JUNCTION: u8 = 22;
    pub const BUS: u8 = 23;
    pub const MISSING: u8 = 24;
    pub const SEL: u8 = 25;
    pub const HILITE: u8 = 26;
    pub const ERROR: u8 = 27;
    pub const WARN: u8 = 28;
    pub const INFO: u8 = 29;
    pub const ANNOT: u8 = 30;
    pub const DIFF_ADD: u8 = 31;
    pub const DIFF_DEL: u8 = 32;
    pub const DIFF_MOD: u8 = 33;
    pub const DIFF_GHOST: u8 = 34;
    pub const DIFF_NET: u8 = 35;
    pub const TIP: u8 = 36;
    pub const TIP_BG: u8 = 37;
};

/// The xschem dark scheme, layers 0..21.
const XSCHEM_DARK = [22]u32{
    0x000000ff, 0x00ccffff, 0x505050ff, 0xd0d0d0ff, 0x88dd00ff, 0xbb2200ff,
    0x00a0ffff, 0xff70ffff, 0xffff00ff, 0x00ff80ff, 0xff8000ff, 0x8080ffff,
    0xff4040ff, 0x40ffffff, 0xc0c000ff, 0xa040ffff, 0x40a040ff, 0xffa0a0ff,
    0xa0a0ffff, 0xe0e0e0ff, 0x80c0ffff, 0xffc040ff,
};

const ROLE_LAYERS = [5]u8{ layer.BG, layer.WIRE, layer.TEXT, layer.SYMBOL, layer.PIN };

const Default = struct { layer: u8, color: u32, width: f32 = 1.5 };

const DECOR = [5]Default{
    .{ .layer = layer.HILITE, .color = 0xff40ffff, .width = 4.0 },
    .{ .layer = layer.ERROR, .color = 0xff3030ff, .width = 2.0 },
    .{ .layer = layer.WARN, .color = 0xffb020ff, .width = 1.5 },
    .{ .layer = layer.INFO, .color = 0x60a0ffff, .width = 1.0 },
    .{ .layer = layer.ANNOT, .color = 0x40e0e0ff, .width = 1.0 },
};

const DIFF = [3]Default{
    .{ .layer = layer.DIFF_ADD, .color = 0x5fbf6aff },
    .{ .layer = layer.DIFF_DEL, .color = 0xe06c66ff },
    .{ .layer = layer.DIFF_MOD, .color = 0xe5a33aff },
};

comptime {
    assert(XSCHEM_DARK.len <= LAYERS);
    assert(layer.TIP_BG < LAYERS);
    assert(layer.SEL < LAYERS);
}

test "themed with no styles is xschem dark plus the fixed layers" {
    const t = Palette.themed(&.{});
    const dark = Palette.xschemDark();
    try std.testing.expectEqual(dark.color[1], t.palette.color[layer.BUS]);
    try std.testing.expectEqual(@as(u32, 0xe0e0e0ff), t.sel);
    try std.testing.expectEqual(@as(u32, 0xe06c66a0), t.palette.color[layer.DIFF_DEL]);
    try std.testing.expectEqual(@as(u32, 0xe5a33a50), t.palette.color[layer.DIFF_NET]);
}
