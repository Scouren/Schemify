//! The view's icon atlas: every `icon` prop of the composed tables rasterised once
//! (`icon.raster`, the icon presenter) at `Icons.px` and packed into one 8-bit coverage texture,
//! `TEXTURE`, which the host binds as image 1 (`image`). A row draws its icon as one quad
//! sampling its cell, tinted with the row's text colour (`lcgf.widgets_icon`).
//!
//! Filled when the tables are composed (`fill`), read while drawing (`get`, no writes). Icons
//! are keyed by their text: a recompose re-rasterises nothing it already placed, but in another
//! size of the interface. A full atlas places nothing more (those rows show their labels).

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const lcgf_app = @import("lcgf_app");
const ui = @import("../../entity/ui/ui.zig");
const icon = @import("../../presenter/ui/icon.zig");

const Atlas = lcgf.paths.Atlas;
/// A placed icon: its texture, cell and size (LCGF's).
pub const Icon = lcgf.widgets_icon.Icon;

/// Icons are drawn at the icon box, 16 px, in an interface of its normal size, and at most at
/// three times that.
const PX = 16;
const PX_MAX = 3 * PX;
/// The host's texture of the atlas: image 1 (`image`), after the white texture.
pub const TEXTURE: lcgf.types.Texture = @fromBackingInt(1);
/// Atlas side, px: 900 icons of 17 × 17 (a pixel of gap each), 100 of the largest.
const SIDE = 512;
/// Icon texts kept (placed or refused).
const KEYS_MAX = 256;

/// The atlas, its keys and the raster scratch (about 0.7 MB).
pub const Icons = struct {
    pixels: [SIDE * SIDE]u8 = undefined,
    sky: [3][SIDE]u32 = undefined,
    atlas: Atlas = undefined,
    key: [KEYS_MAX]u64 = undefined,
    /// Where key `k`'s icon is (`Atlas.uv`); null when its text is not icon data.
    uv: [KEYS_MAX]?[4]f32 = undefined,
    len: u32 = 0,
    /// The side icons are placed at, px.
    px: u32 = PX,
    /// Moves with each icon placed, whatever the atlas held before.
    generation: u32 = 0,
    r: icon.Raster = .{},
    img: [PX_MAX * PX_MAX]u8 = undefined,

    /// An empty atlas, in place (`c` is large: keep it on the heap).
    pub fn init(c: *Icons) void {
        c.atlas = .init(SIDE, SIDE, &c.pixels, .{ .x = &c.sky[0], .y = &c.sky[1], .w = &c.sky[2] });
        c.len = 0;
    }

    /// Icons are drawn at `percent` of the icon box from now on: in another size than before all of
    /// them are placed again (`fill`).
    pub fn size(c: *Icons, percent: u32) void {
        const px = std.math.clamp((PX * percent + 50) / 100, 1, PX_MAX);
        if (px != c.px) c.init();
        c.px = px;
    }

    /// Rasterises every icon of `t` not placed yet, after the arrows every dropdown and cascade
    /// draws and the tick of a checked item (`row.zig`). O(nodes) lookups, a raster per new icon.
    pub fn fill(c: *Icons, t: *const ui.UiTables, s: *const ui.Strings) void {
        assert(c.atlas.w == SIDE);
        if (c.len == 0) for ([_][]const u8{ icon.CARET, icon.SHUT, icon.TICK }) |text| {
            c.add(text) catch return; // an empty atlas holds three icons
        };
        for (t.nodes.items(.icon)) |sym| {
            if (sym == .none) continue;
            const text = s.get(sym);
            if (c.find(text) != null) continue;
            if (c.len == KEYS_MAX) return;
            c.add(text) catch return; // full: the rest show their labels
        }
        assert(c.len <= KEYS_MAX);
    }

    /// Rasterises and places icon text `text` as key `len` (a refused text keeps no cell).
    fn add(c: *Icons, text: []const u8) error{AtlasFull}!void {
        assert(c.len < KEYS_MAX);
        const k = c.len;
        const px = c.px;
        const img = c.img[0 .. px * px];
        const ok = icon.raster(&c.r, text, px, img);
        const at = if (ok) lcgf.paths.place(&c.atlas, .{ .w = px, .h = px }, img) else null;
        if (ok and at == null) return error.AtlasFull;
        c.key[k] = std.hash.Wyhash.hash(0, text);
        c.uv[k] = if (at) |a| c.atlas.uv(a) else null;
        c.len = k + 1;
        c.generation +%= 1;
        assert(c.find(text) == k);
    }

    /// The icon of text `text` (an `icon` prop), null when it is not placed.
    pub fn get(c: *const Icons, text: []const u8) ?Icon {
        if (text.len == 0) return null;
        const k = c.find(text) orelse return null;
        const uv = c.uv[k] orelse return null;
        const side: f32 = @floatFromInt(c.px);
        return .{ .texture = TEXTURE, .uv = uv, .size = .{ side, side } };
    }

    fn find(c: *const Icons, text: []const u8) ?usize {
        const h = std.hash.Wyhash.hash(0, text);
        return std.mem.indexOfScalar(u64, c.key[0..c.len], h);
    }

    /// The atlas as the window's image 0 (8-bit coverage, white); a new `generation` has the window
    /// draw the nodes that show it again.
    pub fn image(c: *const Icons) lcgf_app.Image {
        return .{ .alpha = &c.pixels, .size = .{ SIDE, SIDE }, .generation = c.generation };
    }
};
