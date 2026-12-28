//! Highlight -> compare schematics: the active document against another cell of the project, shown
//! as the visual diff with that cell as the older version. Objects only here are added, objects
//! only there are removed (drawn as ghosts), the rest that differs is modified. `compare_with`
//! picks the cell (the chooser's row) and `compare_toggle` takes the comparison away again; the
//! diff itself, its bar and its scene are `visual_cmd.zig`'s. `compare_swap` makes the compared
//! cell the active one and the previous document the reference. A cell that is not open is read by
//! the pump first. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ed = @import("editor.zig");
const visual_cmd = @import("visual_cmd.zig");
const opening = @import("opening.zig");
const Editor = ed.Editor;
const DocHandle = @import("../../entity/doc/doc.zig").open.DocHandle;

/// The plugin number of the person's own comparison (a plugin's are small numbers).
pub const OWN: u32 = std.math.maxInt(u32);

/// Compares the active document with indexed cell `row`: now when it is open, else once the
/// pump read it (`opening.openCell`).
pub fn compareWith(e: *Editor, row: u32) Allocator.Error!bool {
    const h, _ = e.active() orelse return false;
    assert(row < e.project.cells.rows.len);
    const other = e.project.openHandle(row) orelse {
        try opening.openCell(e, row, .{ .compare = h }, null); // the pump reads it, then `landed`
        return true;
    };
    return landed(e, h, other);
}

/// Compares document `h` with the open document `other` (read by the pump or already open).
pub fn landed(e: *Editor, h: DocHandle, other: DocHandle) Allocator.Error!bool {
    const p = &e.project;
    const stem = e.session.docs.name(other);
    if (e.project.doc(h) == null or e.project.doc(other) == null) return true;
    if (other.eql(h)) {
        try e.say("a cell compared with itself differs nowhere");
        return true;
    }
    const text = try p.doc(other).?.canonical(e.frame.allocator());
    const label = try std.fmt.allocPrint(e.frame.allocator(), "compared with {s}", .{stem});
    try visual_cmd.takeCompare(e, OWN, h, label, text);
    e.visual.peer = .{ h, other };
    try e.sayf("comparing with {s}", .{stem});
    return true;
}

/// Takes the person's comparison of the active document away; false when there is none.
pub fn drop(e: *Editor) Allocator.Error!bool {
    const h, _ = e.active() orelse return false;
    for (e.visual.compares.items) |c| if (c.plugin == OWN and c.doc.eql(h)) {
        try visual_cmd.takeCompare(e, OWN, h, "", "");
        e.visual.peer = null;
        try e.say("comparison off");
        return true;
    };
    return false;
}

/// Highlight -> Swap compare schematics: the compared cell becomes the active one, compared
/// with the document that was active.
pub fn swap(e: *Editor) Allocator.Error!bool {
    const h, _ = e.active() orelse return false;
    const peer = e.visual.peer orelse {
        try e.say("choose a cell to compare with first");
        return true;
    };
    if (!peer[0].eql(h)) {
        try e.say("choose a cell to compare with first");
        return true;
    }
    const other = peer[1];
    assert(!other.eql(h));
    const a = e.frame.allocator();
    const text = try (e.project.doc(h) orelse return true).canonical(a);
    if (e.project.doc(other) == null) {
        try e.say("the compared cell is closed");
        return true;
    }
    const label = try std.fmt.allocPrint(a, "compared with {s}", .{e.session.docs.name(h)});
    try visual_cmd.takeCompare(e, OWN, h, "", "");
    try opening.showOpened(e, other);
    try visual_cmd.takeCompare(e, OWN, other, label, text);
    e.visual.peer = .{ other, h };
    try e.sayf("comparing with {s}", .{e.session.docs.name(h)});
    return true;
}
