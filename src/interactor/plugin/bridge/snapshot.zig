//! The plugin snapshots the editor fills: `docs` (one row per open document in handle order: id,
//! kind, dirty, project- relative path, cell), `selection`, the active document's `instances`,
//! `wires`, `labels`, `nets` and `violations` (`snapshot_cell.zig`), `results`, and the
//! session-state tables (`tabs`, `tool`, `status`, `options`, `camera`, `dialog`, `dialog_rows`)
//! the app's `State` hook fills. A `Key` per group says when a refill is due, so a click refills
//! the selection only and a frame that changed nothing refills nothing.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../../abi/abi.zig");
const doc = @import("../../../entity/doc/doc.zig");
const editor = @import("../../commands/editor.zig");
const cell = @import("snapshot_cell.zig");

const Editor = editor.Editor;
const rows_max = abi.snapshot.rows_max;

/// What each group of tables was filled from (zero: never).
pub const Key = struct {
    /// The selection.
    sel: u64 = 0,
    /// The open documents: ids, dirty marks, active handle.
    docs: u64 = 0,
    /// The active document's contents and its elab state.
    doc: u64 = 0,
    /// The shown run.
    results: u64 = 0,
};

/// Fills the session-state tables of `snap` from `e` when what they show changed; whether it
/// did (the plugins that subscribed hear `StateChanged`). The app supplies it (the rows are
/// the presenter's, `state_rows.zig`); without one those tables stay empty. `plugin_options`
/// are the composed plugin options' `(key, default)`, which follow the core options.
pub const State = struct {
    ctx: ?*anyopaque = null,
    fill: *const fn (
        ctx: ?*anyopaque,
        e: *Editor,
        snap: *abi.Snapshots,
        gpa: Allocator,
        plugin_options: []const [2][]const u8,
    ) Allocator.Error!bool,
};

/// A document's id on the wire: its generation over its slot (`generation << 16 | slot`).
pub fn idOf(h: doc.open.DocHandle) u32 {
    return (h.generation << 16) | (h.index & 0xffff);
}

/// The open document with wire id `id`.
pub fn handleOf(e: *Editor, id: u32) ?doc.open.DocHandle {
    var hs: std.ArrayList(doc.open.DocHandle) = .empty;
    doc.open.handles(&e.project, e.frame.allocator(), &hs) catch return null;
    for (hs.items) |h| if (idOf(h) == id) return h;
    return null;
}

/// What the tables would be filled from now.
pub fn keyOf(e: *Editor) Allocator.Error!Key {
    assert(e.selected().len < rows_max);
    var hs: std.ArrayList(doc.open.DocHandle) = .empty;
    try doc.open.handles(&e.project, e.frame.allocator(), &hs);
    var k: Key = .{};
    var w: std.hash.Wyhash = .init(1);
    for (e.selected()) |s| w.update(std.mem.asBytes(&s));
    k.sel = w.final() | 1;
    w = .init(2);
    for (hs.items) |h| {
        w.update(std.mem.asBytes(&idOf(h)));
        w.update(&.{@intFromBool(e.project.isDirty(h))});
    }
    const active: u32 = if (e.active()) |a| idOf(a[0]) else 0;
    w.update(std.mem.asBytes(&active));
    k.docs = w.final() | 1;
    w = .init(3);
    w.update(std.mem.asBytes(&.{ e.generation, active }));
    if (e.elab.current(e)) |c| {
        w.update(std.mem.asBytes(&.{ c.pass, c.nets_epoch, c.values_epoch }));
    }
    k.doc = w.final() | 1;
    k.results = (@as(u64, e.sim.epoch) << 1) | 1;
    return k;
}

/// Refills the groups whose key in `have` differs from `now`, then stores `now`.
pub fn fill(
    snap: *abi.Snapshots,
    gpa: Allocator,
    e: *Editor,
    scratch: Allocator,
    have: *Key,
    now: Key,
) !void {
    if (now.sel != have.sel) try fillSelection(snap, gpa, e, scratch);
    if (now.docs != have.docs) try fillDocs(snap, gpa, e, scratch);
    if (now.doc != have.doc) try fillActive(snap, gpa, e, scratch);
    if (now.results != have.results) try cell.fillResults(snap, gpa, scratch, e);
    have.* = now;
    assert(snap.check() == null);
}

fn fillDocs(snap: *abi.Snapshots, gpa: Allocator, e: *Editor, scratch: Allocator) !void {
    assert(snap.tables.len == abi.Table.count);
    var hs: std.ArrayList(doc.open.DocHandle) = .empty;
    try doc.open.handles(&e.project, scratch, &hs);
    const n = hs.items.len;
    const ids = try scratch.alloc(u32, n);
    const kinds = try scratch.alloc(u8, n);
    const dirty = try scratch.alloc(u8, n);
    const paths = try scratch.alloc([]const u8, n);
    const cells = try scratch.alloc([]const u8, n);
    for (hs.items, 0..) |h, i| {
        const full = e.session.docs.pathOf(h) orelse "";
        ids[i] = idOf(h);
        kinds[i] = @backingInt(e.project.doc(h).?.kind);
        dirty[i] = @intFromBool(e.project.isDirty(h));
        paths[i] = relative(e.session.root, full);
        cells[i] = std.fs.path.stem(full);
    }
    try snap.fill(gpa, .docs, abi.col.docs.handle, u32, ids);
    try snap.fill(gpa, .docs, abi.col.docs.kind, u8, kinds);
    try snap.fill(gpa, .docs, abi.col.docs.dirty, u8, dirty);
    try snap.fillStrings(gpa, .docs, abi.col.docs.path, paths);
    try snap.fillStrings(gpa, .docs, abi.col.docs.cell, cells);
}

fn fillSelection(snap: *abi.Snapshots, gpa: Allocator, e: *Editor, scratch: Allocator) !void {
    const picked = e.selected();
    const sel_doc = try scratch.alloc(u32, picked.len);
    const sel_id = try scratch.alloc(u32, picked.len);
    const active: u32 = if (e.active()) |a| idOf(a[0]) else 0;
    for (picked, sel_doc, sel_id) |k, *d, *id| {
        d.* = active;
        id.* = k.key();
    }
    try snap.fill(gpa, .selection, abi.col.selection.doc, u32, sel_doc);
    try snap.fill(gpa, .selection, abi.col.selection.id, u32, sel_id);
}

fn fillActive(snap: *abi.Snapshots, gpa: Allocator, e: *Editor, scratch: Allocator) !void {
    const h, _ = e.active() orelse {
        try cell.clearDoc(snap, gpa);
        return cell.fillCell(snap, gpa, scratch, null);
    };
    const d = e.project.doc(h) orelse return cell.clearDoc(snap, gpa);
    const st = e.elab.current(e);
    try cell.fillDoc(snap, gpa, scratch, d, idOf(h), st);
    try cell.fillCell(snap, gpa, scratch, st);
}

fn relative(root: []const u8, path: []const u8) []const u8 {
    if (root.len > 0 and std.mem.startsWith(u8, path, root) and path.len > root.len + 1 and
        path[root.len] == '/') return path[root.len + 1 ..];
    return path;
}
