//! The command palette overlay's records: the search value, the count label, and one
//! `dialog.palette.row.<i>` item per ranked entry under `dialog.palette.list` (which draws the ones
//! in sight), running `palette.run.<i>`, with the `palette-*` classes a theme restyles. The entries
//! and their rank are `entity/panes/palette.zig`'s, made when the palette opens and per keystroke.
//! Pure.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const panes = @import("../../entity/panes/panes.zig");
const rec = @import("records.zig");

/// Appends the open palette's records (call only while the palette dialog is open).
pub fn contribute(w: *Writer, p: *const panes.palette.Palette) Writer.Error!void {
    const ranked = p.ranked.items;
    assert(ranked.len <= p.list.len);
    try w.writeAll("set dialog.palette.search value ");
    try rec.quote(w, p.query.items);
    try w.writeAll("\nset dialog.palette.count label \"");
    if (ranked.len < p.list.len) try w.print("{d} of ", .{ranked.len});
    try w.print("{d} commands\"\n", .{p.list.len});
    for (ranked, 0..) |i, row| {
        const e = p.list[i];
        try w.print("node dialog.palette.row.{d} item\n", .{row});
        try w.writeAll("  parent dialog.palette.list\n  label ");
        try rec.quote(w, e.title);
        try w.writeAll("\n  accel ");
        try rec.quote(w, e.key);
        try w.print("\n  command palette.run.{d}\n  style palette-row\n", .{row});
    }
    if (ranked.len == 0) {
        try w.writeAll("node dialog.palette.none label\n  parent dialog.palette.list\n" ++
            "  label \"No command matches\"\n  style palette-empty\n");
    }
    assert(w.buffer[w.end - 1] == '\n');
}
