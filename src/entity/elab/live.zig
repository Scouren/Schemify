//! Live connectivity of an open document: what lets `CellState` patch its `CellNets` per edit,
//! recomputing only the components and bits the edit touches. A 100k-object cell has ~300k nodes;
//! an edit touches a handful.
//!
//! The algorithm: an edit names the objects it removes, adds or changes (a diff of each
//! table's id column plus the records the ops name). Every component holding one of
//! their nodes is dirty: its findings and the counts its pins gave its bits are taken
//! out and its handle is freed. The region is the surviving nodes of the dirty components
//! plus the new nodes; a flood over point and segment queries joins the region (a clean
//! component it reaches becomes dirty too), and each piece is rebuilt with `connect`'s
//! rules. Untouched components keep their handle, name and bits. Cells where names merge
//! beyond one name per bit (`merged`) are rebuilt per edit.
//!
//! This file holds the state, its seeding and the row checks; `live_patch.zig` runs an
//! edit, `live_comps.zig` keeps components and bits, `live_index.zig` the spatial index.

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
const connect = @import("connect.zig");
const ordset = @import("ordset.zig");
const live_index = @import("live_index.zig");
const live_comps = @import("live_comps.zig");
const live_patch = @import("live_patch.zig");
const Name = names_mod.Name;
const Names = names_mod.Names;
const NO_NAME = names_mod.NONE;
const Iface = iface_mod.Iface;
const Violation = violations.Violation;
const CellNets = nets.CellNets;
const ObjId = doc.ObjId;
pub const NONE: u32 = std.math.maxInt(u32);

/// What one patch reads (`cx`, as the full pass saw it: `cx.globals` is `Live.globals`) and
/// writes (`cn`, `names`).
pub const Edit = struct {
    gpa: Allocator,
    cx: connect.Cx,
    cn: *CellNets,
    names: *Names,
};

/// What a node is.
pub const Kind = enum(u8) { wire, pin, label, port, noconn };

/// Row-mirrored tables, in this order.
pub const WIRES = 0;
pub const LABELS = 1;
pub const PORTS = 2;
pub const NOCONNS = 3;
pub const INSTS = 4;

/// The incremental state (see the file comment).
pub const Live = struct {
    // ---- nodes (stable handles; a dead node has `comp == NONE` and is in no index)
    x: std.ArrayList(i32) = .empty,
    y: std.ArrayList(i32) = .empty,
    kind: std.ArrayList(Kind) = .empty,
    /// Document row of the owning object.
    row: std.ArrayList(u32) = .empty,
    /// Wire end (0, 1) or interface pin index.
    sub: std.ArrayList(u16) = .empty,
    comp: std.ArrayList(u32) = .empty,
    /// Circular list of each component's nodes.
    next: std.ArrayList(u32) = .empty,
    /// Region stamp of the current edit.
    mark: std.ArrayList(u32) = .empty,
    /// Union-find parent while the region is joined.
    uf: std.ArrayList(u32) = .empty,
    dead: usize = 0,
    // ---- spatial index: nodes by (x, y, node) and (y, x, node); wires by
    // (y, xmin, xmax, first) and (x, ymin, ymax, first); diagonal first nodes
    by_x: ordset.OrdSet = .{},
    by_y: ordset.OrdSet = .{},
    hw: ordset.OrdSet = .{},
    vw: ordset.OrdSet = .{},
    dw: std.ArrayList(u32) = .empty,
    // ---- document rows: id column mirror and first node, per table
    ids: [5]std.ArrayList(u32) = @splat(.empty),
    first: [5]std.ArrayList(u32) = @splat(.empty),
    global_labels: usize = 0,
    /// Names made global by `global true` labels (sorted), as `connect` got them.
    globals: std.ArrayList(Name) = .empty,
    // ---- components
    head: std.ArrayList(u32) = .empty,
    named: std.ArrayList(bool) = .empty,
    // tidy: allow(nested-growable) few findings per component; flattened rows would need a
    // rebuild per patch
    found: std.ArrayList(std.ArrayList(Violation)) = .empty,
    cmark: std.ArrayList(u32) = .empty,
    free_comps: std.ArrayList(u32) = .empty,
    // ---- bits
    slots: std.ArrayList(u32) = .empty,
    real: std.ArrayList(u32) = .empty,
    other: std.ArrayList(u32) = .empty,
    bmark: std.ArrayList(u32) = .empty,
    free_bits: std.ArrayList(u32) = .empty,
    // ---- findings no component or bit owns
    fixed: std.ArrayList(Violation) = .empty,
    ports: std.ArrayList(Violation) = .empty,
    /// `net_bits` entries of live components (the rest is garbage).
    live_bits: usize = 0,
    empty: Name = NO_NAME,
    merged: bool = false,
    /// `netcheck.modelOnly` when it was built: no findings about bits and ports.
    model_only: bool = false,
    epoch: u32 = 0,
    // ---- per-edit scratch
    touched: std.ArrayList(u32) = .empty,
    region: std.ArrayList(u32) = .empty,
    gone: std.ArrayList(Violation) = .empty,
    new: std.ArrayList(Violation) = .empty,

    pub const update = live_patch.update;

    /// Frees everything.
    pub fn deinit(lv: *Live, gpa: Allocator) void {
        assert(lv.x.items.len == lv.y.items.len);
        assert(lv.kind.items.len == lv.x.items.len);
        for (lv.found.items) |*f| f.deinit(gpa);
        inline for (@typeInfo(Live).@"struct".field_names) |f| {
            const T = @TypeOf(@field(lv, f));
            if (T == [5]std.ArrayList(u32)) {
                for (&@field(lv, f)) |*l| l.deinit(gpa);
            } else if (T != usize and T != u32 and T != bool) {
                @field(lv, f).deinit(gpa);
            }
        }
        lv.* = undefined;
    }

    /// Builds the incremental state from a full pass: `seed` and `found` (each finding
    /// owned per `seed.owner`) are `connectSeeded`'s, `cn` its result and `w.cx` what it
    /// was given. Takes `seed`'s lists. O(n) in nodes.
    // tidy: allow-fn(allocation-in-loop) each finding goes to its owner's list; how many each
    // owner gets depends on the findings
    pub fn init(
        w: Edit,
        seed: *nets.Seed,
        found: []const Violation,
    ) Allocator.Error!Live {
        const gpa = w.gpa;
        const cn = w.cn;
        assert(found.len == seed.owner.items.len);
        assert(seed.named.items.len == cn.net_name.items.len);
        const nc = cn.net_name.items.len;
        const d = w.cx.doc;
        var lv: Live = .{
            .empty = try w.names.intern(gpa, ""),
            .merged = seed.merged,
            .model_only = netcheck.modelOnly(w.cx, w.names),
            .live_bits = cn.net_bits.items.len,
        };
        errdefer lv.deinit(gpa);
        try lv.globals.appendSlice(gpa, w.cx.globals);
        try lv.found.appendNTimes(gpa, .empty, nc);
        for (found, seed.owner.items) |v, o| switch (o) {
            nets.OWN_STATIC => try lv.fixed.append(gpa, v),
            nets.OWN_PORTS => try lv.ports.append(gpa, v),
            nets.OWN_BITS => {}, // recomputed from the counts
            else => try lv.found.items[o].append(gpa, v),
        };
        std.mem.swap(std.ArrayList(u32), &lv.real, &seed.real);
        std.mem.swap(std.ArrayList(u32), &lv.other, &seed.other);
        std.mem.swap(std.ArrayList(bool), &lv.named, &seed.named);
        const nb = cn.bit_name.items.len;
        try lv.bmark.appendNTimes(gpa, 0, nb);
        try lv.slots.appendNTimes(gpa, 0, nb);
        try lv.cmark.appendNTimes(gpa, 0, nc);
        for (0..nc) |c| {
            if (!lv.named.items[c]) continue;
            for (cn.bitsOf(c)) |b| lv.slots.items[b] += 1;
        }
        for (cn.port_bits.items) |b| lv.slots.items[b] += 1;
        for (cn.inh_bits.items) |b| lv.slots.items[b] += 1;
        for (0..5) |t| {
            const ids = tableIds(d, t);
            try lv.ids[t].ensureTotalCapacity(gpa, ids.len);
            for (ids) |id| lv.ids[t].appendAssumeCapacity(@backingInt(id));
        }
        if (lv.merged) return lv; // never patched: only the findings and id mirrors are kept
        try lv.seedNodes(w, seed);
        assert(lv.kind.items.len == lv.x.items.len);
        assert(lv.first[INSTS].items.len == d.instances.len);
        return lv;
    }

    fn seedNodes(lv: *Live, w: Edit, seed: *nets.Seed) Allocator.Error!void {
        const gpa = w.gpa;
        const d = w.cx.doc;
        const n = seed.px.items.len;
        const nc = w.cn.net_name.items.len;
        assert(seed.comp.items.len == n);
        assert(lv.kind.items.len == 0);
        try lv.kind.ensureTotalCapacity(gpa, n);
        try lv.row.ensureTotalCapacity(gpa, n);
        try lv.sub.ensureTotalCapacity(gpa, n);
        for (0..seed.pins0) |v| lv.pushNode(.wire, @intCast(v / 2), @intCast(v % 2));
        for (0..seed.labels0 - seed.pins0) |k| lv.pushNode(
            .pin,
            seed.pin_inst.items[k],
            seed.pin_pin.items[k],
        );
        const runs = [_]struct { Kind, u32, usize }{
            .{ .label, seed.labels0, seed.ports0 },
            .{ .port, seed.ports0, seed.noconns0 },
            .{ .noconn, seed.noconns0, n },
        };
        for (runs) |r| for (r[1]..r[2]) |v| lv.pushNode(r[0], @intCast(v - r[1]), 0);
        std.mem.swap(std.ArrayList(u32), &lv.comp, &seed.comp);
        try lv.head.appendNTimes(gpa, NONE, nc);
        const tail = try gpa.alloc(u32, nc);
        defer gpa.free(tail);
        @memset(tail, NONE);
        try lv.next.appendNTimes(gpa, NONE, n);
        for (0..n) |v| {
            const c = lv.comp.items[v];
            if (lv.head.items[c] == NONE) {
                lv.head.items[c] = @intCast(v);
            } else lv.next.items[tail[c]] = @intCast(v);
            tail[c] = @intCast(v);
        }
        for (0..nc) |c| lv.next.items[tail[c]] = lv.head.items[c];
        try lv.mark.appendNTimes(gpa, 0, n);
        try lv.uf.appendNTimes(gpa, 0, n);
        try lv.seedIndex(w, seed);
        const len = [_]u32{ @intCast(
            d.wires.len,
        ), @intCast(d.labels.len), @intCast(d.ports.len), @intCast(d.noconns.len) };
        const base = [_]u32{ 0, seed.labels0, seed.ports0, seed.noconns0 };
        for (0..4) |t| {
            assert(lv.first[t].items.len == 0);
            try lv.first[t].ensureUnusedCapacity(gpa, len[t]);
            for (0..len[t]) |r| lv.first[t].appendAssumeCapacity(
                if (t == WIRES) @intCast(2 * r) else base[t] + @as(u32, @intCast(r)),
            );
        }
        const ps = w.cn.pin_start.items;
        try lv.first[INSTS].ensureTotalCapacity(gpa, ps.len - 1);
        for (ps[0 .. ps.len - 1]) |p| lv.first[INSTS].appendAssumeCapacity(seed.pins0 + p);
        var global_labels: usize = 0;
        for (0..d.labels.len) |l| global_labels += @intFromBool(nets.labelIsGlobal(d, l));
        lv.global_labels += global_labels;
        assert(lv.next.items.len == n);
        assert(lv.kind.items.len == n);
    }

    fn pushNode(lv: *Live, kind: Kind, row: u32, sub: u16) void {
        assert(lv.row.items.len == lv.kind.items.len);
        assert(lv.sub.items.len == lv.kind.items.len);
        lv.kind.appendAssumeCapacity(kind);
        lv.row.appendAssumeCapacity(row);
        lv.sub.appendAssumeCapacity(sub);
    }

    /// The index from the seed's sorted runs, then every wire.
    fn seedIndex(lv: *Live, w: Edit, seed: *nets.Seed) Allocator.Error!void {
        const gpa = w.gpa;
        const n = seed.px.items.len;
        assert(seed.xy.items.len == n);
        const keys = try gpa.alloc(u128, n);
        defer gpa.free(keys);
        for (seed.xy.items, keys) |e, *k| {
            const p = nets.unkey(e.key);
            k.* = ordset.pack3(p[0], p[1], e.idx);
        }
        try lv.by_x.fromSorted(gpa, keys);
        if (seed.yx.items.len == n) {
            for (seed.yx.items, keys) |e, *k| {
                const p = nets.unkey(e.key);
                k.* = ordset.pack3(p[0], p[1], e.idx);
            }
        } else {
            for (keys, 0..) |*k, v| k.* = ordset.pack3(
                seed.py.items[v],
                seed.px.items[v],
                @intCast(v),
            );
            std.mem.sortUnstable(u128, keys, {}, std.sort.asc(u128));
        }
        try lv.by_y.fromSorted(gpa, keys);
        std.mem.swap(std.ArrayList(i32), &lv.x, &seed.px);
        std.mem.swap(std.ArrayList(i32), &lv.y, &seed.py);
        for (0..w.cx.doc.wires.len) |k| try live_index.indexWire(lv, gpa, @intCast(2 * k));
        assert(lv.by_x.count == n);
    }

    /// Whether `d`'s instance rows differ from the ones this state was built on.
    pub fn instancesMoved(lv: *const Live, d: *const doc.Document) bool {
        assert(lv.ids.len == INSTS + 1);
        return firstChange(lv.ids[INSTS].items, tableIds(d, INSTS)) != null;
    }

    /// Whether `d`'s wire, label, port or noconn rows differ from the mirrors.
    pub fn rowsMoved(lv: *const Live, d: *const doc.Document) bool {
        for (0..INSTS) |t| if (firstChange(lv.ids[t].items, tableIds(d, t)) != null) return true;
        assert(lv.ids.len == 5);
        return false;
    }

    /// Patches the element names of instances `ids` (their `name` changed) and the `E009`
    /// rows of every name they left or took, appending the findings removed and added to
    /// `out`. False when a rename changes an element count, its old name was too wide, the
    /// new name is too wide, or the instance is gone: the caller rebuilds.
    // tidy: allow-fn(allocation-in-loop) an instance's element count is known only once its
    // row is found; `now` is cleared and reused
    pub fn rename(
        lv: *Live,
        w: Edit,
        ids: []const ObjId,
        out: *violations.Delta,
    ) Allocator.Error!bool {
        const gpa = w.gpa;
        const d = w.cx.doc;
        const cn = w.cn;
        assert(cn.elem_start.items.len == d.instances.len + 1);
        var touched: std.ArrayList(Name) = .empty;
        defer touched.deinit(gpa);
        var now: std.ArrayList(Name) = .empty;
        defer now.deinit(gpa);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        for (ids) |id| {
            const i = (d.findId(id) orelse return false).row;
            for (lv.fixed.items) |v| if (v.code == .E011 and v.object == id) return false;
            now.clearRetainingCapacity();
            _ = netexpr.expand(
                gpa,
                d.strings.get(d.instances.items(.name)[i]),
                w.names,
                &now,
                &buf,
            ) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooWide => return false,
            };
            const a = cn.elem_start.items[i];
            const b = cn.elem_start.items[i + 1];
            if (now.items.len != b - a) return false;
            try touched.appendSlice(gpa, cn.elem_name.items[a..b]);
            try touched.appendSlice(gpa, now.items);
            @memcpy(cn.elem_name.items[a..b], now.items);
        }
        const t = names_mod.sortDedup(touched.items);
        try out.gone.ensureUnusedCapacity(gpa, lv.fixed.items.len);
        var kept: usize = 0;
        for (lv.fixed.items) |v| {
            if (v.code == .E009 and contains(t, v.param)) out.gone.appendAssumeCapacity(v) else {
                lv.fixed.items[kept] = v;
                kept += 1;
            }
        }
        lv.fixed.shrinkRetainingCapacity(kept);
        assert(kept <= lv.fixed.capacity);
        try lv.duplicates(w, t, out);
        return true;
    }

    /// `connect`'s E009 rule over the touched names: every element after the first of its
    /// name (in id order) is a duplicate.
    fn duplicates(
        lv: *Live,
        w: Edit,
        t: []const Name,
        out: *violations.Delta,
    ) Allocator.Error!void {
        const gpa = w.gpa;
        const d = w.cx.doc;
        const cn = w.cn;
        const ElemId = netcheck.ElemId;
        var elems: std.ArrayList(ElemId) = .empty;
        defer elems.deinit(gpa);
        // ponytail: one scan of every element per rename; an index by name if renames in
        // huge cells show up in profiles.
        const ids = d.instances.items(.id);
        try elems.ensureTotalCapacity(gpa, cn.elem_name.items.len);
        for (0..ids.len) |i| for (cn.elems(i)) |e| {
            if (contains(t, e)) elems.appendAssumeCapacity(.{ .name = e, .id = ids[i] });
        };
        std.mem.sortUnstable(ElemId, elems.items, &d.strings, netcheck.lessElem);
        assert(elems.items.len <= cn.elem_name.items.len);
        const added0 = out.added.items.len;
        try lv.fixed.ensureUnusedCapacity(gpa, elems.items.len);
        try out.added.ensureUnusedCapacity(gpa, elems.items.len);
        for (1..@max(1, elems.items.len)) |k| {
            const e = elems.items[k];
            if (elems.items[k - 1].name != e.name) continue;
            const v = try netcheck.usedTwice(gpa, w.names, w.cx.own.cell, e);
            lv.fixed.appendAssumeCapacity(v);
            out.added.appendAssumeCapacity(v);
        }
        assert(out.added.items.len - added0 <= elems.items.len);
    }

    /// Every connectivity finding, owner by owner (what a full check pass starts from).
    pub fn rows(
        lv: *const Live,
        gpa: Allocator,
        cn: *const CellNets,
        own: *const Iface,
        names: *Names,
        out: *std.ArrayList(Violation),
    ) Allocator.Error!void {
        assert(lv.found.items.len == cn.net_name.items.len);
        assert(lv.real.items.len == cn.bit_name.items.len);
        var total = lv.fixed.items.len + lv.ports.items.len;
        for (lv.found.items) |f| total += f.items.len;
        try out.ensureUnusedCapacity(gpa, total);
        out.appendSliceAssumeCapacity(lv.fixed.items);
        for (lv.found.items) |f| out.appendSliceAssumeCapacity(f.items);
        for (0..cn.bit_name.items.len) |b| {
            const sink: live_comps.Sink = .{ .gpa = gpa, .names = names, .out = out };
            if (cn.bit_name.items[b] != NO_NAME) try live_comps.bitRows(lv, b, cn, own, sink);
        }
        try out.appendSlice(gpa, lv.ports.items);
    }
};

fn contains(sorted: []const Name, n: Name) bool {
    assert(sorted.len < 2 or sorted[0] < sorted[1]);
    return std.sort.binarySearch(Name, sorted, n, nets.orderName) != null;
}

/// The id column of mirrored table `t`.
pub fn tableIds(d: *const doc.Document, t: usize) []const ObjId {
    assert(t <= INSTS);
    return switch (t) {
        WIRES => d.wires.items(.id),
        LABELS => d.labels.items(.id),
        PORTS => d.ports.items(.id),
        NOCONNS => d.noconns.items(.id),
        else => d.instances.items(.id),
    };
}

/// The first row where `old` and `ids` differ (or only one has), or null.
fn firstChange(old: []const u32, ids: []const ObjId) ?usize {
    const n = @min(old.len, ids.len);
    assert(n <= old.len);
    const raw: []const u32 = @ptrCast(ids[0..n]);
    // tidy: hot
    for (old[0..n], raw, 0..) |o, d, j| if (o != d) return j;
    if (old.len != ids.len) return n;
    return null;
}

/// Appends the rows where `old` and `ids` differ, and the rows only one of them has.
pub fn changedRows(
    gpa: Allocator,
    old: []const u32,
    ids: []const ObjId,
    out: *std.ArrayList(usize),
) Allocator.Error!void {
    const CHUNK = 64;
    const before = out.items.len;
    const n = @min(old.len, ids.len);
    const raw: []const u32 = @ptrCast(ids[0..n]);
    var i: usize = 0;
    while (i < n) : (i += CHUNK) {
        const end = @min(i + CHUNK, n);
        var diff: u32 = 0;
        for (old[i..end], raw[i..end]) |o, d| diff |= o ^ d;
        if (diff == 0) continue;
        try out.ensureUnusedCapacity(gpa, end - i);
        for (i..end) |j| if (old[j] != raw[j]) out.appendAssumeCapacity(j);
    }
    try out.ensureUnusedCapacity(gpa, @max(old.len, ids.len) - n);
    for (n..@max(old.len, ids.len)) |j| out.appendAssumeCapacity(j);
    assert(out.items.len - before <= @max(old.len, ids.len));
}

/// The geometric (non-inherited) pins of `f` in order: an instance's node `k` is the k-th.
pub fn geometricCount(f: *const Iface) u32 {
    var n: u32 = 0;
    for (f.pin_inherit.items) |p| n += @intFromBool(p == NO_NAME);
    assert(n <= f.pin_name.items.len);
    return n;
}
