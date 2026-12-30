//! The diff bar under the canvas as ui records: while a visual diff is shown (`Editor.visual`), a
//! head with the label, the Before | After | Diff toggle, a staged edit's Accept file / Reject file
//! and the Changes (n) toggle, and with the list open one row per change (at most `LIST_MAX`) that
//! jumps to it, with Accept / Reject per object for a stage that may be split (an agent's stage is
//! accepted whole only). The `core.diff.*` nodes are the person's consent, so no plugin restyles
//! their commands. ASCII only (the bitmap font). Written only while a diff is shown. Pure: tables
//! in, records out.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const doc = @import("../../entity/doc/doc.zig");
const editor = @import("../../interactor/commands/editor.zig");
const rec = @import("records.zig");
const Editor = editor.Editor;
const visual = editor.visual_cmd;

/// A presenter's error: the writer's or the scratch arena's.
pub const Error = Writer.Error || std.mem.Allocator.Error;

/// Appends the bar to `w` while a diff is shown.
pub fn contribute(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    const v = &e.visual;
    assert(v.label.items.len < 1 << 16);
    const key = v.key orelse return;
    if (v.quiet()) return; // the status line says it
    try rec.node(w, "core.diff.bar", "toolbar", "canvas");
    const listed = v.list_open and v.diff.len() > 0;
    try rec.attr(w, "style", if (listed) "core.diff-bar-open" else "core.diff-bar");
    try rec.panel(w, "core.diff.head", "core.diff.bar", "core.diff-head");
    try rec.node(w, "core.diff.label", "label", "core.diff.head");
    const nothing = key == .saved and v.diff.len() == 0;
    const what = if (v.isStage()) "Staged:" else if (v.theirs()) "Changes" else "Compare:";
    const title = if (nothing)
        "No changes since the last save"
    else
        try std.fmt.allocPrint(a, "{s} {s}", .{ what, v.label.items });
    try rec.attr(w, "label", title);
    try rec.attr(w, "style", "core.label");
    if (nothing) return close(w);
    for ([_]visual.View{ .before, .after, .diff }) |view| {
        const id = try std.fmt.allocPrint(a, "core.diff.view.{t}", .{view});
        try rec.node(w, id, "button", "core.diff.head");
        const word = try std.fmt.allocPrint(a, "{t}", .{view});
        word[0] = std.ascii.toUpper(word[0]);
        try rec.attr(w, "label", word);
        const on = @intFromBool(v.view == view);
        try w.print("  command view.diff.{t}\n  checked {d}\n", .{ view, on });
        try rec.attr(w, "style", "core.button");
    }
    if (v.isStage()) {
        for ([_][3][]const u8{
            .{ "core.diff.reject", "Reject file", "edit.reject_staged" },
            .{ "core.diff.accept", "Accept file", "edit.accept_staged" },
        }) |b| {
            try rec.node(w, b[0], "button", "core.diff.head");
            try rec.attr(w, "label", b[1]);
            try w.print("  command {s}\n", .{b[2]});
            try rec.attr(w, "style", "core.button");
        }
    }
    try rec.node(w, "core.diff.changes", "button", "core.diff.head");
    try rec.attr(w, "label", try std.fmt.allocPrint(a, "Changes ({d})", .{v.diff.len()}));
    try w.print("  command diff.list\n  checked {d}\n", .{@intFromBool(v.list_open)});
    try rec.attr(w, "style", "core.button");
    if (key == .saved) try close(w);
    if (key == .compare and v.theirs()) for ([_][3][]const u8{
        .{ "core.diff.hide", "Hide the colours", "view.changes" },
        .{ "core.diff.close", "Close", "view.changes.bar" },
    }) |b| {
        try rec.node(w, b[0], "button", "core.diff.head");
        try rec.attr(w, "label", b[1]);
        try rec.attr(w, "command", b[2]);
        try rec.attr(w, "style", "core.button");
    };
    if (listed) try list(w, a, e, whole(e, key));
}

/// The button that ends the review of what changed since the last save.
fn close(w: *Writer) Error!void {
    try rec.node(w, "core.diff.close", "button", "core.diff.head");
    try rec.attr(w, "label", "Close review");
    try rec.attr(w, "command", "edit.review_saved");
    try rec.attr(w, "style", "core.button");
}

/// Whether the stage under review is taken whole only (an agent's), so it has no per-object
/// buttons; a comparison has none either.
fn whole(e: *const Editor, key: visual.Key) bool {
    const s = switch (key) {
        .stage => |s| s,
        .compare, .saved => return true,
    };
    for (doc.requests.stages(&e.project, s.doc)) |st| if (st.id == s.id) return st.atomic;
    return true;
}

fn list(w: *Writer, a: Allocator, e: *const Editor, atomic: bool) Error!void {
    const v = &e.visual;
    const d = &v.diff;
    assert(d.len() <= std.math.maxInt(u32));
    try rec.node(w, "core.diff.list", "scroll", "core.diff.bar");
    try rec.attr(w, "style", "core.diff-list");
    try @import("source_review.zig").write(w, a, d, v.view, v.source_page);
    for (0..@min(d.len(), visual.LIST_MAX)) |i| {
        const row = try std.fmt.allocPrint(a, "core.diff.row.{d}", .{i});
        try rec.panel(w, row, "core.diff.list", "core.diff-row");
        try rec.node(w, try std.fmt.allocPrint(a, "{s}.go", .{row}), "button", row);
        try rec.attr(w, "label", try visual.text.summary(a, d, i));
        try w.print("  command diff.jump.{d}\n", .{i});
        try rec.attr(w, "style", switch (d.change[i]) {
            .added => "core.diff-add",
            .removed => "core.diff-del",
            .modified, .moved => "core.diff-mod",
        });
        try rec.attr(w, "tooltip", try visual.text.tooltip(a, d, i));
        if (!v.isStage() or atomic) continue;
        for ([_][3][]const u8{ .{ "no", "Reject", "reject" }, .{ "ok", "Accept", "accept" } }) |b| {
            try rec.node(w, try std.fmt.allocPrint(a, "{s}.{s}", .{ row, b[0] }), "button", row);
            try rec.attr(w, "label", b[1]);
            try w.print("  command edit.{s}_change.{d}\n", .{ b[2], i });
            try rec.attr(w, "style", "core.button");
        }
    }
    if (d.len() > visual.LIST_MAX) {
        try rec.node(w, "core.diff.more", "label", "core.diff.list");
        const more = try std.fmt.allocPrint(a, ".. {d} more", .{d.len() - visual.LIST_MAX});
        try rec.attr(w, "label", more);
    }
}
