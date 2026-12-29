//! The Checks pane's click: row `checks.row.<i>` of the findings table says its line in the status,
//! and when the finding's object is drawn in the active document it becomes the whole selection and
//! the camera fits it with a margin; the object of a cell below opens that cell. A finding with no
//! object, or one that is not drawn, only says its line; the one of a cell that has ports and no
//! symbol makes the symbol. Reads
//! `e.elab.checks` (the elab owner's table); writes the selection and the camera. Allocation
//! failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const scene = @import("../../entity/scene/scene.zig");
const selection = @import("../../entity/selection/selection.zig");
const ed = @import("editor.zig");
const canvas_ops = @import("canvas_ops.zig");
const opening = @import("opening.zig");
const queue = @import("queue.zig");
const Cmd = @import("../../entity/commands/cmd.zig").Cmd;
const Editor = ed.Editor;
const ObjKey = selection.ObjKey;

/// The margin around a picked finding, in scene units.
const MARGIN = 60;

/// One finding as the panel lists it: `{code} {cell}[ {path}][ {what}]: {detail}`, where `what`
/// is the name of the part it is about, else the param when the detail does not say it.
pub fn line(w: *std.Io.Writer, e: *const Editor, i: usize) std.Io.Writer.Error!void {
    const c = &e.elab.checks;
    assert(i < c.code.items.len);
    try w.print("{s} {s}", .{ c.code.items[i].asStr(), c.cell.items[i] });
    const param, const detail = .{ c.param.items[i], c.detail.items[i] };
    const said = param.len > 0 and std.mem.indexOf(u8, detail, param) != null;
    const what = part(e, c.object.items[i]) orelse if (said) "" else param;
    for ([_][]const u8{ c.path.items[i], what }) |x| if (x.len > 0) try w.print(" {s}", .{x});
    try w.print(": {s}", .{detail});
}

/// The open document that holds object `obj`: the one the findings are of, else a cell below it.
fn holder(e: *const Editor, obj: doc.ObjId) ?doc.open.DocHandle {
    if (obj == .none or obj.isAlias()) return null;
    if (e.elab.checks.doc) |h| if (e.project.doc(h)) |d| if (d.findId(obj) != null) return h;
    for (e.project.slots.items, 0..) |s, i| {
        const o = s.open orelse continue;
        if (o.doc.findId(obj) == null) continue;
        return .{ .index = @intCast(i), .generation = s.generation };
    }
    return null;
}

/// The name of instance `obj`; null for any other object.
fn part(e: *const Editor, obj: doc.ObjId) ?[]const u8 {
    const d = e.project.doc(holder(e, obj) orelse return null) orelse return null;
    const loc = d.findId(obj) orelse return null;
    if (loc.table != .instances) return null;
    return d.strings.get(d.instances.items(.name)[loc.row]);
}

/// `checks.pick` on `node` (`checks.row.<i>`): selects and zooms to row `i`'s object.
pub fn pick(e: *Editor, node: []const u8) Allocator.Error!bool {
    const dot = std.mem.lastIndexOfScalar(u8, node, '.') orelse return false;
    const i = std.fmt.parseInt(usize, node[dot + 1 ..], 10) catch return false;
    const c = &e.elab.checks;
    if (i >= c.code.items.len) return false;
    var text: std.Io.Writer.Allocating = .init(e.gpa);
    defer text.deinit();
    line(&text.writer, e, i) catch return error.OutOfMemory;
    try e.say(text.written());
    const obj = c.object.items[i];
    const h, _ = e.active() orelse return true;
    const d = e.project.doc(h) orelse return true;
    if (obj == .none) {
        // A cell with ports and no symbol: the click makes it.
        const bare = d.pins.len == 0 and d.ports.len > 0;
        if (c.code.items[i] == .E012 and bare) try queue.command(e, Cmd.make_symbol.name(), "");
        return true;
    }
    const loc = d.findId(obj) orelse {
        const at = holder(e, obj) orelse return true;
        const path = e.session.docs.pathOf(at) orelse return true;
        if (try opening.openHere(e, path, .open)) try e.say(text.written());
        return true;
    };
    const key = ObjKey.init(loc.table, @backingInt(obj));
    const at = e.scene.find(key) orelse return true;
    try e.setSelection(&.{key});
    const b = e.scene.objs.bbox(at);
    const pad = MARGIN * scene.UNIT;
    canvas_ops.fit(e, .{ b[0] -| pad, b[1] -| pad, b[2] +| pad, b[3] +| pad });
    assert(e.selected().len == 1);
    return true;
}
