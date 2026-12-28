//! Components and their names in, bit nets out: every component bit, own pin bit and `inherit`
//! override bit is a slot; slots merge by equal name and by `ignore short`; each merged set is a
//! bit net, named by its best name (global, port, label; then bytewise) or `net_<id>[k]`.
//!
//! Every list here is scratch in the caller's arena except the `CellNets` columns (`gpa`) and the
//! domain counts (the seed's allocator).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const names_mod = @import("names.zig");
const netexpr = @import("netexpr.zig");
const nets = @import("nets.zig");
const iface_mod = @import("iface.zig");
const violations = @import("violations.zig");
const connect = @import("connect.zig");
const Name = names_mod.Name;
const Names = names_mod.Names;
const NO_NAME = names_mod.NONE;
const CellNets = nets.CellNets;
const NetKey = nets.NetKey;
const Cx = connect.Cx;
const NONE: u32 = std.math.maxInt(u32);

/// The slots of one `connect` run: component bits first (`start[c]..start[c + 1]`), then
/// one per own pin bit and per override bit.
pub const Slots = struct {
    start: []u32,
    count: u32,
    /// Every named slot; sorted by (name, slot) by `merge`.
    pairs: std.ArrayList(NamedSlot) = .empty,
    port_start: std.ArrayList(u32) = .empty,
    port: std.ArrayList(u32) = .empty,
    inh_start: std.ArrayList(u32) = .empty,
    inh: std.ArrayList(u32) = .empty,
    /// Slot of each connection (`CellNets.conn_start` layout), `NONE` unconnected.
    conn: std.ArrayList(u32) = .empty,
    /// The slot and domain of every instance pin bit.
    domain: std.ArrayList(SlotDomain) = .empty,
};

/// A slot that carries a bit name.
const NamedSlot = struct { name: Name, slot: u32, class: u8 };

/// The domain of an instance pin bit's slot (`W010`).
const SlotDomain = struct { slot: u32, domain: iface_mod.Domain };

/// The slots merged into bit nets.
pub const BitNets = struct {
    slots: Slots,
    /// Bit net of each slot.
    net_of: []u32,
    /// Bit nets in all (dense).
    count: u32,
};

/// Instance pin bits on each bit net, by domain (`W010`).
pub const DomainCounts = struct {
    real: std.ArrayList(u32),
    other: std.ArrayList(u32),
};

/// What `slots` reads besides the outputs.
pub const In = struct {
    cx: Cx,
    geo: *const nets.Seed,
    comps: connect.Comps,
    src: *const connect.Sources,
};

/// Where `slots`' phases write: names, the `CellNets` columns and the findings.
const Out = struct { names: *Names, cn: *CellNets, found: *connect.Found };

/// Lays out the slots: component bits (named by usable sources), own pins, `inherit`
/// overrides and every instance connection with its bus slicing. `E011` findings go to
/// `found`.
pub fn slots(
    gpa: Allocator,
    arena: Allocator,
    in: In,
    names: *Names,
    cn: *CellNets,
    found: *connect.Found,
) Allocator.Error!Slots {
    const nc = in.comps.width.len;
    const start = try arena.alloc(u32, nc + 1);
    start[0] = 0;
    for (0..nc) |c| start[c + 1] = start[c] + in.comps.width[c];
    var sl: Slots = .{ .start = start, .count = start[nc] };
    try sl.port_start.append(arena, 0);
    try sl.inh_start.append(arena, 0);
    const src = in.src;
    for (0..src.comp.items.len) |k| {
        if (!src.usable[k]) continue;
        const c = src.comp.items[k];
        for (src.bitsOf(k), 0..) |b, j| {
            const cls = classOf(in.cx, names, b, src.class.items[k]);
            try sl.pairs.append(
                arena,
                .{ .name = b, .slot = sl.start[c] + @as(u32, @intCast(j)), .class = cls },
            );
        }
    }
    const own = in.cx.own;
    for (0..own.pin_name.items.len) |p| {
        const first = try nameSlots(&sl, arena, in.cx, own.bits(p), nets.PORT, names);
        for (first..sl.count) |s| try sl.port.append(arena, @intCast(s));
        try sl.port_start.append(arena, @intCast(sl.port.items.len));
    }
    const out: Out = .{ .names = names, .cn = cn, .found = found };
    try overrides(&sl, gpa, arena, in.cx, out);
    try connections(&sl, gpa, arena, in, out);
    assert(sl.port_start.items.len == own.pin_name.items.len + 1);
    assert(cn.conn_start.items.len == in.cx.doc.instances.len + 1);
    return sl;
}

/// Fresh slots for `text_bits` bound by name in `class`; returns the first.
fn nameSlots(
    sl: *Slots,
    arena: Allocator,
    cx: Cx,
    text_bits: []const Name,
    class: u8,
    names: *const Names,
) Allocator.Error!u32 {
    const first = sl.count;
    try sl.pairs.ensureUnusedCapacity(arena, text_bits.len);
    var count = first;
    for (text_bits) |b| {
        sl.pairs.appendAssumeCapacity(
            .{ .name = b, .slot = count, .class = classOf(cx, names, b, class) },
        );
        count += 1;
    }
    sl.count = count;
    assert(sl.count - first == text_bits.len);
    return first;
}

/// The `inherit <pin> <net>` override slots of every instance (a declared inherited pin
/// checks its width here, `E011`).
// tidy: allow-fn(allocation-in-loop) one row per `inherit` attribute: only this scan counts
// them
fn overrides(
    sl: *Slots,
    gpa: Allocator,
    arena: Allocator,
    cx: Cx,
    out: Out,
) Allocator.Error!void {
    const names = out.names;
    const cn = out.cn;
    const found = out.found;
    const d = cx.doc;
    const s = &d.strings;
    assert(cn.inh_inst.items.len == 0);
    const key = s.find("inherit") orelse return;
    var tmp: std.ArrayList(Name) = .empty;
    defer tmp.deinit(gpa);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const ids = d.instances.items(.id);
    for (d.instances.items(.attrs), 0..) |span, i| {
        for (span.start..span.end()) |a| {
            const vals = d.pool.values(@intCast(a));
            if (d.pool.attr_key.items[a] != key or vals.len != 2) continue;
            const pin = s.get(vals[0]);
            const net = s.get(vals[1]);
            tmp.clearRetainingCapacity();
            _ = netexpr.expand(gpa, net, names, &tmp, &buf) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooWide => {
                    const why = "`{s}` is wider than 65535 bits";
                    const detail = try violations.fmt(gpa, names, why, .{net});
                    try staticE011(found, cx, ids[i], NO_NAME, detail);
                    continue;
                },
            };
            const pin_name = try names.intern(gpa, pin);
            if (declaredWidth(cx, i, pin_name)) |wn| if (wn != tmp.items.len) {
                const detail = try violations.fmt(
                    gpa,
                    names,
                    "inherit `{s}` ({d} bits) set to `{s}` ({d} bits)",
                    .{ pin, wn, net, tmp.items.len },
                );
                try staticE011(found, cx, ids[i], pin_name, detail);
                continue;
            };
            const first = try nameSlots(sl, arena, cx, tmp.items, nets.LABEL, names);
            try cn.inh_inst.append(gpa, @intCast(i));
            try cn.inh_pin.append(gpa, pin_name);
            for (first..sl.count) |x| try sl.inh.append(arena, @intCast(x));
            try sl.inh_start.append(arena, @intCast(sl.inh.items.len));
        }
    }
    assert(sl.inh_start.items.len == cn.inh_inst.items.len + 1);
}

/// Appends an `E011` on `object` that no component owns (`OWN_STATIC`).
fn staticE011(
    found: *connect.Found,
    cx: Cx,
    object: doc.ObjId,
    param: Name,
    detail: Name,
) Allocator.Error!void {
    assert(detail != NO_NAME);
    assert(cx.own.cell != NO_NAME);
    try found.push(nets.OWN_STATIC, .{
        .code = .E011,
        .cell = cx.own.cell,
        .object = object,
        .param = param,
        .detail = detail,
    });
}

/// The width of instance row `i`'s declared inherited pin `pin`, if it has one.
fn declaredWidth(cx: Cx, i: usize, pin: Name) ?usize {
    assert(i < cx.inst_iface.len);
    const f = cx.ifaceOf(i) orelse return null;
    const p = declared(f, pin) orelse return null;
    return f.bits(p).len;
}

/// The inherited pin of `f` named `pin`, if declared.
fn declared(f: *const iface_mod.Iface, pin: Name) ?usize {
    assert(pin != NO_NAME);
    assert(f.pin_inherit.items.len == f.pin_name.items.len);
    for (f.pin_name.items, f.pin_inherit.items, 0..) |n, inh, p| {
        if (n == pin and inh != NO_NAME) return p;
    }
    return null;
}

/// Every instance's connection slots, element by element, by bus slicing.
fn connections(
    sl: *Slots,
    gpa: Allocator,
    arena: Allocator,
    in: In,
    out: Out,
) Allocator.Error!void {
    const names = out.names;
    const cn = out.cn;
    const found = out.found;
    const cx = in.cx;
    const ids = cx.doc.instances.items(.id);
    assert(cn.conn_start.items.len == 0);
    assert(cn.elem_start.items.len == ids.len + 1);
    var node: usize = in.geo.pins0;
    var detail: std.ArrayList(u8) = .empty;
    defer detail.deinit(gpa);
    try cn.conn_start.ensureTotalCapacity(gpa, ids.len + 1);
    for (0..ids.len) |i| {
        cn.conn_start.appendAssumeCapacity(@intCast(sl.conn.items.len));
        const f = cx.ifaceOf(i) orelse continue;
        const elems: usize = cn.elem_start.items[i + 1] - cn.elem_start.items[i];
        const stride: usize = f.bits_total;
        const base = sl.conn.items.len;
        try sl.conn.appendNTimes(arena, NONE, elems * stride);
        for (0..f.pin_name.items.len) |p| {
            if (f.pin_inherit.items[p] != NO_NAME) continue;
            const c = in.geo.comp.items[node];
            node += 1;
            const w = f.bits(p).len;
            const sliced = nets.slicing(w, elems, in.comps.width[c]) orelse {
                detail.clearRetainingCapacity();
                try nets.slicingDetail(
                    gpa,
                    names.get(f.pin_name.items[p]),
                    w,
                    elems,
                    in.comps.width[c],
                    &detail,
                );
                try found.push(c, .{
                    .code = .E011,
                    .cell = cx.own.cell,
                    .object = ids[i],
                    .param = f.pin_name.items[p],
                    .detail = try names.intern(gpa, detail.items),
                });
                continue;
            };
            try sl.domain.ensureUnusedCapacity(arena, elems * w);
            for (0..elems) |e| for (0..w) |j| {
                const b = if (sliced) e * w + j else j;
                const slot = sl.start[c] + @as(u32, @intCast(b));
                sl.conn.items[base + e * stride + f.pin_off.items[p] + j] = slot;
                sl.domain.appendAssumeCapacity(.{ .slot = slot, .domain = f.pin_domain.items[p] });
            };
        }
    }
    cn.conn_start.appendAssumeCapacity(@intCast(sl.conn.items.len));
    assert(node == in.geo.labels0);
}

/// Merges slots of equal names, then the connections of each `ignore short` instance, and
/// numbers the merged sets densely in slot order.
pub fn merge(arena: Allocator, sl0: Slots, cn: *const CellNets) Allocator.Error!BitNets {
    var sl = sl0;
    assert(cn.conn_start.items.len == cn.ignore.items.len + 1);
    const sp = try arena.alloc(u32, sl.count);
    for (sp, 0..) |*p, i| p.* = @intCast(i);
    std.mem.sortUnstable(NamedSlot, sl.pairs.items, {}, lessPair);
    const pairs = sl.pairs.items;
    for (1..@max(1, pairs.len)) |k| {
        if (pairs[k - 1].name == pairs[k].name) nets.@"union"(sp, pairs[k - 1].slot, pairs[k].slot);
    }
    for (cn.ignore.items, 0..) |mode, i| {
        if (mode != .short) continue;
        const r = sl.conn.items[cn.conn_start.items[i]..cn.conn_start.items[i + 1]];
        var first: u32 = NONE;
        for (r) |s| {
            if (s == NONE) continue;
            if (first == NONE) first = s else nets.@"union"(sp, first, s);
        }
    }
    const net_of = try arena.alloc(u32, sl.count);
    var nb: u32 = 0;
    for (0..sl.count) |slot| {
        const r = nets.find(sp, @intCast(slot));
        if (r == slot) {
            net_of[slot] = nb;
            nb += 1;
        } else net_of[slot] = net_of[r];
    }
    assert(nb <= sl.count);
    return .{ .slots = sl, .net_of = net_of, .count = nb };
}

fn lessPair(_: void, a: NamedSlot, b: NamedSlot) bool {
    assert(a.name != NO_NAME);
    if (a.name != b.name) return a.name < b.name;
    return a.slot < b.slot;
}

/// The bit a still-unnamed bit net takes its generated name from.
const Unnamed = struct { key: NetKey, bit: u32, width: u32 };

/// Names the bit nets: the best named slot's name (class, then bytewise), else
/// `net_<key>[k]` from the smallest (component key, bit index) among its slots. Fills
/// `bit_name`, `bit_global` and `by_name`.
pub fn nameBits(
    gpa: Allocator,
    arena: Allocator,
    in: In,
    bn: *const BitNets,
    names: *Names,
    cn: *CellNets,
) Allocator.Error!void {
    const cx = in.cx;
    const comps = in.comps;
    const sl = &bn.slots;
    assert(sl.start.len == comps.width.len + 1);
    const nb = bn.count;
    const s = &cx.doc.strings;
    const best_class = try arena.alloc(u8, nb);
    @memset(best_class, std.math.maxInt(u8));
    try cn.bit_name.resize(gpa, nb);
    @memset(cn.bit_name.items, NO_NAME);
    const best = cn.bit_name.items;
    for (sl.pairs.items) |p| {
        const b = bn.net_of[p.slot];
        if (p.class < best_class[b] or (p.class == best_class[b] and names.cmp(
            p.name,
            best[b],
        ) == .lt)) {
            best_class[b] = p.class;
            best[b] = p.name;
        }
    }
    const unnamed = try arena.alloc(Unnamed, nb);
    @memset(unnamed, .{ .key = .{ .id = .none, .pin = 0 }, .bit = 0, .width = 1 });
    for (comps.width, 0..) |width, c| for (0..width) |j| {
        const b = bn.net_of[sl.start[c] + j];
        if (best[b] != NO_NAME) continue;
        const held = unnamed[b];
        const take = held.key.id == .none or switch (keyCmp(comps.key[c], held.key, s)) {
            .lt => true,
            .eq => j < held.bit,
            .gt => false,
        };
        if (take) unnamed[b] = .{ .key = comps.key[c], .bit = @intCast(j), .width = width };
    };
    try cn.bit_global.resize(gpa, nb);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..nb) |b| {
        if (best[b] != NO_NAME) {
            cn.bit_global.items[b] = @intFromBool(nets.glob(cx.globals, names, best[b]));
            continue;
        }
        const u = unnamed[b];
        assert(u.key.id != .none);
        text.clearRetainingCapacity();
        try nets.writeKey(gpa, u.key, s, &text);
        if (u.width > 1) try text.print(gpa, "[{d}]", .{u.bit});
        const g = try names.intern(gpa, text.items);
        cn.bit_name.items[b] = g;
        const in_globals = std.sort.binarySearch(Name, cx.globals, g, nets.orderName) != null;
        cn.bit_global.items[b] = @intFromBool(netexpr.isGlobal(text.items) or in_globals);
    }
    try cn.by_name.ensureTotalCapacity(gpa, sl.pairs.items.len);
    for (sl.pairs.items) |p| {
        const n = cn.by_name.items.len;
        if (n > 0 and cn.by_name.items[n - 1].name == p.name) continue;
        cn.by_name.appendAssumeCapacity(.{ .name = p.name, .bit = bn.net_of[p.slot] });
    }
    assert(cn.bit_name.items.len == nb);
}

/// Owned ids sort before pin nodes; then by id text, then pin index.
fn keyCmp(a: NetKey, b: NetKey, s: *const doc.Strings) std.math.Order {
    assert(a.id != .none);
    assert(b.id != .none);
    const pa = a.pin != nets.NONE_PIN;
    const pb = b.pin != nets.NONE_PIN;
    if (pa != pb) return if (pa) .gt else .lt;
    const o = nets.idCmp(a.id, b.id, s);
    if (o != .eq) return o;
    return std.math.order(a.pin, b.pin);
}

/// Instance pin bits on each bit net in the `real` domain and in the others (`W010`).
pub fn domains(sa: Allocator, bn: *const BitNets) Allocator.Error!DomainCounts {
    var out: DomainCounts = .{ .real = .empty, .other = .empty };
    try out.real.appendNTimes(sa, 0, bn.count);
    try out.other.appendNTimes(sa, 0, bn.count);
    for (bn.slots.domain.items) |d| {
        const b = bn.net_of[d.slot];
        if (d.domain == .real) out.real.items[b] += 1 else out.other.items[b] += 1;
    }
    var total: u64 = 0;
    for (out.real.items, out.other.items) |r, o| total += @as(u64, r) + o;
    assert(total == bn.slots.domain.items.len);
    return out;
}

/// A slot's class: `GLOBAL` when bit `b` is global, else `class`.
fn classOf(cx: Cx, names: *const Names, b: Name, class: u8) u8 {
    assert(class <= nets.LABEL);
    return if (nets.glob(cx.globals, names, b)) nets.GLOBAL else class;
}
