//! Bit nets in, `CellNets`' row outputs out: connections (`ignore open` rows unconnected), own pin
//! and `inherit` override bits, one component row per component, the component of every wire,
//! label, port and instance pin, and each bit's connection count. O(slots + nodes).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const names_mod = @import("names.zig");
const nets = @import("nets.zig");
const bits = @import("bits.zig");
const Names = names_mod.Names;
const CellNets = nets.CellNets;
const NONE: u32 = std.math.maxInt(u32);

/// Writes the row outputs (see the file comment).
pub fn outputs(
    gpa: Allocator,
    in: bits.In,
    bn: *const bits.BitNets,
    names: *Names,
    cn: *CellNets,
) Allocator.Error!void {
    const cx = in.cx;
    const geo = in.geo;
    const sl = &bn.slots;
    assert(cn.bit_name.items.len == bn.count);
    assert(cn.net_name.items.len == 0);
    try mapSlots(gpa, bn, sl.conn.items, &cn.conns);
    try cn.port_bit_start.appendSlice(gpa, sl.port_start.items);
    try mapSlots(gpa, bn, sl.port.items, &cn.port_bits);
    try cn.inh_bit_start.appendSlice(gpa, sl.inh_start.items);
    try mapSlots(gpa, bn, sl.inh.items, &cn.inh_bits);
    for (cn.ignore.items, 0..) |mode, i| {
        if (mode != .open) continue;
        @memset(cn.conns.items[cn.conn_start.items[i]..cn.conn_start.items[i + 1]], nets.NO_NET);
    }
    try componentRows(gpa, in, bn, names, cn);
    const comp = geo.comp.items;
    const d = cx.doc;
    try cn.wire_net.ensureTotalCapacity(gpa, d.wires.len);
    for (0..d.wires.len) |w| cn.wire_net.appendAssumeCapacity(comp[2 * w]);
    try cn.label_net.appendSlice(gpa, comp[geo.labels0..][0..d.labels.len]);
    try cn.port_net.appendSlice(gpa, comp[geo.ports0..][0..d.ports.len]);
    try cn.pin_net.appendSlice(gpa, comp[geo.pins0..geo.labels0]);
    const ni = d.instances.len;
    try cn.pin_start.ensureTotalCapacity(gpa, ni + 1);
    cn.pin_start.appendAssumeCapacity(0);
    var k: usize = 0;
    for (0..ni) |i| {
        while (k < geo.pin_inst.items.len and geo.pin_inst.items[k] == i) k += 1;
        cn.pin_start.appendAssumeCapacity(@intCast(k));
    }
    assert(k == cn.pin_net.items.len);
    try cn.bit_conns.appendNTimes(gpa, 0, cn.bit_name.items.len);
    for ([_][]const u32{ cn.conns.items, cn.port_bits.items, cn.inh_bits.items }) |list| {
        for (list) |b| {
            if (b != nets.NO_NET) cn.bit_conns.items[b] += 1;
        }
    }
    assert(cn.net_bit_start.items.len == cn.net_width.items.len);
}

fn mapSlots(
    gpa: Allocator,
    bn: *const bits.BitNets,
    from: []const u32,
    to: *std.ArrayList(u32),
) Allocator.Error!void {
    assert(to.items.len == 0);
    try to.ensureTotalCapacity(gpa, from.len);
    for (from) |s| to.appendAssumeCapacity(if (s == NONE) nets.NO_NET else bn.net_of[s]);
    assert(to.items.len == from.len);
}

/// One row per component: name (best source text; unnamed width 1: its bit's name; wider:
/// `net_<key>`), width, pins, bits, global.
fn componentRows(
    gpa: Allocator,
    in: bits.In,
    bn: *const bits.BitNets,
    names: *Names,
    cn: *CellNets,
) Allocator.Error!void {
    const comps = in.comps;
    const src = in.src;
    const sl = &bn.slots;
    assert(cn.net_name.items.len == 0);
    const s = &in.cx.doc.strings;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const nc = comps.width.len;
    try cn.net_name.ensureTotalCapacity(gpa, nc);
    try cn.net_width.ensureTotalCapacity(gpa, nc);
    try cn.net_pins.ensureTotalCapacity(gpa, nc);
    try cn.net_bit_start.ensureTotalCapacity(gpa, nc);
    try cn.net_global.ensureTotalCapacity(gpa, nc);
    try cn.net_bits.ensureTotalCapacity(gpa, sl.start[nc]);
    for (0..nc) |c| {
        const width = comps.width[c];
        const name = if (comps.best[c] != NONE) src.text.items[comps.best[c]] else if (width == 1)
            cn.bit_name.items[bn.net_of[sl.start[c]]]
        else blk: {
            buf.clearRetainingCapacity();
            try nets.writeKey(gpa, comps.key[c], s, &buf);
            break :blk try names.intern(gpa, buf.items);
        };
        assert(width <= std.math.maxInt(u16));
        cn.net_name.appendAssumeCapacity(name);
        cn.net_width.appendAssumeCapacity(@intCast(width));
        cn.net_pins.appendAssumeCapacity(comps.pins[c]);
        cn.net_bit_start.appendAssumeCapacity(@intCast(cn.net_bits.items.len));
        var global: u8 = 0;
        for (sl.start[c]..sl.start[c + 1]) |x| {
            const b = bn.net_of[x];
            cn.net_bits.appendAssumeCapacity(b);
            global |= cn.bit_global.items[b];
        }
        cn.net_global.appendAssumeCapacity(global);
    }
    assert(cn.net_name.items.len == nc);
}
