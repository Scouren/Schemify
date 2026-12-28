//! The command palette overlay's records: the search value, the count label, and one
//! `dialog.palette.row.<i>` item per ranked entry (≤ `ROWS`) under `dialog.palette.list`, running
//! `palette.run.<i>`, with the `palette-*` classes a theme restyles. The entries and their rank are
//! `entity/panes/palette.zig`'s, made when the palette opens and per keystroke. Pure.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const panes = @import("../../entity/panes/panes.zig");
const rec = @import("records.zig");

/// Rows drawn: each is a composed node, so the cap bounds the per-frame compose cost.
// ponytail: a fixed cap; the list scrolls and typing narrows it, as the chooser's does.
pub const ROWS = 60;

/// Appends the open palette's records (call only while the palette dialog is open).
pub fn contribute(w: *Writer, p: *const panes.palette.Palette) Writer.Error!void {
    const ranked = p.ranked.items;
    assert(ranked.len <= p.list.len);
    try w.writeAll("set dialog.palette.search value ");
    try rec.quote(w, p.query.items);
    const shown = @min(ranked.len, ROWS);
    try w.print("\nset dialog.palette.count label \"{d} of {d} commands\"\n", .{
        shown,
        p.list.len,
    });
    for (ranked[0..shown], 0..) |i, row| {
        const e = p.list[i];
        try w.print("node dialog.palette.row.{d} item\n", .{row});
        try w.writeAll("  parent dialog.palette.list\n  label ");
        try rec.quote(w, e.title);
        try w.writeAll("\n  accel ");
        try rec.quote(w, e.key);
        try w.writeAll("\n  tooltip ");
        try rec.quote(w, e.name);
        const style = if (row == 0) "palette-row-top" else "palette-row";
        try w.print("\n  command palette.run.{d}\n  style {s}\n", .{ row, style });
    }
    if (ranked.len == 0) {
        try w.writeAll("node dialog.palette.none label\n  parent dialog.palette.list\n" ++
            "  label \"No command matches\"\n  style palette-empty\n");
    }
    assert(w.buffer[w.end - 1] == '\n');
}
