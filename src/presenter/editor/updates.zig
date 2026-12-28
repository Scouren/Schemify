//! The Updates dialog as ui records. The frame is `dialog.updates` in the default UI (title, three
//! lines, a Close button); this sets the lines from `Editor.update`: the running version, the
//! answer, and for an offer the release notes URL. ASCII only (the bitmap font). Written only while
//! the dialog is open. Pure: tables in, records out.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const editor = @import("../../interactor/commands/editor.zig");
const update = @import("../../entity/update/manifest.zig");
const rec = @import("records.zig");
const Editor = editor.Editor;
const update_cmd = editor.update_cmd;

/// Appends the dialog's values to `w` when it is open.
pub fn contribute(w: *Writer, e: *const Editor) Writer.Error!void {
    if (e.dialogs.open != .updates) return;
    const s = &e.update;
    try w.writeAll("set dialog.updates.version label ");
    try w.print("\"This build: Schemify {s}\"\n", .{update.running});
    try w.writeAll("set dialog.updates.status label ");
    try rec.quote(w, s.line.items);
    try w.writeAll("\nset dialog.updates.detail label ");
    try rec.quote(w, detail(s));
    try w.writeByte('\n');
    assert(w.end > 0);
}

/// The second line: what the answer means for the person.
fn detail(s: *const update_cmd.State) []const u8 {
    return switch (s.outcome) {
        .none, .checking => "",
        .offer, .current, .refused, .unsigned => s.detail.items,
    };
}
