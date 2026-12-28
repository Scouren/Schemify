//! What the editor tells the plugins: the plugin command events the dispatcher queued
//! (`Out.events`), a `DocChanged` per applied edit (`Out.doc_changed`), the canvas tool's pointer
//! events (`Out.pointer`) and `SelectionChanged` (`Flags.sel_moved`). `take` encodes them into the
//! host's event table and empties the editor's rows; `discard` empties them when no plugin is
//! loaded, so the rows never pile up. `DocOpened` and `DocClosed` come from comparing the open
//! documents with the ids the last call saw (every way of opening or closing one is covered, and a
//! plugin loaded late hears nothing about documents already open); `Saved` is the editor's
//! `Out.saved` row.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../../abi/abi.zig");
const doc = @import("../../../entity/doc/doc.zig");
const plugin = @import("../plugin.zig");
const editor = @import("../../commands/editor.zig");
const snapshot = @import("snapshot.zig");

const Editor = editor.Editor;

/// The wire ids of the documents the last call saw open, and whether it saw any state yet.
pub const Docs = struct {
    ids: std.ArrayList(u32) = .empty,
    seen: bool = false,

    /// Frees the list.
    pub fn deinit(d: *Docs, gpa: Allocator) void {
        d.ids.deinit(gpa);
    }

    /// Replaces the saved ids with the open documents', returning `ids` before the swap in
    /// `was` (empty on the first call: nothing is news then).
    fn swap(d: *Docs, gpa: Allocator, e: *Editor, was: *std.ArrayList(u32)) Allocator.Error!void {
        var hs: std.ArrayList(doc.open.DocHandle) = .empty;
        try doc.open.handles(&e.project, e.frame.allocator(), &hs);
        std.mem.swap(std.ArrayList(u32), &d.ids, was);
        d.ids.clearRetainingCapacity();
        for (hs.items) |h| try d.ids.append(gpa, snapshot.idOf(h));
        if (!d.seen) try was.appendSlice(gpa, d.ids.items);
        d.seen = true;
        assert(d.ids.items.len == hs.items.len);
    }
};

/// `DocOpened` for each document `now` has and `was` lacks, `DocClosed` for the reverse.
fn openClose(
    gpa: Allocator,
    events: *plugin.PluginEvents,
    was: []const u32,
    now: []const u32,
) Allocator.Error!void {
    for (now) |id| {
        if (std.mem.indexOfScalar(u32, was, id) == null) {
            _ = try events.offer(gpa, null, &.{ .doc_opened = .{ .doc = id } });
        }
    }
    for (was) |id| {
        if (std.mem.indexOfScalar(u32, now, id) == null) {
            _ = try events.offer(gpa, null, &.{ .doc_closed = .{ .doc = id } });
        }
    }
}

/// Moves the editor's outgoing rows into `events`. A row the table refuses (full, or an
/// argument that is not one line of values) is dropped and said on the status line.
pub fn take(
    gpa: Allocator,
    e: *Editor,
    events: *plugin.PluginEvents,
    docs: *Docs,
) Allocator.Error!void {
    const out = &e.out;
    var was: std.ArrayList(u32) = .empty;
    try docs.swap(gpa, e, &was);
    defer was.deinit(gpa);
    try openClose(gpa, events, was.items, docs.ids.items);
    for (out.events.items) |c| {
        defer gpa.free(c.name);
        defer gpa.free(c.arg);
        const ev: abi.Event = .{ .command = .{ .name = c.name, .args = c.arg } };
        events.push(gpa, c.owner, &ev) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try e.sayf("{s}: the plugin command was not delivered ({t})", .{ c.name, err }),
        };
    }
    out.events.clearRetainingCapacity();
    for (out.doc_changed.items) |h| {
        const row = e.session.docs.row(h) orelse continue;
        const ev: abi.Event = .{ .doc_changed = .{
            .doc = snapshot.idOf(h),
            .epoch = e.session.docs.epoch.items[row],
        } };
        _ = try events.offer(gpa, null, &ev);
    }
    out.doc_changed.clearRetainingCapacity();
    for (out.saved.items) |h| {
        _ = try events.offer(gpa, null, &.{ .saved = .{ .doc = snapshot.idOf(h) } });
    }
    out.saved.clearRetainingCapacity();
    for (out.pointer.items) |p| {
        const ev: abi.Event = .{ .pointer = .{
            .phase = @tagName(p.phase),
            .button = @tagName(p.button),
            .x = p.at[0],
            .y = p.at[1],
            .mods = p.mods,
        } };
        _ = try events.offer(gpa, p.owner, &ev);
    }
    out.pointer.clearRetainingCapacity();
    if (e.flags.sel_moved) {
        e.flags.sel_moved = false;
        _ = try events.offer(gpa, null, &.selection_changed);
    }
    assert(out.events.items.len == 0);
}

/// Empties the editor's outgoing rows: nobody listens. The open documents are noted, so a
/// plugin loaded later hears of the changes after its load only.
pub fn discard(gpa: Allocator, e: *Editor, docs: *Docs) Allocator.Error!void {
    var was: std.ArrayList(u32) = .empty;
    try docs.swap(gpa, e, &was);
    was.deinit(gpa);
    e.out.saved.clearRetainingCapacity();
    for (e.out.events.items) |c| {
        gpa.free(c.name);
        gpa.free(c.arg);
    }
    e.out.events.clearRetainingCapacity();
    e.out.doc_changed.clearRetainingCapacity();
    e.out.pointer.clearRetainingCapacity();
    e.flags.sel_moved = false;
}
