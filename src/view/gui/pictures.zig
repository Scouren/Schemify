//! The pictures `prose` nodes show: PNGs decoded once per key into the window's extra images, slot
//! k the host's texture `FIRST + k` (after the white texture and the icon atlas).
//!
//! A key is what an image line names: a project-relative path on the docs page, a store
//! media key (`store:media:<sha256>`) on a store page. The host hands each key's bytes to
//! `put` once (`wanted` lists the keys the composed prose names that were not tried); a key
//! whose bytes are missing, too large or not a PNG is remembered as refused and never tried
//! again. Drawing only reads (`get`). Pixels are the caller's `gpa`, freed by `deinit`.
// ponytail: a slot is never given back, so a session that shows more than `SLOTS` distinct
// pictures shows the later ones as their alt text; evicting the least recently drawn lifts it.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const lcgf = @import("lcgf");
const lcgf_app = @import("lcgf_app");
const ui = @import("../../entity/ui/ui.zig");
const md = @import("../../entity/markdown/markdown.zig");

/// Pictures held at once: the window's images less the icon atlas, with room to spare.
pub const SLOTS = 48;
/// Keys remembered (placed or refused).
pub const KEYS_MAX = 256;
/// The texture of slot 0: after the white texture (0) and the icon atlas (1).
const FIRST = 2;
/// The largest side decoded, px (the spec's header check).
const SIDE_MAX = 4096;
/// The largest file decoded, bytes.
const BYTES_MAX = 16 << 20;

comptime {
    assert(1 + SLOTS <= lcgf_app.images_max);
}

/// A placed picture: its texture and size, px.
const Pic = struct { texture: lcgf.types.Texture, size: [2]f32 };

/// The decoded pictures and the keys tried.
pub const Pictures = struct {
    key: [KEYS_MAX]u64 = undefined,
    /// Key k's slot; null: refused.
    slot: [KEYS_MAX]?u8 = undefined,
    keys: u32 = 0,
    pixels: [SLOTS][]u32 = undefined,
    size: [SLOTS][2]u32 = undefined,
    len: u32 = 0,

    /// Frees every slot's pixels.
    pub fn deinit(p: *Pictures, gpa: Allocator) void {
        for (p.pixels[0..p.len]) |px| gpa.free(px);
        p.* = .{};
    }

    /// Whether `key` was handed to `put` already.
    pub fn tried(p: *const Pictures, key: []const u8) bool {
        return p.find(key) != null;
    }

    fn find(p: *const Pictures, key: []const u8) ?usize {
        const h = std.hash.Wyhash.hash(0, key);
        return std.mem.indexOfScalar(u64, p.key[0..p.keys], h);
    }

    /// Decodes `png` (null: the key's bytes could not be read) as picture `key`; refused
    /// when it is no PNG, too large, or no slot or key row is left. Tried keys are ignored.
    pub fn put(
        p: *Pictures,
        gpa: Allocator,
        key: []const u8,
        png: ?[]const u8,
    ) Allocator.Error!void {
        assert(p.len <= SLOTS);
        if (p.tried(key) or p.keys == KEYS_MAX) return;
        const k = p.keys;
        p.key[k] = std.hash.Wyhash.hash(0, key);
        p.slot[k] = null;
        p.keys += 1;
        const bytes = png orelse return;
        if (p.len == SLOTS or bytes.len > BYTES_MAX) return;
        const pixels = try decode(gpa, bytes) orelse return;
        p.pixels[p.len] = pixels.px;
        p.size[p.len] = pixels.size;
        p.slot[k] = @intCast(p.len);
        p.len += 1;
        assert(p.find(key) == k);
    }

    /// Picture `key`, null when it is not placed (not tried yet, or refused).
    pub fn get(p: *const Pictures, key: []const u8) ?Pic {
        const k = p.find(key) orelse return null;
        const s = p.slot[k] orelse return null;
        const sz = p.size[s];
        return .{
            .texture = @fromBackingInt(@as(u16, FIRST) + s),
            .size = .{ @floatFromInt(sz[0]), @floatFromInt(sz[1]) },
        };
    }

    /// The window's images: `icons` (texture 1), then every placed picture, in `out`.
    pub fn images(
        p: *const Pictures,
        out: *[1 + SLOTS]lcgf_app.Image,
        icons: lcgf_app.Image,
    ) []const lcgf_app.Image {
        out[0] = icons;
        for (0..p.len) |s| out[1 + s] = .{ .pixels = p.pixels[s], .size = p.size[s] };
        assert(p.len <= SLOTS);
        return out[0 .. 1 + p.len];
    }

    /// The image keys the composed `prose` nodes name (an image alone on its line) that were
    /// not tried, in node order, cut at `out.len`; a store media key only when `store`.
    pub fn wanted(
        p: *const Pictures,
        t: *const ui.UiTables,
        s: *const ui.Strings,
        out: [][]const u8,
    ) [][]const u8 {
        var n: usize = 0;
        const kinds = t.nodes.items(.kind);
        const values = t.nodes.prop(.value);
        for (kinds, values) |kind, v| {
            if (kind != .prose or v == .none) continue;
            var lines = std.mem.splitScalar(u8, s.get(v), '\n');
            while (lines.next()) |line| {
                const im = md.imageLine(std.mem.trim(u8, line, " \t\r")) orelse continue;
                if (n == out.len) return out[0..n];
                if (p.tried(im.path)) continue;
                for (out[0..n]) |o| {
                    if (std.mem.eql(u8, o, im.path)) break;
                } else {
                    out[n] = im.path;
                    n += 1;
                }
            }
        }
        assert(n <= out.len);
        return out[0..n];
    }
};

const Decoded = struct { px: []u32, size: [2]u32 };

/// `png` as straight RGBA8 texels (LCGF's image rows: red in the low byte); null when it is
/// not a PNG this decoder reads or a side is over `SIDE_MAX`.
fn decode(gpa: Allocator, png: []const u8) Allocator.Error!?Decoded {
    const info = lcgf.png.info(png) catch return null;
    if (info.w == 0 or info.h == 0 or info.w > SIDE_MAX or info.h > SIDE_MAX) return null;
    const px = try gpa.alloc(u32, @as(usize, info.w) * info.h);
    errdefer gpa.free(px);
    const scratch = try gpa.alloc(u8, info.scratchBytes());
    defer gpa.free(scratch);
    const bytes = std.mem.sliceAsBytes(px);
    assert(bytes.len == info.pixelBytes());
    _ = lcgf.png.decode(png, bytes, scratch) catch {
        gpa.free(px);
        return null;
    };
    // The decoder premultiplies; the renderers sample straight alpha.
    var i: usize = 0;
    while (i < bytes.len) : (i += 4) {
        const a: u32 = bytes[i + 3];
        if (a == 0 or a == 255) continue;
        for (bytes[i..][0..3]) |*c| c.* = @intCast(@min(255, (@as(u32, c.*) * 255 + a / 2) / a));
    }
    return .{ .px = px, .size = .{ info.w, info.h } };
}

test "pictures: a PNG is placed once, a bad one refused and remembered" {
    const gpa = std.testing.allocator;
    var p: Pictures = .{};
    defer p.deinit(gpa);
    // A 2x1 PNG: one opaque red pixel, one half-transparent white one.
    const raw = [_]u8{ 0, 255, 0, 0, 255, 255, 255, 255, 128 }; // filter byte, then RGBA
    const png = try lcgf.png.encodeForTest(gpa, 2, 1, 8, .rgba, false, &.{}, &raw);
    defer gpa.free(png);
    try p.put(gpa, "a.png", png);
    try p.put(gpa, "bad.png", "not a png");
    try p.put(gpa, "gone.png", null);
    const pic = p.get("a.png").?;
    try std.testing.expectEqual(@as(u16, FIRST), @backingInt(pic.texture));
    try std.testing.expectEqual([2]f32{ 2, 1 }, pic.size);
    try std.testing.expectEqual(@as(u32, 0xff0000ff), p.pixels[0][0]);
    try std.testing.expectEqual(@as(u32, 0x80ffffff), p.pixels[0][1]); // straight again
    try std.testing.expect(p.get("bad.png") == null and p.tried("bad.png"));
    try std.testing.expect(p.get("gone.png") == null and p.tried("gone.png"));
    try std.testing.expect(!p.tried("new.png"));
    var out: [1 + SLOTS]lcgf_app.Image = undefined;
    try std.testing.expectEqual(@as(usize, 2), p.images(&out, .{ .size = .{ 1, 1 } }).len);
}
