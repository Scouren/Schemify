//! Descend into the selected instance: `edit.push_schematic` / `push_symbol` push a level on the
//! shown tab, `open_sub_schematic_tab` / `open_symbol_tab` open the child in a tab of its own.
//! Exactly one instance must be selected (else the one under the pointer). A child that is not open
//! is read by the pump (`opening.openCell`, then `land`), the editor does no I/O. Allocation
//! failure is the only error; a refusal is the status line.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const doc = @import("../../entity/doc/doc.zig");
const scene = @import("../../entity/scene/scene.zig");
const ed = @import("editor.zig");
const canvas_ops = @import("canvas_ops.zig");
const opening = @import("opening.zig");
const saving = @import("saving.zig");
const tabs = @import("../../entity/session/session.zig").tabs;
const Cmd = commands.Cmd;
const Editor = ed.Editor;
const DocHandle = doc.open.DocHandle;

/// Whether `cmd` is one of the four descents.
pub fn owns(cmd: Cmd) bool {
    return switch (cmd) {
        .descend, .descend_symbol, .open_sub_tab, .open_symbol_tab => true,
        else => false,
    };
}

/// The one instance to descend into: the only selected instance, else (none selected) the
/// instance under the pointer; null with two or more.
fn oneInstance(e: *Editor) Allocator.Error!?scene.ObjKey {
    var found: ?scene.ObjKey = null;
    for (e.selected()) |k| {
        if (k.table() != .instances) continue;
        if (found != null) return null;
        found = k;
    }
    if (found != null) return found;
    if (e.selected().len > 0) return null;
    const o = try canvas_ops.hitAt(e) orelse return null;
    const key = e.scene.objs.keys()[o];
    return if (key.table() == .instances) key else null;
}

/// Runs descent `cmd` on the shown document `h`. Returns whether anything visible changed.
pub fn run(e: *Editor, h: DocHandle, cmd: Cmd) Allocator.Error!bool {
    assert(owns(cmd));
    const key = try oneInstance(e) orelse {
        try e.refuse("select exactly one instance");
        return true;
    };
    const d = e.project.doc(h) orelse return false;
    const loc = scene.edit.locOf(d, key) orelse return false;
    const cellref = d.strings.get(d.instances.items(.cell)[loc.row]);
    const name = d.strings.get(d.instances.items(.name)[loc.row]);
    const cell = e.project.resolve(h, cellref) catch |c| {
        const code = doc.Code.fromError(c);
        try e.refusef("{s}: {s} {s}", .{ cellref, code.asStr(), code.meaning() });
        return true;
    };
    const symbol = cmd == .descend_symbol or cmd == .open_symbol_tab;
    if (!symbol and e.project.cells.rows.items(.kind)[cell] != .shcomp) {
        try e.refusef("{s} is a primitive: no schematic (use i for its symbol)", .{cellref});
        return true;
    }
    const how: saving.Descent = .{
        .view = if (symbol) .symbol else .schematic,
        .tab = cmd == .open_sub_tab or cmd == .open_symbol_tab,
    };
    // `d` may move when the child opens: the instance name outlives it as a copy.
    const own = try e.gpa.dupe(u8, name);
    defer e.gpa.free(own);
    try opening.openCell(e, cell, .{ .descend = how }, .{ "descend", own });
    return true;
}

/// The child document `child` is open: shows it as a new tab, or pushes it as a level named
/// `inst` on the shown tab.
pub fn land(
    e: *Editor,
    child: DocHandle,
    how: saving.Descent,
    inst: []const u8,
) Allocator.Error!void {
    assert(e.project.doc(child) != null);
    e.g.tool = .idle;
    const t = &e.session.tabs;
    if (how.tab) {
        try t.openTab(e.gpa, &e.sel, child, how.view, false);
    } else t.pushLevel(e.gpa, &e.sel, child, how.view, inst) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoTab => return e.say("no tab"),
        error.TooDeep => return e.refusef("hierarchy deeper than {d}", .{tabs.DEPTH_MAX}),
    };
    e.flags.ui_stale = true;
    e.flags.sel_moved = true;
}
