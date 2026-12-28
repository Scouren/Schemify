//! The viewer's capacities and its small per-row value types: pane properties, trace strokes and
//! colours, the cursor pair. Owns no tables. Every `PaneProps` row the viewer holds is `valid()`.

const std = @import("std");
const assert = std.debug.assert;

/// Most stacked panes in one viewer.
pub const max_panes = 16;
/// Most traces in one viewer.
pub const max_traces = 64;
/// Most datasets in one viewer (indices are `u8`).
pub const max_datasets = 256;
/// Most histogram bins in one pane.
pub const max_bins: u16 = 1024;
/// Most bits in one bus trace, so a bus value is an exact `u32`.
pub const max_bus_bits = 32;

/// Trace colours, assigned in order to new traces (RGBA8, readable on black).
pub const trace_colors = [8]u32{
    0xffd8_3cff, // yellow
    0x3ce6_ffff, // cyan
    0xff50_50ff, // red
    0x6cff_5cff, // green
    0xff9f_1aff, // orange
    0xc08c_ffff, // violet
    0x4d94_ffff, // blue
    0xff70_c8ff, // pink
};

/// The colour picker's swatches: `trace_colors`, then eight more.
pub const palette: [16]u32 = trace_colors ++ [8]u32{
    0xffff_ffff, // white
    0xa0a0_a0ff, // grey
    0x00b0_90ff, // teal
    0xb8e0_40ff, // lime
    0xd8b0_80ff, // tan
    0x9090_ffff, // periwinkle
    0xff40_80ff, // rose
    0x40c0_ffff, // sky
};

/// How a trace is stroked.
pub const LineStyle = enum(u8) {
    thin = 0,
    bold = 1,

    /// Stroke width in logical pixels.
    pub fn width(s: LineStyle) f64 {
        assert(@backingInt(s) <= 1);
        const w: f64 = if (s == .thin) 1.0 else 2.0;
        assert(w >= 1.0);
        return w;
    }
};

/// A pair of cursors (vertical, shared by locked panes; or one pane's horizontal ones). The
/// value indexes the `[2]f64` cursor arrays.
pub const Cursor = enum(u8) { a = 0, b = 1 };

/// How a pane draws its traces.
pub const PaneMode = enum(u8) { analog = 0, digital = 1, histogram = 2 };

/// How bus values and digital readouts are printed.
pub const Radix = enum(u8) {
    hex = 0,
    dec = 1,

    /// Longest text `format` writes (`0xffffffff`, `4294967295`).
    pub const text_max = 10;

    /// The text of bus value `v`: `0x1f` or `31`.
    pub fn format(r: Radix, buf: *[text_max]u8, v: u32) []const u8 {
        const s = switch (r) {
            // tidy: allow(swallowed-error) 10 bytes hold every u32
            .hex => std.fmt.bufPrint(buf, "0x{x}", .{v}) catch unreachable,
            // tidy: allow(swallowed-error) 10 bytes hold every u32
            .dec => std.fmt.bufPrint(buf, "{d}", .{v}) catch unreachable,
        };
        assert(s.len > 0);
        assert(s.len <= text_max);
        return s;
    }
};

/// One pane's properties, set together by `Request.set_pane`.
pub const PaneProps = struct {
    /// Logic threshold in y data units: `y >= threshold` is 1. Finite.
    threshold: f64 = 0.5,
    /// The one sweep step shown (dataset tracking); null shows every step. A step past the
    /// trace's last shows none.
    step: ?u32 = null,
    /// Histogram bins, `2..=max_bins`.
    bins: u16 = 32,
    mode: PaneMode = .analog,
    radix: Radix = .hex,
    /// Shows the shared x axis (false: its own; a histogram always uses its own).
    locked: bool = true,

    /// Inside the domains of spec
    pub fn valid(p: PaneProps) bool {
        const ok = std.math.isFinite(p.threshold) and p.bins >= 2 and p.bins <= max_bins;
        assert(!ok or p.bins >= 2);
        return ok;
    }

    /// Uses the pane's own x axis rather than the shared one.
    pub fn ownX(p: PaneProps) bool {
        const own = !p.locked or p.mode == .histogram;
        assert(p.mode != .histogram or own);
        return own;
    }

    /// Field-wise equality (`threshold` by value, as Rust's `PartialEq`).
    pub fn eql(a: PaneProps, b: PaneProps) bool {
        assert(b.bins > 0 or !b.valid());
        assert(a.bins > 0 or !a.valid());
        return a.threshold == b.threshold and std.meta.eql(a.step, b.step) and
            a.bins == b.bins and a.mode == b.mode and a.radix == b.radix and a.locked == b.locked;
    }
};

comptime {
    assert(max_traces <= 256);
    assert(max_panes <= 256);
    assert(max_datasets <= 256);
    assert(max_bus_bits <= 32);
    assert(max_bins >= 2);
    assert(@sizeOf(PaneProps) == 24);
}

test "defaults are valid and domains close" {
    const d: PaneProps = .{};
    try std.testing.expect(d.valid() and !d.ownX());
    var p = d;
    p.bins = 2;
    try std.testing.expect(p.valid());
    p.bins = max_bins;
    try std.testing.expect(p.valid());
    p.bins = 1;
    try std.testing.expect(!p.valid());
    p = d;
    p.threshold = std.math.nan(f64);
    try std.testing.expect(!p.valid());
    p = d;
    p.mode = .histogram;
    try std.testing.expect(p.ownX());
    p = d;
    p.locked = false;
    try std.testing.expect(p.ownX());
}

test "radix text and palette order" {
    var b: [Radix.text_max]u8 = undefined;
    try std.testing.expectEqualStrings("0x1f", Radix.hex.format(&b, 31));
    try std.testing.expectEqualStrings("31", Radix.dec.format(&b, 31));
    try std.testing.expectEqualStrings("0xffffffff", Radix.hex.format(&b, 0xffff_ffff));
    try std.testing.expectEqualSlices(u32, &trace_colors, palette[0..8]);
    try std.testing.expectEqual(@as(f64, 1.0), LineStyle.thin.width());
    try std.testing.expectEqual(@as(f64, 2.0), LineStyle.bold.width());
}
