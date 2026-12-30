//! The editor's events for the process plugins (docs/plugins/process-plugins.md "Events"): a
//! wasm plugin hears `DocOpened`, `DocClosed`, `Saved`, `DocChanged` and `SelectionChanged`
//! through the event table; a process plugin that listed them in its hello gets each as one
//! notification line, with the document's project path and cell read from the `docs`
//! snapshot table (a closed document is gone from it: its id only).
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../../abi/abi.zig");
const plugin = @import("../plugin.zig");
const process = @import("../process/process.zig");

/// Tells `host` every broadcast event of `events` (the editor's, not one a plugin was sent).
/// `snap` is the snapshot this frame filled; `a` holds the lines until it is reset.
pub fn notify(
    host: *process.Host,
    a: Allocator,
    snap: *const abi.Snapshots,
    events: *const plugin.PluginEvents,
) Allocator.Error!void {
    for (0..events.len()) |i| {
        const item = events.get(i);
        if (item.target != null) continue;
        const ev = abi.Event.parse(item.bytes) catch continue;
        const kind = ev.kindName();
        switch (ev) {
            .doc_opened, .saved => |d| try tell(host, a, kind, d.doc, snap, null),
            .doc_closed => |d| try tell(host, a, kind, d.doc, null, null),
            .doc_changed => |d| try tell(host, a, kind, d.doc, snap, d.epoch),
            .selection_changed => {
                try host.notify(kind, try process.protocol.event(a, kind, null, "", "", null));
            },
            else => {},
        }
    }
}

fn tell(
    host: *process.Host,
    a: Allocator,
    kind: []const u8,
    doc: u32,
    snap: ?*const abi.Snapshots,
    epoch: ?u32,
) Allocator.Error!void {
    var path: []const u8 = "";
    var cell: []const u8 = "";
    if (snap) |s| for (0..s.rows(.docs)) |row| {
        const handle = s.int(.docs, abi.col.docs.handle, @intCast(row)) orelse continue;
        if (handle != doc) continue;
        path = s.text(.docs, abi.col.docs.path, @intCast(row)) orelse "";
        cell = s.text(.docs, abi.col.docs.cell, @intCast(row)) orelse "";
        break;
    };
    try host.notify(kind, try process.protocol.event(a, kind, doc, path, cell, epoch));
}
