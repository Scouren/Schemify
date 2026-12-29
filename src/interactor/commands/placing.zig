//! The click that places what hangs on the pointer: an instance, a label, a port, a text, a symbol
//! pin or pasted records, as one transaction. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const format = @import("../../entity/format/format.zig");
const scene = @import("../../entity/scene/scene.zig");
const selection = @import("../../entity/selection/selection.zig");
const session_mod = @import("../../entity/session/session.zig");
const tool_mod = @import("../../entity/tool/tool.zig");
const ed = @import("editor.zig");
const apply = @import("apply.zig");
const ops_mod = @import("canvas_ops.zig");
const xform = @import("xform.zig");
const Editor = ed.Editor;
const Pt = selection.Pt;
const ObjKey = selection.ObjKey;
const DocHandle = doc.open.DocHandle;

/// A placement's click at `at` through `lin`: instances, labels and ports belong in the schematic
/// view of a non-primitive, a symbol pin in the symbol view, a text in either, a paste anywhere.
/// What was placed becomes the selection.
pub fn finish(
    e: *Editor,
    reqs: *apply.Reqs,
    h: DocHandle,
    view: session_mod.View,
    place: @FieldType(tool_mod.Tool, "place"),
) Allocator.Error!void {
    const what = place.what;
    const at = place.at;
    const lin = place.lin;
    const d = e.project.doc(h).?;
    assert(d.kind == .shcomp or d.kind == .shprim or d.kind == .shbench);
    const fits = switch (what) {
        .port => view == .schematic and d.kind == .shcomp,
        .inst, .label => view == .schematic and d.kind != .shprim,
        .text => view == .symbol or (view == .schematic and d.kind != .shprim),
        .sym_pin => view == .symbol,
        .paste => true,
    };
    if (!fits) return e.refuse("that object does not belong in this view");
    const a = e.frame.allocator();
    const x = ops_mod.xf(lin);
    var ids = ops_mod.ids(e);
    var made: scene.edit.Inserted = .{};
    const label: []const u8 = switch (what) {
        .inst => |cell| if (elab.cells.netSymbol(cell)) blk: {
            const id = try ids.draw(d);
            const net: scene.edit.Net = if (std.mem.endsWith(u8, cell, "gnd")) .ground else .supply;
            const rec = try scene.edit.netLabel(a, net, at, x, id.text);
            made = try one(a, rec, .init(.labels, id.key));
            break :blk "place label";
        } else blk: {
            const iface = if (e.project.resolve(h, cell)) |r| e.project.interface(r) else |_| null;
            const prefix = if (iface) |i| i.headerValue("prefix") orelse "X" else "X";
            var taken: std.StringHashMapUnmanaged(void) = .empty;
            const name = try scene.edit.uniqueName(a, d, prefix, &taken);
            const id = try ids.draw(d);
            const o = scene.xrecord.orient(x, .R0);
            made = try one(
                a,
                try scene.edit.instance(a, cell, at, o, name, id.text),
                .init(.instances, id.key),
            );
            break :blk "place instance";
        },
        .label => |t| blk: {
            made = try placed(
                a,
                d,
                &ids,
                .{ .kind = .label, .at = at, .o = scene.xrecord.orient(x, .R0), .text = t },
            );
            break :blk "place label";
        },
        .port => |p| blk: {
            const o = scene.xrecord.orient(x, if (p.output) .R180 else .R0);
            made = try placed(a, d, &ids, .{ .kind = .port, .at = at, .o = o, .text = p.name });
            const rec = &made.ops[0].insert.rec;
            rec.* = try rec.attr(a, "dir", &.{if (p.output) "out" else "in"});
            break :blk "place port";
        },
        .text => |t| blk: {
            const o = scene.xrecord.orient(x, .R0);
            if (view == .symbol) {
                const ops = try a.alloc(doc.Op, 1);
                ops[0] = .{ .insert = .{ .rec = try scene.edit.symbolText(a, at, o, t) } };
                made = .{ .ops = ops };
                break :blk "place text";
            }
            made = try placed(
                a,
                d,
                &ids,
                .{ .kind = .text, .at = at, .o = o, .text = t },
            );
            break :blk "place text";
        },
        .sym_pin => |name| blk: {
            const ops = try a.alloc(doc.Op, 1);
            ops[0] = .{ .insert = .{ .rec = try scene.edit.pin(a, name, at) } };
            made = .{ .ops = ops };
            break :blk "place pin";
        },
        .paste => |recs| blk: {
            var copies: std.ArrayList(doc.RecordBuf) = try .initCapacity(a, recs.len);
            for (recs) |r| {
                // A bench has no ports: the rest of a cell's drawing pastes without them.
                if (d.kind == .shbench and r.kind == .port) continue;
                copies.appendAssumeCapacity(try r.clone(a));
            }
            const to = xform.then(lin, xform.translate(at[0], at[1]));
            made = try scene.edit.insertCopies(a, d, copies.items, ops_mod.xf(to), &ids);
            try e.sayf("placed {d} object(s)", .{made.ops.len});
            break :blk "paste";
        },
    };
    assert(made.keys.len <= made.ops.len);
    try apply.commit(e, reqs, h, label, made.ops);
    if (made.keys.len > 0) try e.setSelection(made.keys);
}

fn one(a: Allocator, rec: doc.RecordBuf, key: ObjKey) Allocator.Error!scene.edit.Inserted {
    const ops = try a.alloc(doc.Op, 1);
    ops[0] = .{ .insert = .{ .rec = rec } };
    const keys = try a.alloc(ObjKey, 1);
    keys[0] = key;
    return .{ .ops = ops, .keys = keys };
}

fn placed(
    a: Allocator,
    d: *const doc.Document,
    ids: *scene.edit.Ids,
    s: struct {
        kind: format.RecordKind,
        at: Pt,
        o: format.Orient,
        text: []const u8,
    },
) Allocator.Error!scene.edit.Inserted {
    const kind = s.kind;
    const id = try ids.draw(d);
    const table: doc.TableId = switch (kind) {
        .label => .labels,
        .port => .ports,
        else => .texts,
    };
    return one(a, try scene.edit.placed(a, kind, s.at, s.o, s.text, id.text), .init(table, id.key));
}
