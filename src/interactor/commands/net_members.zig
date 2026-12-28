//! What sits on a net, read from the active cell's elab state: the names of a component's bits, the
//! world position of an instance's pins with their components, the component an object is on, and
//! every wire, label, port and pin on a set of components. Pure reads over `*const` tables.
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const selection = @import("../../entity/selection/selection.zig");
const Document = doc.Document;
const CellState = elab.CellState;
const ObjKey = selection.ObjKey;
const Pt = selection.Pt;

/// A pin placed in the world: its net component, its index among the instance's ordinary
/// pins, where it is and its name.
pub const PinAt = struct { comp: u32, pin: u32, at: Pt, name: []const u8 };

/// Every object on a set of components: drawn objects (sorted keys) and instance pins
/// `(instance row, pin, at)`.
pub const Members = struct {
    keys: []ObjKey = &.{},
    pins: []const PinAt = &.{},
    rows: []const u32 = &.{},
};

/// The name of bit `k` of component `c` (`c` is a component of `cell`).
pub fn bitName(cell: *const CellState, c: u32, k: usize) []const u8 {
    const bits = cell.nets.bitsOf(c);
    assert(k < bits.len);
    return cell.names.get(cell.nets.bit_name.items[bits[k]]);
}

/// The bit name of component `c` that keys it across the hierarchy (its first bit); empty
/// for a hole (a component an edit freed: elab patches nets in place).
pub fn netName(cell: *const CellState, c: u32) []const u8 {
    assert(c < cell.nets.net_width.items.len);
    const bits = cell.nets.bitsOf(c);
    assert((bits.len == 0) == (cell.nets.net_width.items[c] == 0));
    return if (bits.len == 0) "" else bitName(cell, c, 0);
}

/// Appends the ordinary pins of instance row `i` (none for an unresolved instance), in
/// pin order. Asserts the state was elaborated from `d`.
pub fn pinsOf(
    gpa: Allocator,
    d: *const Document,
    cell: *const CellState,
    i: usize,
    out: *std.ArrayList(PinAt),
) Allocator.Error!void {
    assert(i < d.instances.len);
    assert(i < cell.inst_iface.items.len); // the state is of this document
    const at = cell.inst_iface.items[i];
    if (at == elab.values.NONE) return;
    const f = &cell.ifaces.items[at];
    const comps = cell.nets.pins(i);
    const row = d.instances.get(i);
    var k: u32 = 0;
    for (0..f.pin_name.items.len) |p| {
        if (f.pin_inherit.items[p] != elab.names.NONE) continue;
        if (k >= comps.len) break;
        const w = elab.nets.place(f.pin_x.items[p], f.pin_y.items[p], row.orient, row.x, row.y);
        const name = cell.names.get(f.pin_name.items[p]);
        try out.append(gpa, .{ .comp = comps[k], .pin = k, .at = w, .name = name });
        k += 1;
    }
    assert(k <= comps.len);
}

/// The component of object `key`: a wire's, label's or port's net; an instance's pin nearest
/// `near` within `tol` milli-units. Null for anything else.
pub fn componentOf(
    gpa: Allocator,
    d: *const Document,
    cell: *const CellState,
    key: ObjKey,
    near: Pt,
    tol: i64,
) Allocator.Error!?u32 {
    assert(tol >= 0);
    const loc = d.findId(@fromBackingInt(key.key())) orelse return null;
    assert(loc.table == key.table());
    const n = &cell.nets;
    const row = loc.row;
    const comp: ?u32 = switch (key.table()) {
        .wires => if (row < n.wire_net.items.len) n.wire_net.items[row] else null,
        .labels => if (row < n.label_net.items.len) n.label_net.items[row] else null,
        .ports => if (row < n.port_net.items.len) n.port_net.items[row] else null,
        .instances => return try pinNear(gpa, d, cell, row, near, tol),
        else => null,
    };
    const c = comp orelse return null;
    if (c >= n.net_name.items.len) return null;
    return c;
}

fn pinNear(
    gpa: Allocator,
    d: *const Document,
    cell: *const CellState,
    row: u32,
    near: Pt,
    tol: i64,
) Allocator.Error!?u32 {
    assert(tol >= 0);
    if (row >= cell.inst_iface.items.len) return null;
    var pins: std.ArrayList(PinAt) = .empty;
    defer pins.deinit(gpa);
    try pinsOf(gpa, d, cell, row, &pins);
    var best: ?usize = null;
    var best_d: i64 = std.math.maxInt(i64);
    for (pins.items, 0..) |p, k| {
        const dx = @as(i64, p.at[0]) - near[0];
        const dy = @as(i64, p.at[1]) - near[1];
        const dist = dx *| dx +| dy *| dy;
        if (dist < best_d) {
            best_d = dist;
            best = k;
        }
    }
    const k = best orelse return null;
    if (best_d > tol * tol) return null;
    return pins.items[k].comp;
}

/// Every wire, label, port and instance pin on components `comps` (sorted, distinct), in
/// `a`. One pass over the three tables and the instance pins.
pub fn members(
    a: Allocator,
    d: *const Document,
    cell: *const CellState,
    comps: []const u32,
) Allocator.Error!Members {
    assert(std.sort.isSorted(u32, comps, {}, std.sort.asc(u32)));
    var keys: std.ArrayList(ObjKey) = .empty;
    var pins: std.ArrayList(PinAt) = .empty;
    var rows: std.ArrayList(u32) = .empty;
    if (comps.len == 0) return .{};
    const n = &cell.nets;
    const tables = [_]struct { t: doc.TableId, ids: []const doc.ObjId, net: []const u32 }{
        .{ .t = .wires, .ids = d.wires.items(.id), .net = n.wire_net.items },
        .{ .t = .labels, .ids = d.labels.items(.id), .net = n.label_net.items },
        .{ .t = .ports, .ids = d.ports.items(.id), .net = n.port_net.items },
    };
    for (tables) |t| {
        assert(t.ids.len == t.net.len);
        for (t.ids, t.net) |id, c| {
            if (isOn(comps, c)) try keys.append(a, ObjKey.init(t.t, @backingInt(id)));
        }
    }
    const rows_n = @min(d.instances.len, cell.inst_iface.items.len);
    for (0..rows_n) |i| {
        const at = pins.items.len;
        try pinsOf(a, d, cell, i, &pins);
        var w = at;
        for (pins.items[at..]) |p| if (isOn(comps, p.comp)) {
            pins.items[w] = p;
            try rows.append(a, @intCast(i));
            w += 1;
        };
        pins.shrinkRetainingCapacity(w);
    }
    std.mem.sortUnstable(ObjKey, keys.items, {}, ObjKey.lessThan);
    assert(rows.items.len == pins.items.len);
    return .{ .keys = keys.items, .pins = pins.items, .rows = rows.items };
}

fn isOn(comps: []const u32, c: u32) bool {
    return std.sort.binarySearch(u32, comps, c, orderU32) != null;
}

fn orderU32(k: u32, x: u32) std.math.Order {
    return std.math.order(k, x);
}
