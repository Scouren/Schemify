//! The project trust dialog's rows: the title
//! (`This project runs <init> and loads <n> plugin(s). Trust it?`, or the dialog's note while it
//! downloads or says why it stays) and one row per package: name, source, grants, and whether it
//! downloads. Written only while the dialog is open on a question. Pure: tables in, records out;
//! the only error is the writer's.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const editor = @import("../../interactor/commands/editor.zig");
const rec = @import("records.zig");
const Editor = editor.Editor;

/// Appends the dialog's title and package rows to `w` (nothing unless the trust dialog is
/// open on a question).
pub fn contribute(w: *Writer, e: *const Editor) Writer.Error!void {
    const note = switch (e.dialogs.open) {
        .plugins => |p| p.note,
        else => return,
    };
    const init = e.trust.init orelse return;
    try w.writeAll("set core.trust.title label ");
    if (note.len > 0) {
        try rec.quote(w, note);
    } else {
        try w.writeAll("\"This project runs ");
        try rec.escape(w, init.rel);
        try w.print(" and loads {d} plugin(s). Trust it?\"", .{init.specs.len});
    }
    try w.writeByte('\n');
    for (init.rows, 0..) |row, i| {
        try w.print("node core.trust.row.{d} label\n  parent core.trust.list\n", .{i});
        try rec.attr(w, "label", row);
        try rec.attr(w, "style", "core.row");
    }
    assert(w.end > 0);
}
