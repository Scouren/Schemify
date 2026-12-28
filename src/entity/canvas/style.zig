//! `LineStyle`: a primitive's stroke weight, dash and fill packed in one byte. Bits 0-1 hold
//! `weight - 1`, bits 2-5 the dash, bit 6 the fill; bit 7 is never set by a constructor, and every
//! appender asserts it is clear. The byte is what an LCGF instance carries as its style bits.

const std = @import("std");
const assert = std.debug.assert;

const FILL: u8 = 1 << 6;
/// The bits `new` and `filled` may set: weight, dash, fill.
const PACKED: u8 = 0b0111_1111;

/// Weight and dash are screen terms: a stroke is `weight` x its layer's `Palette.width`
/// logical px, a dash `n` draws dashes and gaps of `2n` logical px, at every zoom. `.plain`
/// (weight 1, solid, filled only if its layer fills) is the zero byte.
pub const LineStyle = enum(u8) {
    plain = 0,
    _,

    /// Heaviest weight.
    pub const WEIGHT_MAX: u8 = 4;
    /// Longest dash.
    pub const DASH_MAX: u8 = 15;

    comptime {
        assert(WEIGHT_MAX - 1 <= 0b11);
        assert(DASH_MAX <= 0b1111);
        assert(FILL & PACKED == FILL);
        assert(@sizeOf(LineStyle) == 1);
    }

    /// The style of weight `weight` clamped to `[1, WEIGHT_MAX]` and dash `dash` (0 solid)
    /// clamped to `DASH_MAX`: files store any number and the renderer draws the nearest.
    pub fn new(weight_in: u8, dash_in: u8) LineStyle {
        const w: u8 = std.math.clamp(weight_in, 1, WEIGHT_MAX) - 1;
        const d: u8 = @min(dash_in, DASH_MAX);
        const style: LineStyle = @fromBackingInt(@intCast(w | (d << 2)));
        assert(style.weight() == w + 1);
        assert(style.dash() == d);
        assert(!style.fills());
        return style;
    }

    /// Stroke weight, `[1, WEIGHT_MAX]`, in multiples of the layer width.
    pub fn weight(s: LineStyle) u8 {
        const w = (@backingInt(s) & 3) + 1;
        assert(w <= WEIGHT_MAX);
        return w;
    }

    /// Dash, `[0, DASH_MAX]`; 0 is solid.
    pub fn dash(s: LineStyle) u8 {
        const d = (@backingInt(s) >> 2) & 15;
        assert(d <= DASH_MAX);
        return d;
    }

    /// This style, also filling a closed shape (rect, full circle, polygon) in its layer's
    /// colour whatever the layer's `Palette.fill` bit says; an open shape ignores it.
    pub fn filled(s: LineStyle) LineStyle {
        const f: LineStyle = @fromBackingInt(@intCast(@backingInt(s) | FILL));
        assert(f.fills());
        return f;
    }

    /// True when `filled` was applied.
    pub fn fills(s: LineStyle) bool {
        return @backingInt(s) & FILL != 0;
    }

    /// Whether only the bits a constructor sets are set (bit 7 is unused).
    pub fn isPacked(s: LineStyle) bool {
        return @backingInt(s) & ~PACKED == 0;
    }
};

test "line style packs and clamps" {
    var w: u8 = 0;
    while (w <= 8) : (w += 1) {
        var d: u8 = 0;
        while (d <= 20) : (d += 1) {
            const s = LineStyle.new(w, d);
            try std.testing.expectEqual(std.math.clamp(w, 1, 4), s.weight());
            try std.testing.expectEqual(@min(d, 15), s.dash());
            try std.testing.expect(!s.fills());
            const f = s.filled();
            try std.testing.expect(f.fills());
            try std.testing.expectEqual(s.weight(), f.weight());
            try std.testing.expectEqual(s.dash(), f.dash());
            try std.testing.expect(f.isPacked());
        }
    }
    try std.testing.expectEqual(LineStyle.plain, LineStyle.new(1, 0));
}

test "an unpacked style is refused" {
    // The appenders assert `isPacked`; Zig cannot catch the assert, so the predicate is pinned.
    const bad: LineStyle = @fromBackingInt(@intCast(0x80));
    try std.testing.expect(!bad.isPacked());
    try std.testing.expect(LineStyle.plain.isPacked());
}
