//! Drawing a cell from its netlist: the agent edits connectivity, cktImg redraws, and the redraw
//! comes back as the smallest op list on the cell's drawn records. Pure transforms, no I/O; the
//! harness's `netlist.read` and `netlist.stage` executors run them around one `c.place` job.
//!
//! Spine: `lines` (the cell as connectivity lines, patched and classified) → no topology
//! change: `diff.quickOps`, no layout → else `symbols` (the set and the manifest from the
//! cells' symbols) + `start` (a class and a strong `at` a device) → the engine (the
//! caller's job) → `placement.read` (Schemify geometry, every pin checked) → `diff.ops`.

pub const orient = @import("orient.zig");
pub const symbols = @import("symbols.zig");
pub const sheet = @import("sheet.zig");
pub const start = @import("start.zig");
pub const placement = @import("placement.zig");
pub const diff = @import("diff.zig");
pub const lines = @import("lines.zig");
pub const symbol_gen = @import("symbol_gen.zig");
pub const hints = @import("hints.zig");

test {
    const std = @import("std");
    inline for (.{ orient, symbols, sheet, start, placement, diff, lines, symbol_gen, hints }) |m| {
        std.testing.refAllDecls(m);
    }
    _ = @import("test/draw_test.zig");
}
