//! What a chooser row does for its purpose: Insert places the cell's instance, Merge attaches its
//! schematic records to the pointer, Delete asks, then removes the file, Waves shows a `.raw`
//! file, Compare shows the diff against that cell (`visual_compare`). Open is `opening.openCell`.
//!
//! The editor does no I/O: Merge of a cell not open and Waves queue a read, Delete queues the
//! remove (`chores.zig`). Allocation failure is the only error; a refusal is the status line.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const router = @import("../../router/dialog.zig");
const tool = @import("../../entity/tool/tool.zig");
const scene = @import("../../entity/scene/scene.zig");
const ed = @import("editor.zig");
const asks = @import("asks.zig");
const browse = @import("browse.zig");
const canvas_ops = @import("canvas_ops.zig");
const dialogs = @import("dialogs.zig");
const opening = @import("opening.zig");
const shell = @import("shell.zig");
const xform = @import("xform.zig");
const visual_compare = @import("visual_compare.zig");
const settings_tools = @import("settings_tools.zig");
const Editor = ed.Editor;
const DocHandle = doc.open.DocHandle;

/// Runs the pick `pick` of a chooser opened for `purpose`; the chooser is closed. Returns
/// whether anything visible changed.
pub fn run(e: *Editor, purpose: router.ChooseFor, pick: router.Pick) Allocator.Error!bool {
    switch (purpose) {
        .project, .import, .package, .virtuoso => try browse.picked(e, purpose, pick.file),
        .open => if (pick == .file) try browse.picked(e, purpose, pick.file) else {
            try opening.openCell(e, pick.cell, .open, null);
        },
        .insert => try insert(e, pick.cell),
        .merge => try opening.openCell(e, pick.cell, .merge, null),
        .delete => try delete(e, pick.cell),
        .waves => try opening.openWaves(e, pick.file),
        .compare => return visual_compare.compareWith(e, pick.cell),
        .deck => try settings_tools.deckPicked(e, pick.file),
        .theme => unreachable, // its list stays open (`dialogs.choosePick`)
    }
    return true;
}

/// The cellref by which the active document places index row `row`, in `a`: `./<stem>` beside it,
/// else `<lib>:<stem>` at the top of a named library. Null: none reaches it.
pub fn refOf(e: *const Editor, a: Allocator, row: u32) Allocator.Error!?[]const u8 {
    const before = refHead(e, row) orelse return null;
    const stem = e.project.strings.get(e.project.cells.rows.items(.stem)[row]);
    return try std.fmt.allocPrint(a, "{s}{s}{s}", .{ before[0], before[1], stem });
}

/// What stands before the cell's name in that reference.
fn refHead(e: *const Editor, row: u32) ?[2][]const u8 {
    const p = &e.project;
    const h, _ = e.active() orelse return null;
    const o = p.openRef(h) orelse return null;
    const c = p.cells.rows.get(row);
    if (c.kind == .shbench) return null;
    if (c.lib == o.lib and c.dir == o.dir) return .{ ".", "/" };
    const lib = p.libs.rows.items(.name)[c.lib];
    const top = if (std.mem.eql(u8, lib, doc.library.TECH_LIB)) "core" else "";
    if (lib.len == 0 or !std.mem.eql(u8, p.strings.get(c.dir), top)) return null;
    return .{ lib, ":" };
}

/// Why the active document cannot place index row `row`; null when it can.
pub fn unplaced(e: *const Editor, row: u32) ?[]const u8 {
    if (refHead(e, row) != null) return null;
    if (e.active() == null) return "Open the schematic to place it in first";
    return "It cannot be placed here: its folder is no library of schemify.lua";
}

/// Insert: the cell becomes an instance on the tool, at the pointer.
fn insert(e: *Editor, row: u32) Allocator.Error!void {
    if (try refOf(e, e.toolArena(), row)) |ref| {
        const what: tool.Placement = .{ .inst = ref };
        e.g.tool = .{ .place = .{ .what = what, .at = e.pointerWorld(), .lin = .identity } };
        return;
    }
    try e.refuse(unplaced(e, row).?);
}

/// Merge, once cell `h` is open: its schematic records, relative to their snapped anchor centroid,
/// attached to the pointer as a paste.
pub fn merge(e: *Editor, h: DocHandle) Allocator.Error!void {
    assert(e.opts.snap > 0);
    const d = e.project.doc(h) orelse return;
    const a = e.frame.allocator();
    const recs = try scene.edit.selectedRecords(a, d, try scene.edit.schematicKeys(a, d));
    if (recs.len == 0) return e.refuse("that cell has no schematic objects");
    var n: f64 = 0;
    var c: [2]f64 = .{ 0, 0 };
    for (recs) |r| if (scene.xrecord.anchor(&r.rec)) |at| {
        n += 1;
        c[0] += @floatFromInt(at[0]);
        c[1] += @floatFromInt(at[1]);
    };
    const mean: [2]f64 = if (n == 0) .{ 0, 0 } else .{ c[0] / n, c[1] / n };
    const base = [2]i32{
        scene.xrecord.snap(mean[0], e.opts.snap),
        scene.xrecord.snap(mean[1], e.opts.snap),
    };
    const back = canvas_ops.xf(xform.translate(-@as(i64, base[0]), -@as(i64, base[1])));
    const ta = e.toolArena();
    var out: std.ArrayList(doc.RecordBuf) = try .initCapacity(ta, recs.len);
    for (recs) |r| {
        var rec = try r.rec.clone(ta);
        if (try scene.xrecord.transform(ta, &rec, back)) out.appendAssumeCapacity(rec);
    }
    e.g.tool = .{ .place = .{
        .what = .{ .paste = out.items },
        .at = e.pointerWorld(),
        .lin = .identity,
    } };
    try e.sayf("merge: {d} object(s), click to place", .{out.items.len});
}

/// The open cells that place cell `row`.
fn users(e: *const Editor, row: u32) usize {
    var n: usize = 0;
    for (e.session.docs.handle.items) |h| {
        const d = e.project.doc(h) orelse continue;
        for (d.instances.items(.cell)) |c| {
            const at = e.project.resolve(h, d.strings.get(c)) catch continue;
            if (at != row) continue;
            n += 1;
            break;
        }
    }
    return n;
}

/// Delete files: asks about the picked cell file, whose remove the answer queues (refused while
/// the file is open).
fn delete(e: *Editor, row: u32) Allocator.Error!void {
    const p = &e.project;
    assert(row < p.cells.rows.len);
    const lib = p.cells.rows.items(.lib)[row];
    const dir = e.session.libDir(lib) orelse
        return e.refuse("the bundled core library is read-only");
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var rel: std.Io.Writer.Allocating = .init(a);
    shell.cellRel(&rel.writer, p, row) catch return error.OutOfMemory;
    const path = try std.fs.path.join(a, &.{ dir, rel.written() });
    if (e.session.docs.handleOf(p, path) != null) {
        return e.refusef("{s} is open: close its tab first", .{std.fs.path.basename(path)});
    }
    try asks.beforeDelete(e, path, lib, users(e, row));
}
