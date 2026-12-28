//! A cell's drawn records, read from its document: instances (id, cell, name, place, turn,
//! parameter overrides), wires, and the net names drawn as `label` and `port` records. The start
//! drawing and the record diff both read this; nothing else of the document is touched by a redraw.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../../entity/doc/doc.zig");
const orient = @import("orient.zig");
const P = orient.P;
const Orient = orient.Orient;

/// An instance record.
const Inst = struct {
    id: []const u8,
    cellref: []const u8,
    name: []const u8,
    at: P,
    o: Orient,
    /// Parameter override lines (`W 4u`), in record order.
    params: []const doc.record.Attr,
};

/// A wire record: one axis-aligned segment.
const Wire = struct { id: []const u8, a: P, b: P };

/// A `label` or `port` record.
pub const Mark = struct { id: []const u8, at: P, o: Orient, text: []const u8, port: bool };

/// The drawn records of one cell (slices in the caller's arena).
pub const Sheet = struct {
    insts: []const Inst,
    wires: []const Wire,
    marks: []const Mark,

    /// The instance named `name`, or null.
    pub fn find(s: *const Sheet, name: []const u8) ?u32 {
        for (s.insts, 0..) |i, k| if (std.mem.eql(u8, i.name, name)) return @intCast(k);
        return null;
    }
};

/// Reads `d`'s drawn records into `a`. A coordinate off the integer grid is rounded.
pub fn fromDoc(a: Allocator, d: *const doc.Document) Allocator.Error!Sheet {
    const n_i = d.tableLen(.instances);
    const insts = try a.alloc(Inst, n_i);
    for (insts, 0..) |*i, r| {
        const rec = try d.record(a, .at(.instances, @intCast(r)));
        assert(rec.fields.len >= 2);
        i.* = .{
            .id = rec.fields[0],
            .cellref = rec.fields[1],
            .name = "",
            .at = .{ 0, 0 },
            .o = 0,
            .params = &.{},
        };
        var params: std.ArrayList(doc.record.Attr) = try .initCapacity(a, rec.attrs.len);
        for (rec.attrs) |at| {
            if (std.mem.eql(u8, at.key, "at") and at.values.len >= 2) {
                i.at = .{ num(at.values[0]), num(at.values[1]) };
                if (at.values.len >= 3) i.o = orient.parse(at.values[2]) orelse 0;
            } else if (std.mem.eql(u8, at.key, "name") and at.values.len >= 1) {
                i.name = at.values[0];
            } else if (doc.schematic.isOverride(at.key)) {
                try params.append(a, at);
            }
        }
        i.params = params.items;
    }
    const n_w = d.tableLen(.wires);
    const wires = try a.alloc(Wire, n_w);
    for (wires, 0..) |*w, r| {
        const f = (try d.record(a, .at(.wires, @intCast(r)))).fields;
        assert(f.len >= 5);
        w.* = .{ .id = f[0], .a = .{ num(f[1]), num(f[2]) }, .b = .{ num(f[3]), num(f[4]) } };
    }
    const n_m = d.tableLen(.labels) + d.tableLen(.ports);
    var marks: std.ArrayList(Mark) = try .initCapacity(a, n_m);
    inline for (.{ .labels, .ports }) |t| {
        for (0..d.tableLen(t)) |r| {
            const f = (try d.record(a, .at(t, @intCast(r)))).fields;
            assert(f.len >= 5);
            try marks.append(a, .{
                .id = f[0],
                .at = .{ num(f[1]), num(f[2]) },
                .o = orient.parse(f[3]) orelse 0,
                .text = f[4],
                .port = t == .ports,
            });
        }
    }
    assert(marks.items.len == d.tableLen(.labels) + d.tableLen(.ports));
    return .{ .insts = insts, .wires = wires, .marks = marks.items };
}

/// A coordinate's text as a whole number (rounded).
pub fn num(text: []const u8) i32 {
    const v = std.fmt.parseFloat(f64, text) catch return 0;
    return @intFromFloat(@round(v));
}
