//! Which objects the properties form is on: those of a selection that can be edited together, the
//! ones alike an object, and the side of the canvas that leaves them in view. Pure reads; lists in
//! the caller's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const router = @import("../../router/dialog.zig");
const scene = @import("../../entity/scene/scene.zig");
const selection = @import("../../entity/selection/selection.zig");
const ed = @import("editor.zig");
const props_record = @import("props_record.zig");
const props_rows = @import("props_rows.zig");
const Editor = ed.Editor;
const Document = doc.Document;
const ObjKey = selection.ObjKey;

/// Objects edited together at most.
pub const MAX = 1024;

/// The form's width (its class, `props-form`) and its distance from the canvas's edge.
// ponytail: a theme that widens the class moves the form to the other side a little late.
const WIDE = 440;
const INSET = 8;

/// The objects of a selection the form edits together, and how many it leaves out.
pub const Together = struct {
    keys: []const ObjKey,
    others: usize = 0,
    /// The kind of the first object, when none can be edited.
    kind: ?@FieldType(doc.RecordBuf, "kind") = null,
};

/// The instances of `keys`, else the objects of the first editable one's kind. Those that are gone
/// count for nothing.
pub fn together(a: Allocator, d: *const Document, keys: []const ObjKey) Allocator.Error!Together {
    var out: std.ArrayList(ObjKey) = .empty;
    var kind: ?@FieldType(doc.RecordBuf, "kind") = null;
    var first: ?@FieldType(doc.RecordBuf, "kind") = null;
    var there: usize = 0;
    const instances = for (keys) |k| {
        if (k.table() == .instances and scene.edit.locOf(d, k) != null) break true;
    } else false;
    for (keys) |k| {
        const loc = scene.edit.locOf(d, k) orelse continue;
        there += 1;
        if (instances and k.table() != .instances) continue;
        const is = kindOf(d, loc);
        if (first == null) first = is;
        if (!props_rows.editable(is)) continue;
        if (kind == null) kind = is;
        if (is == kind.?) try out.append(a, k);
    }
    assert(out.items.len <= there);
    return .{ .keys = out.items, .others = there - out.items.len, .kind = first };
}

fn kindOf(d: *const Document, loc: doc.Loc) @FieldType(doc.RecordBuf, "kind") {
    return switch (loc.table) {
        .instances => .inst,
        .wires => .wire,
        .labels => .label,
        .ports => .port,
        .noconns => .noconn,
        .texts => .text,
        .pins => .pin,
        .graphics => d.graphics.items(.shape)[loc.row],
        else => .shape,
    };
}

/// Every object alike `key`: the instances of its cell, the labels of its name; `key` alone when
/// its kind has no such thing. At most `MAX + 1`.
pub fn alike(a: Allocator, d: *const Document, key: ObjKey) Allocator.Error![]const ObjKey {
    const loc = scene.edit.locOf(d, key) orelse return &.{};
    var out: std.ArrayList(ObjKey) = .empty;
    const of, const ids = switch (loc.table) {
        .instances => .{ d.instances.items(.cell), d.instances.items(.id) },
        .labels => .{ d.labels.items(.text), d.labels.items(.id) },
        else => {
            try out.append(a, key);
            return out.items;
        },
    };
    for (of, ids) |x, id| {
        if (x != of[loc.row]) continue;
        if (out.items.len <= MAX) try out.append(a, .init(loc.table, @backingInt(id)));
    }
    assert(out.items.len > 0);
    return out.items;
}

/// The right side, unless the objects lie under the form there and would not at the left.
pub fn sideFor(e: *const Editor, keys: []const ObjKey) router.form.Side {
    const c = e.canvas;
    const cam = e.camera();
    var x0 = std.math.inf(f64);
    var x1 = -std.math.inf(f64);
    for (keys) |k| {
        const b = e.scene.objs.bbox(e.scene.find(k) orelse continue);
        x0 = @min(x0, cam.toScreen(c, b[0], b[1])[0]);
        x1 = @max(x1, cam.toScreen(c, b[2], b[3])[0]);
    }
    if (x0 > x1) return .right; // none is drawn
    const room = @min(WIDE, c.x1 - c.x0 - 2 * INSET) + INSET;
    const right = x1 > c.x1 - room;
    const left = x0 < c.x0 + room;
    return if (right and !left) .left else .right;
}

/// The record at `loc` as the form shows it: a port has the direction it is drawn with, whatever
/// says so (`scene.draw.portDir`).
pub fn recordAt(a: Allocator, d: *const doc.Document, loc: doc.Loc) Allocator.Error!doc.RecordBuf {
    const rec = try d.record(a, loc);
    if (rec.kind != .port) return rec;
    var out = rec;
    out.attrs = &.{};
    for (rec.attrs) |at| {
        if (!std.mem.eql(u8, at.key, props_record.DIR)) out = try out.attr(a, at.key, at.values);
    }
    return out.attr(a, props_record.DIR, &.{scene.draw.portDir(d, loc.row).asStr()});
}

/// The name of the symbol's pin port `rec` stands for, which then says its direction.
pub fn pinOf(d: *const doc.Document, rec: *const doc.RecordBuf) ?[]const u8 {
    if (rec.kind != .port) return null;
    for (d.pins.items(.name)) |n| {
        if (std.mem.eql(u8, d.strings.get(n), rec.fields[4])) return rec.fields[4];
    }
    return null;
}
