//! Edit and Tools commands: undo and redo, the tools a key starts, the constraint and Manhattan
//! modes, the placement dialogs, paste and the search dialog.
//!
//! The arms that compute op lists over the selection (delete, copy, cut, transforms,
//! wire tools, connectivity, `ignore`) call `scene.edit`, `scene.wiring`, `scene.cut` and
//! `scene.join`; each commits one transaction. A tool that carries slices keeps them in
//! `tool_arena`, the clipboard in `clip_arena`. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const doc = @import("../../entity/doc/doc.zig");
const tool_mod = @import("../../entity/tool/tool.zig");
const selection = @import("../../entity/selection/selection.zig");
const ed = @import("editor.zig");
const apply = @import("apply.zig");
const xform = @import("xform.zig");
const router = @import("../../router/dialog.zig");
const scene = @import("../../entity/scene/scene.zig");
const finish = @import("finish.zig");
const ops_mod = @import("canvas_ops.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;
const Reqs = apply.Reqs;
const Pt = selection.Pt;

/// Runs edit command `cmd`. Returns whether anything visible changed.
/// `node` is the clicked row's id (empty from a key): a tool started there begins at the next
/// press on the canvas, not where the pointer last was.
pub fn run(e: *Editor, reqs: *Reqs, cmd: Cmd, node: []const u8) Allocator.Error!bool {
    e.g.start_pending = false; // the arms that start a tool set it (a refused one starts none)
    const row = node.len > 0;
    const h, const shown = e.active().?;
    const ptr = e.pointerWorld();
    switch (cmd) {
        .undo, .redo => {
            e.g.tool = .idle;
            try apply.pushReq(e, reqs, h, if (cmd == .undo) .undo else .redo);
        },
        .paste => {
            // ponytail: the system clipboard read is interactor/platform's (with `io`)
            if (e.clipboard.len == 0) return true;
            // Whole copies: the next copy or cut frees the clipboard's while these are placed.
            const ta = e.toolArena();
            const recs = try ta.alloc(doc.RecordBuf, e.clipboard.len);
            for (recs, e.clipboard) |*r, c| r.* = try c.clone(ta);
            e.g.tool = .{ .place = .{ .what = .{ .paste = recs }, .at = ptr, .lin = .identity } };
        },
        .duplicate, .move, .move_kiss, .move_stretch => startMove(e, cmd, ptr, row),
        .rotate, .flip, .v_flip => if (!turnInFlight(e, cmd)) try turnSelection(e, reqs, h, cmd),
        .constrain_h => e.opts.constrain = if (e.opts.constrain == 1) 0 else 1,
        .constrain_v => e.opts.constrain = if (e.opts.constrain == 2) 0 else 2,
        .unconstrained => e.opts.constrain = 0,
        .place_label, .place_wire_label => e.openText(.label, "Net label"),
        .place_in_port, .place_out_port => if (e.activeKind() == .shbench) {
            try e.say("a bench has no ports: name the net with a label");
        } else if (cmd == .place_in_port) {
            e.openText(.{ .port = .{ .output = false } }, "Input port");
        } else e.openText(.{ .port = .{ .output = true } }, "Output port"),
        .insert_text => e.openText(.text, if (shown == .symbol)
            "Text ({name} shows the instance's name)"
        else
            "Text"),
        .place_sym_pin => if (shown == .symbol) {
            e.openText(.sym_pin, "Symbol pin name");
        } else try e.say("symbol pins go in the symbol view (i)"),
        .insert_wire, .insert_snap_wire => if (shown != .schematic) {
            try e.say("wires go in a schematic");
        } else {
            const from = if (cmd == .insert_snap_wire) e.scene.nearestConn(ptr) orelse ptr else ptr;
            e.g.tool = .{ .wire = .{ .from = from, .to = from, .drag = false } };
            e.g.start_pending = row;
        },
        .insert_line => try startShape(e, .line, ptr, row),
        .insert_rect => try startShape(e, .rect, ptr, row),
        .insert_polygon => try startShape(e, .poly, ptr, row),
        .insert_arc => try startShape(e, .arc, ptr, row),
        .insert_circle => try startShape(e, .circle, ptr, row),
        .cycle_manhattan => switch (e.g.tool) {
            .wire, .move, .shape => e.opts.manhattan = (e.opts.manhattan + 1) % 3,
            else => {
                e.g.space_pan = true;
                e.g.pan = e.g.pointer;
            },
        },
        .unselect_area => e.g.tool = .unselect_armed,
        .search => try openSearch(e),
        else => return selectionOps(e, reqs, h, cmd),
    }
    assert(e.opts.constrain <= 2);
    assert(e.opts.manhattan <= 2);
    return true;
}

/// The arms over the selection and the wires: one transaction each.
fn selectionOps(e: *Editor, reqs: *Reqs, h: doc.open.DocHandle, cmd: Cmd) Allocator.Error!bool {
    const d = e.project.doc(h) orelse return false;
    const a = e.frame.allocator();
    var ids = ops_mod.ids(e);
    switch (cmd) {
        .delete => {
            try apply.commit(e, reqs, h, "delete", try scene.edit.delete(a, d, e.selected()));
            try e.setSelection(&.{});
        },
        .select_all => try e.setSelection(e.scene.objs.keys()),
        .copy, .cut => try copy(e, reqs, h, d, cmd),
        .rotate_in_place, .flip_in_place, .v_flip_in_place => {
            const about: *const fn (Pt) scene.xrecord.Xform = switch (cmd) {
                .rotate_in_place => rotS,
                .flip_in_place => flipXS,
                else => flipYS,
            };
            try apply.commit(
                e,
                reqs,
                h,
                cmd.name(),
                try scene.edit.transformEach(a, d, e.selected(), about),
            );
        },
        .close_polygon => switch (e.g.tool) {
            .shape => |s| if (s.form == .poly) try finish.finishShape(
                e,
                reqs,
                .poly,
                s.pts,
                .closed,
            ),
            else => {},
        },
        .align_grid => {
            const ops = try scene.wiring.alignGrid(a, d, e.selected(), e.opts.snap);
            try apply.commit(e, reqs, h, "align to grid", ops);
        },
        .break_at_mouse, .break_at_mouse_align => try ops_mod.cutWire(
            e,
            reqs,
            h,
            cmd == .break_at_mouse_align,
        ),
        .break_at_pins => try breakAtPins(e, reqs, h, d),
        .remove_through => {
            const ops = try scene.cut.removeThrough(a, &e.project, h, e.selected(), &ids);
            try apply.commit(e, reqs, h, cmd.name(), ops);
        },
        .join_trim => {
            const ops = try scene.join.joinTrim(a, &e.project, h, &ids);
            if (ops.len == 0) try e.say("wires already joined and trimmed");
            try apply.commit(e, reqs, h, "join/trim wires", ops);
        },
        .select_connected, .select_connected_stop => try selectConnected(e, h, cmd),
        .toggle_ignore => {
            const ops = try scene.edit.toggleIgnore(a, d, e.selected());
            if (ops.len == 0) try e.say("select instances to toggle `ignore`");
            try apply.commit(e, reqs, h, "toggle ignore", ops);
        },
        .unselect_under_mouse => try unselectUnderMouse(e),
        else => unreachable, // `family` routes only edit commands here
    }
    assert(e.opts.constrain <= 2);
    return true;
}

/// Cuts the wires at the selected instances' pins.
fn breakAtPins(
    e: *Editor,
    reqs: *Reqs,
    h: doc.open.DocHandle,
    d: *const doc.Document,
) Allocator.Error!void {
    const a = e.frame.allocator();
    var pts: std.ArrayList(Pt) = .empty;
    for (e.selected()) |k| {
        if (k.table() != .instances) continue;
        const l = scene.edit.locOf(d, k) orelse continue;
        try pts.appendSlice(a, try scene.wiring.instPins(a, &e.project, h, d, l.row));
    }
    var ids = ops_mod.ids(e);
    const ops = try scene.cut.breakAt(a, d, pts.items, &ids);
    assert(ops.len == 0 or ops.len >= 2); // a put and an insert per cut wire
    try apply.commit(e, reqs, h, Cmd.break_at_pins.name(), ops);
}

/// Drops the object under the pointer from the selection.
fn unselectUnderMouse(e: *Editor) Allocator.Error!void {
    const o = try ops_mod.hitAt(e) orelse return;
    const key = e.scene.objs.keys()[o];
    const sel = e.selected();
    var keep: std.ArrayList(scene.ObjKey) = try .initCapacity(e.frame.allocator(), sel.len);
    for (sel) |k| if (k != key) keep.appendAssumeCapacity(k);
    assert(keep.items.len + 1 >= sel.len);
    try e.setSelection(keep.items);
}

/// Copy and cut: the selection's records relative to its pivot go to the clipboard (in
/// `clip_arena`); cut also deletes them.
fn copy(
    e: *Editor,
    reqs: *Reqs,
    h: doc.open.DocHandle,
    d: *const doc.Document,
    cmd: Cmd,
) Allocator.Error!void {
    const base = try ops_mod.pivot(e, d);
    const recs = try scene.edit.selectedRecords(e.frame.allocator(), d, e.selected());
    _ = e.clip_arena.reset(.retain_capacity);
    const ca = e.clip_arena.allocator();
    var clip: std.ArrayList(doc.RecordBuf) = try .initCapacity(ca, recs.len);
    const back = ops_mod.xf(xform.translate(-@as(i64, base[0]), -@as(i64, base[1])));
    for (recs) |r| {
        var rec = try r.rec.clone(ca);
        if (try scene.xrecord.transform(ca, &rec, back)) clip.appendAssumeCapacity(rec);
    }
    e.clipboard = clip.items;
    assert(e.clipboard.len <= recs.len);
    // ponytail: the system clipboard write is interactor/platform's (with `io`)
    try e.sayf("{d} object(s) copied", .{e.clipboard.len});
    if (cmd == .cut) {
        try apply.commit(
            e,
            reqs,
            h,
            "cut",
            try scene.edit.delete(e.frame.allocator(), d, e.selected()),
        );
        try e.setSelection(&.{});
    }
}

/// Rotates or flips the selection about its pivot (no move or placement in flight).
fn turnSelection(e: *Editor, reqs: *Reqs, h: doc.open.DocHandle, cmd: Cmd) Allocator.Error!void {
    const d = e.project.doc(h) orelse return;
    const p = try ops_mod.pivot(e, d);
    const x = switch (cmd) {
        .rotate => xform.rotate(p),
        .flip => xform.flipX(p),
        else => xform.flipY(p),
    };
    const ops = try scene.edit.transform(e.frame.allocator(), d, e.selected(), ops_mod.xf(x));
    try apply.commit(e, reqs, h, cmd.name(), ops);
}

/// Selects what connects to the selection (or the object under the pointer).
fn selectConnected(e: *Editor, h: doc.open.DocHandle, cmd: Cmd) Allocator.Error!void {
    var seeds: []const scene.ObjKey = e.selected();
    var hit: [1]scene.ObjKey = undefined;
    if (seeds.len == 0) if (try ops_mod.hitAt(e)) |o| {
        hit[0] = e.scene.objs.keys()[o];
        seeds = &hit;
    };
    const j: scene.wiring.Junctions = if (cmd == .select_connected_stop) .stop else .cross;
    const keys = try scene.wiring.connected(e.frame.allocator(), &e.project, h, seeds, j);
    try e.sayf("{d} connected object(s)", .{keys.len});
    try e.setSelection(keys);
}

fn rotS(p: Pt) scene.xrecord.Xform {
    return ops_mod.xf(xform.rotate(p));
}
fn flipXS(p: Pt) scene.xrecord.Xform {
    return ops_mod.xf(xform.flipX(p));
}
fn flipYS(p: Pt) scene.xrecord.Xform {
    return ops_mod.xf(xform.flipY(p));
}

/// xschem: `m` moves, Ctrl+M stretches (swapped by `enable_stretch`), Shift+M stretches
/// and adds "kissing" wires; a move needs a selection or partial wire ends.
fn startMove(e: *Editor, cmd: Cmd, ptr: Pt, row: bool) void {
    const carry: tool_mod.Carry = switch (cmd) {
        .move => .stretchIf(e.opts.stretch),
        .move_stretch => .stretchIf(!e.opts.stretch),
        .move_kiss => .kiss,
        else => .copy,
    };
    const partial = cmd != .duplicate and e.partialEnds().len > 0;
    if (e.selected().len > 0 or partial) {
        e.g.tool = .{ .move = .{
            .from = ptr,
            .to = ptr,
            .lin = .identity,
            .carry = carry,
            .drag = false,
        } };
        e.g.start_pending = row;
    }
    assert(e.g.tool != .move or e.g.tool.move.carry == carry);
}

/// Composes a rotation or flip into a move or placement in flight (about its start);
/// false when no such tool runs.
fn turnInFlight(e: *Editor, cmd: Cmd) bool {
    const about: *const fn (Pt) tool_mod.Xform = switch (cmd) {
        .rotate => xform.rotate,
        .flip => xform.flipX,
        else => xform.flipY,
    };
    assert(cmd == .rotate or cmd == .flip or cmd == .v_flip);
    switch (e.g.tool) {
        .move => |*m| m.lin = xform.then(m.lin, about(m.from)),
        .place => |*p| p.lin = xform.then(p.lin, about(p.at)),
        else => return false,
    }
    return true;
}

fn startShape(e: *Editor, form: tool_mod.Form, ptr: Pt, row: bool) Allocator.Error!void {
    const pts = try e.toolArena().alloc(Pt, 1);
    pts[0] = ptr;
    e.g.tool = .{ .shape = .{ .form = form, .pts = pts, .to = ptr } };
    e.g.start_pending = row;
    assert(e.g.tool.shape.pts.len == 1);
}

/// Tools → Search: the search / replace fields dialog.
fn openSearch(e: *Editor) Allocator.Error!void {
    const s = e.dialogs.strings();
    const rows = [_][3][]const u8{
        .{ "field", "field (name, cell, net, text, a param, * = any)", "*" },
        .{ "value", "value", "" },
        .{ "replace", "replace with (empty: select matches)", "" },
        .{ "exact", "exact match (true/false)", "false" },
    };
    const fields = try s.alloc(router.Field, rows.len);
    for (fields, rows) |*f, r| {
        f.* = .{ .key = r[0], .label = r[1], .value = r[2], .original = r[2] };
    }
    const d: router.Dialog = .{ .props = .{
        .of = .search,
        .title = "Search / replace",
        .fields = fields,
    } };
    e.showDialog(d, "dialog.props");
    e.dialogs.focus_next = "dialog.props.val.1";
    assert(std.mem.eql(u8, fields[1].key, "value"));
}
