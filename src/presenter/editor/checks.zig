//! The Checks pane as ui records: a bar with the counts and a close button, an empty-state line,
//! then one clickable row per finding (`checks.row.<i>`, a button running `checks.pick`, styled by
//! severity) of the active document, up to `ROWS_MAX`: the list is windowed (`gui.ui.WINDOWED`),
//! the view builds the rows on screen. The rows are `e.elab.checks` (the elab owner's findings
//! table).
//!
//! The text is kept in a `Cache` keyed by that table's `epoch`: while the epoch holds,
//! a recompose copies the kept text and reads no row (idle at zero). Pure: tables in,
//! records out; the only errors are the writer's and the allocator's.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const editor = @import("../../interactor/commands/editor.zig");
const rec = @import("records.zig");
const Editor = editor.Editor;

/// A presenter's error: the writer's or the allocator's.
pub const Error = Writer.Error || Allocator.Error;
/// Rows listed at most: the UI's record tables hold 65,534 nodes in all (`ui.NodeIx` is a u16).
pub const ROWS_MAX = 50_000;

/// The last pane text and the table epoch it was built for.
pub const Cache = struct {
    epoch: ?u32 = null,
    text: std.ArrayList(u8) = .empty,
    /// How many times the text was built (a test reads it).
    builds: u32 = 0,

    /// Frees the text.
    pub fn deinit(c: *Cache, gpa: Allocator) void {
        assert(c.epoch != null or c.text.items.len == 0);
        c.text.deinit(gpa);
        c.* = undefined;
    }
};

/// Appends `checks.pane` to `w`, from `cache` while the findings table's epoch holds.
pub fn contribute(w: *Writer, cache: *Cache, gpa: Allocator, e: *const Editor) Error!void {
    const c = &e.elab.checks;
    if (cache.epoch != c.epoch) {
        cache.text.clearRetainingCapacity();
        var out: Writer.Allocating = .fromArrayList(gpa, &cache.text);
        defer cache.text = out.toArrayList();
        cache.epoch = null;
        try build(&out.writer, gpa, e);
        cache.epoch = c.epoch;
        cache.builds += 1;
    }
    try w.writeAll(cache.text.items);
    assert(cache.epoch == c.epoch);
}

fn build(w: *Writer, gpa: Allocator, e: *const Editor) Error!void {
    const c = &e.elab.checks;
    const n = c.len();
    const start = w.end;
    try rec.panel(w, "checks.pane", "dock.bottom", "dock-pane");
    try rec.panel(w, "checks.bar", "checks.pane", "bottom-bar");
    try rec.node(w, "checks.title", "label", "checks.bar");
    try w.print("  label \"Checks: {d} error(s), {d} warning(s), {d} row(s)\"\n", .{
        c.count(.err), c.count(.warning), n,
    });
    try rec.attr(w, "style", "bottom-title");
    try rec.node(w, "checks.close", "button", "checks.bar");
    try rec.attr(w, "label", "Close");
    try rec.attr(w, "command", "view.checks");
    try rec.attr(w, "icon", "M4 4 L12 12 M12 4 L4 12");
    try rec.attr(w, "style", "settings-x");
    try rec.node(w, "checks.list", "scroll", "checks.pane");
    try rec.attr(w, "style", "bottom-list"); // windowed by the view (`gui.ui.WINDOWED`)
    if (n == 0) {
        try rec.node(w, "checks.empty", "label", "checks.list");
        try rec.attr(w, "label", if (c.doc == null) "No cell checked" else "No violations");
        try rec.attr(w, "style", "check-info");
    }
    var line: Writer.Allocating = .init(gpa);
    defer line.deinit();
    for (0..@min(n, ROWS_MAX)) |i| {
        line.clearRetainingCapacity();
        try editor.checks_cmd.line(&line.writer, e, i);
        try w.print("node checks.row.{d} button\n  parent checks.list\n", .{i});
        try rec.attr(w, "label", line.written());
        try rec.attr(w, "command", "checks.pick");
        try rec.attr(w, "style", switch (c.code.items[i].severity()) {
            .err => "check-error",
            .warning => "check-warning",
            .info => "check-info",
        });
    }
    if (n > ROWS_MAX) {
        try rec.node(w, "checks.more", "label", "checks.list");
        line.clearRetainingCapacity();
        try line.writer.print("… {d} more", .{n - ROWS_MAX});
        try rec.attr(w, "label", line.written());
    }
    assert(w.end > start);
}
