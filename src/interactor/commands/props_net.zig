//! What the properties form says of the nets: every pin of an instance with the net it is on, an
//! inherited pin marked, and for a wire, a label or a port its net and the pins on it. Read from
//! the active elab state; texts in the form's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const router = @import("../../router/dialog.zig");
const ed = @import("editor.zig");
const net_members = @import("net_members.zig");
const Editor = ed.Editor;
const RecordBuf = doc.RecordBuf;
const ObjKey = @import("../../entity/selection/selection.zig").ObjKey;
const Line = router.form.Line;

/// Pins named of a net; more end in `...`.
const NAMED = 8;

/// The lines of object `key`, record `rec` of the active document; none when elab has nothing.
pub fn lines(
    e: *const Editor,
    s: Allocator,
    key: ObjKey,
    rec: *const RecordBuf,
) Allocator.Error![]const Line {
    const st = e.elab.current(e) orelse return &.{};
    const h, _ = e.active() orelse return &.{};
    const d = e.project.doc(h) orelse return &.{};
    assert(rec.fields.len > 0);
    switch (key.table()) {
        .instances => {
            const loc = d.findId(@fromBackingInt(key.key())) orelse return &.{};
            return pins(s, d, st, loc, rec);
        },
        .wires, .labels, .ports => return net(s, d, st, key),
        else => return &.{},
    }
}

/// The pins of the instance at `loc`, in its cell's order.
fn pins(
    s: Allocator,
    d: *const doc.Document,
    st: *const elab.CellState,
    loc: doc.Loc,
    rec: *const RecordBuf,
) Allocator.Error![]const Line {
    assert(rec.kind == .inst);
    if (loc.row >= st.inst_iface.items.len) return &.{};
    const at = st.inst_iface.items[loc.row];
    if (at == elab.values.NONE) return &.{};
    const f = &st.ifaces.items[at];
    var ordinary: std.ArrayList(net_members.PinAt) = .empty;
    try net_members.pinsOf(s, d, st, loc.row, &ordinary);
    var out: std.ArrayList(Line) = try .initCapacity(s, f.pin_name.items.len);
    var k: usize = 0;
    for (f.pin_name.items, f.pin_inherit.items) |name, default| {
        const pin = try s.dupe(u8, st.names.get(name));
        if (default != elab.names.NONE) {
            const own = inherited(rec, pin);
            out.appendAssumeCapacity(.{
                .name = pin,
                .value = try s.dupe(u8, own orelse st.names.get(default)),
                .extra = "inherited",
            });
            continue;
        }
        if (k >= ordinary.items.len) break;
        const c = ordinary.items[k].comp;
        k += 1;
        out.appendAssumeCapacity(if (lone(st, d.instances.items(.id)[loc.row], pin))
            .{ .name = pin, .value = "not connected", .tone = .warn }
        else
            .{ .name = pin, .value = try netText(s, st, c) });
    }
    return out.items;
}

/// The net instance `rec` gives inherited pin `pin` itself, if it does.
fn inherited(rec: *const RecordBuf, pin: []const u8) ?[]const u8 {
    for (rec.attrs) |a| {
        if (!std.mem.eql(u8, a.key, "inherit") or a.values.len < 2) continue;
        if (std.mem.eql(u8, a.values[0], pin)) return a.values[1];
    }
    return null;
}

/// Whether the checks say that nothing is on pin `pin` of instance `id`.
fn lone(st: *const elab.CellState, id: doc.ObjId, pin: []const u8) bool {
    const name = st.names.find(pin) orelse return false;
    for (st.violations.rows.items) |v| {
        if (v.code == .W004 and v.param == name and v.object == id) return true;
    }
    return false;
}

/// The name of component `c` as the netlist has it (`d[3:0]`).
fn netText(s: Allocator, st: *const elab.CellState, c: u32) Allocator.Error![]const u8 {
    assert(c < st.nets.net_name.items.len);
    return s.dupe(u8, st.names.get(st.nets.net_name.items[c]));
}

/// The net object `key` is on, and the instance pins that are.
fn net(
    s: Allocator,
    d: *const doc.Document,
    st: *const elab.CellState,
    key: ObjKey,
) Allocator.Error![]const Line {
    const c = try net_members.componentOf(s, d, st, key, .{ 0, 0 }, 0) orelse return &.{};
    assert(c < st.nets.net_name.items.len);
    const on = try net_members.members(s, d, st, &.{c});
    var text: std.ArrayList(u8) = .empty;
    for (on.pins, on.rows, 0..) |p, row, i| {
        if (i == NAMED) {
            try text.appendSlice(s, ", ...");
            break;
        }
        const inst = d.strings.get(d.instances.items(.name)[row]);
        try text.print(s, "{s}{s}.{s}", .{ if (i > 0) ", " else "", inst, p.name });
    }
    if (on.pins.len == 0) try text.appendSlice(s, "no pin");
    return s.dupe(Line, &.{
        .{ .name = "Name", .value = try netText(s, st, c) },
        .{ .name = "On it", .value = text.items },
    });
}
