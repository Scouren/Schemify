//! The canvas tables every schematic picture is made of: `CanvasPrims` struct-of-arrays tables in
//! `i32` world milli-units, the one-byte `LineStyle`, the change log (`Log`, `Cursor`, `Delta`,
//! `Kill`) with its epoch stamp, the per-layer `Palette`, recolour `Marks` and the `PrimIndex`
//! grid. The camera is its own module (`camera`). No GPU, window, text or I/O: the scene fills
//! these headless and the presenter copies the `layer` (u8) and `style` (u8) columns straight into
//! LCGF instances. Only the producer writes a table; readers keep a `Cursor` per table. Allocators
//! are parameters, every failure is `error.OutOfMemory`, misuse is an assert.

const std = @import("std");
const assert = std.debug.assert;

const index = @import("index.zig");
const log = @import("log.zig");
const marks = @import("marks.zig");
const palette = @import("palette.zig");
const prims = @import("prims.zig");
const style = @import("style.zig");

/// The pan/zoom camera (re-exported: the scene's consumers name one module).
pub const camera = @import("../camera/camera.zig");

/// Palette layers: every layer index is below it, and `Palette.fill` keeps one bit per layer.
pub const LAYERS = 40;
/// The layer of a killed row: no palette layer, so nothing draws, lists or exports it.
pub const LAYER_DEAD: u8 = 255;

comptime {
    assert(LAYER_DEAD >= LAYERS);
    assert(LAYERS <= 64);
}

/// See `prims.CanvasPrims`.
pub const CanvasPrims = prims.CanvasPrims;
/// See `prims.Line`.
pub const Line = prims.Line;
/// See `prims.Arc`.
pub const Arc = prims.Arc;
/// See `prims.Text`.
pub const Text = prims.Text;
/// See `prims.Polys`.
pub const Polys = prims.Polys;
/// See `prims.Texts`.
pub const Texts = prims.Texts;
/// See `style.LineStyle`.
pub const LineStyle = style.LineStyle;
/// See `log.Table`.
pub const Table = log.Table;
/// See `log.Kill`.
pub const Kill = log.Kill;
/// See `log.Cursor`.
pub const Cursor = log.Cursor;
/// See `log.Delta`.
pub const Delta = log.Delta;
/// See `log.Span`.
pub const Span = log.Span;
/// See `log.KILLS_MAX`.
pub const KILLS_MAX = log.KILLS_MAX;
/// See `palette.Palette`.
pub const Palette = palette.Palette;
/// See `palette.Styles`.
pub const Styles = palette.Styles;
/// See `palette.layer`.
pub const layer = palette.layer;
/// See `marks.Marks`.
pub const Marks = marks.Marks;
/// See `marks.PrimKind`.
pub const PrimKind = marks.PrimKind;
/// See `index.PrimIndex`.
pub const PrimIndex = index.PrimIndex;
/// See `index.Rows`.
pub const Rows = index.Rows;

/// The points (or bytes) of chain `i` of a CSR table whose `end[i]` is one past its last.
pub fn chain(end: []const u32, i: usize) Span {
    assert(i < end.len);
    const start = if (i == 0) 0 else end[i - 1];
    assert(start <= end[i]);
    return .{ .start = start, .end = end[i] };
}

test "chain reads csr offsets" {
    const end = [_]u32{ 2, 2, 5 };
    try std.testing.expectEqual(Span{ .start = 0, .end = 2 }, chain(&end, 0));
    try std.testing.expectEqual(Span{ .start = 2, .end = 2 }, chain(&end, 1));
    try std.testing.expectEqual(Span{ .start = 2, .end = 5 }, chain(&end, 2));
}
