//! Components and bits of live connectivity: a dirty component in, its findings, pin counts and
//! bits taken out; a region piece in, a component built with `connect`'s rules (naming, widths, bus
//! slicing, `W004`, `E011`) out. Handles are recycled through free lists, so untouched components
//! keep theirs.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const names_mod = @import("names.zig");
const netexpr = @import("netexpr.zig");
const nets = @import("nets.zig");
const iface_mod = @import("iface.zig");
const violations = @import("violations.zig");
const netcheck = @import("netcheck.zig");
const live = @import("live.zig");
const Live = live.Live;
const Edit = live.Edit;
const Name = names_mod.Name;
const Names = names_mod.Names;
const NO_NAME = names_mod.NONE;
const Violation = violations.Violation;
const CellNets = nets.CellNets;
const ObjId = doc.ObjId;
const NONE = live.NONE;

/// Whether `pin` adds a pin's counts to its bits or takes them out.
const Tally = enum { add, remove };

/// Takes component `c` out (once per edit): its findings leave, its pins' counts leave its
/// bits, its bits are released, its live nodes join the region and its handle is freed.
pub fn makeDirty(lv: *Live, w: Edit, c: u32) Allocator.Error!void {
    const gpa = w.gpa;
    const cn = w.cn;
    if (lv.cmark.items[c] == lv.epoch) return;
    assert(lv.head.items[c] != NONE);
    const free_before = lv.free_comps.items.len;
    lv.cmark.items[c] = lv.epoch;
    try lv.gone.appendSlice(gpa, lv.found.items[c].items);
    lv.found.items[c].clearRetainingCapacity();
    const start = cn.net_bit_start.items[c];
    const width = cn.net_width.items[c];
    for (start..start + width) |k| try touch(lv, w, cn.net_bits.items[k]);
    const head = lv.head.items[c];
    var v = head;
    while (true) { // ends when the member cycle returns to `head`; bound: the node count
        if (lv.kind.items[v] == .pin) _ = try pin(lv, w, v, c, .remove);
        if (lv.comp.items[v] == c) try enter(lv, gpa, v);
        v = lv.next.items[v];
        if (v == head) break;
    }
    for (start..start + width) |k| {
        const b = cn.net_bits.items[k];
        if (lv.named.items[c]) {
            lv.slots.items[b] -= 1;
            if (lv.slots.items[b] > 0) continue;
        }
        try freeBit(lv, gpa, b, cn);
    }
    lv.live_bits -= width;
    cn.net_name.items[c] = lv.empty;
    cn.net_width.items[c] = 0;
    cn.net_global.items[c] = 0;
    cn.net_pins.items[c] = 0;
    cn.net_bit_start.items[c] = 0;
    lv.head.items[c] = NONE;
    try lv.free_comps.append(gpa, c);
    assert(lv.free_comps.items.len == free_before + 1);
}

/// Node `v` joins this edit's region.
pub fn enter(lv: *Live, gpa: Allocator, v: u32) Allocator.Error!void {
    assert(lv.mark.items[v] != lv.epoch);
    lv.mark.items[v] = lv.epoch;
    lv.uf.items[v] = v;
    try lv.region.append(gpa, v);
    assert(lv.region.items.len <= lv.x.items.len);
}

/// A free component handle (popped, or a new row).
pub fn allocComp(lv: *Live, gpa: Allocator, cn: *CellNets) Allocator.Error!u32 {
    if (lv.free_comps.pop()) |c| {
        assert(lv.head.items[c] == NONE);
        return c;
    }
    const c: u32 = @intCast(cn.net_name.items.len);
    assert(lv.head.items.len == cn.net_name.items.len); // one head per net
    try cn.net_name.append(gpa, lv.empty);
    try cn.net_width.append(gpa, 0);
    try cn.net_global.append(gpa, 0);
    try cn.net_pins.append(gpa, 0);
    try cn.net_bit_start.append(gpa, 0);
    try lv.head.append(gpa, NONE);
    try lv.named.append(gpa, false);
    try lv.found.append(gpa, .empty);
    try lv.cmark.append(gpa, lv.epoch);
    assert(lv.head.items.len == cn.net_name.items.len);
    return c;
}

/// A name source on a component being built: its bit names are `bits[from..to]`.
const Source = struct { class: u8, text: Name, obj: ObjId, from: usize, to: usize };

/// What `scan` learns about a component's members.
const Scan = struct {
    pins: u32 = 0,
    pinw: usize = 1,
    key: nets.NetKey = .{ .id = .none, .pin = 0 },
    srcs: std.ArrayList(Source) = .empty,
    bits: std.ArrayList(Name) = .empty,
    found: std.ArrayList(Violation) = .empty,

    fn deinit(s: *Scan, gpa: Allocator) void {
        s.srcs.deinit(gpa);
        s.bits.deinit(gpa);
        s.found.deinit(gpa);
    }
};

/// Builds component `c` from `members` with `connect`'s rules. False when two names short
/// (`E003`): bits would merge by name, which only a full build handles.
pub fn buildComp(lv: *Live, w: Edit, c: u32, members: []const u32) Allocator.Error!bool {
    const gpa = w.gpa;
    assert(members.len > 0);
    assert(lv.head.items[c] == NONE);
    for (members, 0..) |v, k| {
        lv.next.items[v] = members[(k + 1) % members.len];
        lv.comp.items[v] = c;
    }
    lv.head.items[c] = members[0];
    var sc: Scan = .{};
    defer sc.deinit(gpa);
    try scan(lv, w, members, &sc);
    const best = bestSource(sc.srcs.items, w.names);
    const width = if (best) |b| (try otherNames(w, &sc, b) orelse return false) else sc.pinw;
    assert(width <= std.math.maxInt(u16));
    try compBits(lv, w, c, &sc, best, width);
    try sc.found.ensureUnusedCapacity(gpa, members.len + 1); // one per pin, and the `W004`
    for (members) |v| {
        if (lv.kind.items[v] != .pin) continue;
        if (try pin(lv, w, v, c, .add)) |e| sc.found.appendAssumeCapacity(e);
    }
    const lone = members[0];
    if (members.len == 1 and lv.kind.items[lone] == .pin) {
        const i = lv.row.items[lone];
        const p = w.cx.iface(i).pin_name.items[lv.sub.items[lone]];
        const obj = w.cx.doc.instances.items(.id)[i];
        const row = try netcheck.unconnectedPin(gpa, w.names, w.cx.own.cell, obj, p);
        sc.found.appendAssumeCapacity(row);
    }
    for (members) |v| switch (lv.kind.items[v]) {
        .pin => {
            const i = lv.row.items[v];
            const k = v - lv.first[live.INSTS].items[i];
            w.cn.pin_net.items[w.cn.pin_start.items[i] + k] = c;
        },
        .wire => if (lv.sub.items[v] == 0) writeRow(lv, v, w.cn),
        else => writeRow(lv, v, w.cn),
    };
    try lv.new.appendSlice(gpa, sc.found.items);
    assert(lv.found.items[c].items.len == 0);
    try lv.found.items[c].appendSlice(gpa, sc.found.items);
    return true;
}

/// Counts, naming key and sources (class, text, object, bits) of the members.
fn scan(lv: *const Live, w: Edit, members: []const u32, sc: *Scan) Allocator.Error!void {
    const gpa = w.gpa;
    const d = w.cx.doc;
    const s = &d.strings;
    assert(sc.srcs.items.len == 0);
    var minid: ObjId = .none;
    var pins: u32 = 0;
    var pinw: usize = sc.pinw;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    // At most one source, or one `E011`, per member.
    try sc.srcs.ensureUnusedCapacity(gpa, members.len);
    try sc.found.ensureUnusedCapacity(gpa, members.len);
    for (members) |v| {
        const r = lv.row.items[v];
        var text_sym: ?doc.Sym = null;
        var class: u8 = nets.LABEL;
        const id: ObjId = switch (lv.kind.items[v]) {
            .wire => d.wires.items(.id)[r],
            .noconn => d.noconns.items(.id)[r],
            .label => blk: {
                text_sym = d.labels.items(.text)[r];
                break :blk d.labels.items(.id)[r];
            },
            .port => blk: {
                pins += 1;
                class = nets.PORT;
                text_sym = d.ports.items(.text)[r];
                break :blk d.ports.items(.id)[r];
            },
            .pin => {
                pins += 1;
                const p = lv.sub.items[v];
                pinw = @max(pinw, w.cx.iface(r).bits(p).len);
                const iid = d.instances.items(.id)[r];
                const take = sc.key.id == .none or switch (nets.idCmp(iid, sc.key.id, s)) {
                    .lt => true,
                    .eq => p < sc.key.pin,
                    .gt => false,
                };
                if (take) sc.key = .{ .id = iid, .pin = p };
                continue;
            },
        };
        if (minid == .none or nets.idCmp(id, minid, s) == .lt) minid = id;
        const sym = text_sym orelse continue;
        try addSource(lv, w, sc, &buf, .{ .id = id, .class = class, .text = s.get(sym) });
    }
    sc.pins += pins;
    sc.pinw = pinw;
    if (minid != .none) sc.key = .{ .id = minid, .pin = nets.NONE_PIN };
    assert(sc.key.id != .none);
    assert(sc.srcs.items.len <= members.len);
}

/// A label or port member that names its component.
const Named = struct { id: ObjId, class: u8, text: []const u8 };

/// Expands member `m`'s text into `sc.bits` and records it as a source (`GLOBAL` when every
/// bit is global), or records its `E011` when it is too wide. `scan` reserved the rows.
fn addSource(
    lv: *const Live,
    w: Edit,
    sc: *Scan,
    buf: *std.ArrayList(u8),
    m: Named,
) Allocator.Error!void {
    const gpa = w.gpa;
    assert(sc.srcs.capacity > sc.srcs.items.len);
    assert(sc.found.capacity > sc.found.items.len);
    const before = sc.bits.items.len;
    _ = netexpr.expand(gpa, m.text, w.names, &sc.bits, buf) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooWide => {
            sc.found.appendAssumeCapacity(
                try netcheck.tooWide(gpa, w.names, w.cx.own.cell, m.id, m.text),
            );
            return;
        },
    };
    const global = nets.allGlobal(lv.globals.items, w.names, sc.bits.items[before..]);
    sc.srcs.appendAssumeCapacity(.{
        .class = if (global) nets.GLOBAL else m.class,
        .text = try w.names.intern(gpa, m.text),
        .obj = m.id,
        .from = before,
        .to = sc.bits.items.len,
    });
}

fn bestSource(srcs: []const Source, names: *const Names) ?usize {
    assert(srcs.len < std.math.maxInt(u32));
    var best: ?usize = null;
    for (srcs, 0..) |s, k| {
        const b = best orelse {
            best = k;
            continue;
        };
        const o = srcs[b];
        const better = if (s.class != o.class) s.class < o.class else std.mem.order(
            u8,
            names.get(s.text),
            names.get(o.text),
        ) == .lt;
        if (better) best = k;
    }
    assert((best == null) == (srcs.len == 0));
    return best;
}

/// `E011` for each other name of another width; null when one of the same width differs
/// (a short). Returns the width.
fn otherNames(w: Edit, sc: *Scan, b: usize) Allocator.Error!?usize {
    const srcs = sc.srcs.items;
    assert(b < srcs.len);
    const bb = sc.bits.items[srcs[b].from..srcs[b].to];
    const found0 = sc.found.items.len;
    try sc.found.ensureUnusedCapacity(w.gpa, srcs.len);
    for (srcs, 0..) |s, k| {
        if (k == b) continue;
        const bk = sc.bits.items[s.from..s.to];
        if (std.mem.eql(Name, bk, bb)) continue;
        if (bk.len == bb.len) return null;
        const v: violations.Violation = .{
            .code = .E011,
            .cell = w.cx.own.cell,
            .object = s.obj,
            .param = s.text,
        };
        sc.found.appendAssumeCapacity(
            try netcheck.widthMismatch(w.gpa, w.names, v, bk.len, srcs[b].text, bb.len),
        );
    }
    assert(sc.found.items.len - found0 < srcs.len);
    return bb.len;
}

/// Bits: a named slot is its name's bit; an unnamed slot gets its own. Then the row.
fn compBits(
    lv: *Live,
    w: Edit,
    c: u32,
    sc: *const Scan,
    best: ?usize,
    width: usize,
) Allocator.Error!void {
    const gpa = w.gpa;
    const cn = w.cn;
    const s = &w.cx.doc.strings;
    const start = cn.net_bits.items.len;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    assert(width > 0);
    try cn.net_bits.ensureUnusedCapacity(gpa, width);
    for (0..width) |j| {
        const b = if (best) |k| try namedBit(
            lv,
            w,
            sc.bits.items[sc.srcs.items[k].from + j],
        ) else blk: {
            buf.clearRetainingCapacity();
            try nets.writeKey(gpa, sc.key, s, &buf);
            if (width > 1) try buf.print(gpa, "[{d}]", .{j});
            break :blk try allocBit(lv, w, try w.names.intern(gpa, buf.items));
        };
        cn.net_bits.appendAssumeCapacity(b);
    }
    lv.live_bits += width;
    lv.named.items[c] = best != null;
    cn.net_bit_start.items[c] = @intCast(start);
    cn.net_width.items[c] = @intCast(width);
    cn.net_pins.items[c] = sc.pins;
    var global: u8 = 0;
    for (cn.net_bits.items[start..]) |b| global |= cn.bit_global.items[b];
    cn.net_global.items[c] = global;
    const lone = cn.bit_name.items[cn.net_bits.items[start]];
    cn.net_name.items[c] = if (best) |k| sc.srcs.items[k].text else if (width == 1) lone else blk: {
        buf.clearRetainingCapacity();
        try nets.writeKey(gpa, sc.key, s, &buf);
        break :blk try w.names.intern(gpa, buf.items);
    };
    assert(cn.net_bits.items.len - start == width);
}

/// Writes the row output of the object whose first node is `first`.
pub fn writeRow(lv: *const Live, first: u32, cn: *CellNets) void {
    assert(lv.kind.items[first] != .wire or lv.sub.items[first] == 0);
    const c = lv.comp.items[first];
    assert(c < cn.net_name.items.len);
    const r = lv.row.items[first];
    switch (lv.kind.items[first]) {
        .wire => cn.wire_net.items[r] = c,
        .label => cn.label_net.items[r] = c,
        .port => cn.port_net.items[r] = c,
        .pin, .noconn => {},
    }
}

/// Where findings go: interned in `names`, appended to `out`.
pub const Sink = struct { gpa: Allocator, names: *Names, out: *std.ArrayList(Violation) };

/// `W016`/`W010` of bit `b` from its counts.
pub fn bitRows(
    lv: *const Live,
    b: usize,
    cn: *const CellNets,
    own: *const iface_mod.Iface,
    sink: Sink,
) Allocator.Error!void {
    assert(b < cn.bit_name.items.len);
    assert(cn.bit_conns.items.len == cn.bit_name.items.len);
    if (lv.model_only) return;
    const counts: netcheck.BitCounts = .{
        .conns = cn.bit_conns.items[b],
        .real = lv.real.items[b],
        .other = lv.other.items[b],
        .global = cn.bit_global.items[b] != 0,
    };
    const name = cn.bit_name.items[b];
    try netcheck.bitFindings(sink.gpa, own.cell, name, counts, sink.names, sink.out);
}

/// Records bit `b`'s findings as gone the first time this edit changes it.
fn touch(lv: *Live, w: Edit, b: u32) Allocator.Error!void {
    assert(b < w.cn.bit_name.items.len);
    if (lv.bmark.items[b] == lv.epoch) return;
    lv.bmark.items[b] = lv.epoch;
    try lv.touched.append(w.gpa, b);
    const sink: Sink = .{ .gpa = w.gpa, .names = w.names, .out = &lv.gone };
    if (w.cn.bit_name.items[b] != NO_NAME) try bitRows(lv, b, w.cn, w.cx.own, sink);
    assert(lv.touched.items.len <= w.cn.bit_name.items.len);
}

/// Adds or takes out the connections and domains pin node `v` gives the bits of component
/// `c` (bus slicing). Adding writes its `conns` and returns its `E011` when its width fits
/// neither the net nor a slice of it.
fn pin(lv: *Live, w: Edit, v: u32, c: u32, tally: Tally) Allocator.Error!?Violation {
    const cn = w.cn;
    assert(lv.kind.items[v] == .pin);
    assert(lv.comp.items[v] == c);
    const add = tally == .add;
    const i = lv.row.items[v];
    const p = lv.sub.items[v];
    const f = w.cx.iface(i);
    assert(p < f.pin_name.items.len);
    const wd = f.bits(p).len;
    const elems: usize = cn.elem_start.items[i + 1] - cn.elem_start.items[i];
    const alias = f.pin_alias.items[p] != NONE;
    const base: usize = cn.conn_start.items[i] + f.pin_off.items[p];
    const stride: usize = f.bits_total;
    const net = cn.net_width.items[c];
    const sliced = nets.slicing(wd, elems, net) orelse {
        if (!add) return null;
        if (!alias) for (0..elems) |e| @memset(
            cn.conns.items[base + e * stride ..][0..wd],
            nets.NO_NET,
        );
        var detail: std.ArrayList(u8) = .empty;
        defer detail.deinit(w.gpa);
        try nets.slicingDetail(w.gpa, w.names.get(f.pin_name.items[p]), wd, elems, net, &detail);
        return .{
            .code = .E011,
            .cell = w.cx.own.cell,
            .object = w.cx.doc.instances.items(.id)[i],
            .param = f.pin_name.items[p],
            .detail = try w.names.intern(w.gpa, detail.items),
        };
    };
    const start = cn.net_bit_start.items[c];
    const counted = !alias and cn.ignore.items[i] != .open;
    const dom = if (f.pin_domain.items[p] == .real) lv.real.items else lv.other.items;
    for (0..elems) |e| for (0..wd) |j| {
        const b = cn.net_bits.items[start + if (sliced) e * wd + j else j];
        if (add) dom[b] += 1 else dom[b] -= 1;
        if (!counted) continue;
        if (add) {
            cn.bit_conns.items[b] += 1;
            cn.conns.items[base + e * stride + j] = b;
        } else cn.bit_conns.items[b] -= 1;
    };
    return null;
}

/// A fresh bit named `name` (touched first, so a reused handle's old findings leave).
fn allocBit(lv: *Live, w: Edit, name: Name) Allocator.Error!u32 {
    const gpa = w.gpa;
    const cn = w.cn;
    const b = lv.free_bits.pop() orelse blk: {
        try cn.bit_name.append(gpa, NO_NAME);
        try cn.bit_global.append(gpa, 0);
        try cn.bit_conns.append(gpa, 0);
        try lv.slots.append(gpa, 0);
        try lv.real.append(gpa, 0);
        try lv.other.append(gpa, 0);
        try lv.bmark.append(gpa, 0);
        break :blk @as(u32, @intCast(cn.bit_name.items.len - 1));
    };
    assert(b < cn.bit_name.items.len);
    try touch(lv, w, b);
    assert(cn.bit_name.items[b] == NO_NAME);
    assert(cn.bit_conns.items[b] == 0);
    cn.bit_name.items[b] = name;
    cn.bit_global.items[b] = @intFromBool(nets.glob(lv.globals.items, w.names, name));
    return b;
}

/// The bit named `name`, made when no slot carried it; counts one more slot.
fn namedBit(lv: *Live, w: Edit, name: Name) Allocator.Error!u32 {
    const cn = w.cn;
    assert(name != NO_NAME);
    const at = lowerName(cn.by_name.items, name);
    const b = if (at < cn.by_name.items.len and cn.by_name.items[at].name == name) blk: {
        const b = cn.by_name.items[at].bit;
        try touch(lv, w, b);
        break :blk b;
    } else blk: {
        const b = try allocBit(lv, w, name);
        try cn.by_name.insert(w.gpa, at, .{ .name = name, .bit = b });
        break :blk b;
    };
    lv.slots.items[b] += 1;
    assert(cn.bit_name.items[b] == name);
    return b;
}

fn lowerName(items: []const nets.NameBit, name: Name) usize {
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid].name < name) lo = mid + 1 else hi = mid;
    }
    assert(lo <= items.len);
    if (lo < items.len) assert(items[lo].name >= name);
    return lo;
}

fn freeBit(lv: *Live, gpa: Allocator, b: u32, cn: *CellNets) Allocator.Error!void {
    assert(lv.real.items[b] == 0);
    assert(lv.other.items[b] == 0);
    assert(cn.bit_conns.items[b] == 0);
    const at = lowerName(cn.by_name.items, cn.bit_name.items[b]);
    const by = cn.by_name.items;
    if (at < by.len and by[at].name == cn.bit_name.items[b] and by[at].bit == b) {
        _ = cn.by_name.orderedRemove(at);
    }
    cn.bit_name.items[b] = NO_NAME;
    cn.bit_global.items[b] = 0;
    lv.slots.items[b] = 0;
    try lv.free_bits.append(gpa, b);
}
