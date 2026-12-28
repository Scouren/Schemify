//! Definitions: one definition's rows in, a shared or new `Defs` row with its ports, inherited
//! pins, `ignore short` merges and instance rows out; every definition's name; and the param tuple
//! text.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const format = @import("../format/format.zig");
const names_mod = @import("names.zig");
const nets = @import("nets.zig");
const values = @import("values.zig");
const tables = @import("tables.zig");
const prepare = @import("prepare.zig");
const impls = @import("impls.zig");
const Name = names_mod.Name;
const Names = names_mod.Names;
const NO_NAME = names_mod.NONE;
const Val = values.Val;
const Elaborator = prepare.Elaborator;
const NONE = values.NONE;

/// One instance row of a definition being built; `conn`/`params` index the `DefRows`.
const RowTmp = struct {
    name: Name,
    /// The name's first 8 bytes big-endian, zero-padded (the sort's first key).
    prefix: u64,
    id: doc.ObjId,
    target: tables.Target,
    ignore: nets.Ignore,
    conn: [2]u32,
    params: [2]u32,
};

/// One param of one instance row being built.
const ParamEntry = struct { name: Name, text: Name, value: Val, flags: u8 };

/// An inherited pin and the net it defaults to.
pub const InheritedPin = struct { pin: Name, default: Name };

/// The rows of one definition being built.
pub const DefRows = struct {
    rows: std.ArrayList(RowTmp) = .empty,
    conn: std.ArrayList(Name) = .empty,
    params: std.ArrayList(ParamEntry) = .empty,
    /// Inherited pins the subtree reaches this definition with.
    propagated: std.ArrayList(InheritedPin) = .empty,

    /// Frees the lists.
    pub fn deinit(r: *DefRows, gpa: Allocator) void {
        assert(r.rows.items.len <= r.rows.capacity);
        r.rows.deinit(gpa);
        r.conn.deinit(gpa);
        r.params.deinit(gpa);
        r.propagated.deinit(gpa);
    }
};

/// A param tuple: its canonical text (in the elaborator's arena) and its non-computed params sorted
/// by name with their value texts.
pub const Tuple = struct {
    key: []const u8,
    names: std.ArrayList(Name) = .empty,
    texts: std.ArrayList(Name) = .empty,

    /// Frees the lists.
    pub fn deinit(t: *Tuple, gpa: Allocator) void {
        assert(t.names.items.len == t.texts.items.len);
        t.names.deinit(gpa);
        t.texts.deinit(gpa);
    }
};

/// The canonical text of cell `ci`'s param tuple for `vals`: non-computed params as `k=v`,
/// sorted bytewise by name, joined by spaces; strings quoted (cached-text escapes).
pub fn tuple(e: *Elaborator, ci: u32, vals: []const Val) Allocator.Error!Tuple {
    const gpa = e.gpa;
    const f = &e.out.cells.items[ci];
    const names = &e.out.names;
    const Pair = struct { name: Name, quoted: []const u8, plain: []const u8 };
    var pairs: std.ArrayList(Pair) = .empty;
    defer pairs.deinit(gpa);
    var tmp: std.heap.ArenaAllocator = .init(gpa);
    defer tmp.deinit();
    const ta = tmp.allocator();
    const np = @min(f.param_name.items.len, vals.len);
    assert(f.param_computed.items.len == f.param_name.items.len);
    try pairs.ensureTotalCapacity(gpa, np);
    for (0..np) |k| {
        if (f.param_computed.items[k]) continue;
        // tidy: allow(missing-reserve) one arena buffer per param, written once by one call
        var plain: std.ArrayList(u8) = .empty;
        if (vals[k].isErr()) try plain.append(
            ta,
            '?',
        ) else try vals[k].writeText(ta, names, &plain);
        var quoted = plain;
        if (vals[k] == .str) {
            quoted = .empty;
            try values.cachedText(vals[k], ta, names, &quoted);
        }
        pairs.appendAssumeCapacity(
            .{ .name = f.param_name.items[k], .quoted = quoted.items, .plain = plain.items },
        );
    }
    assert(pairs.items.len <= np);
    std.mem.sort(Pair, pairs.items, names, struct {
        fn less(n: *const Names, a: Pair, b: Pair) bool {
            return std.mem.order(u8, n.get(a.name), n.get(b.name)) == .lt;
        }
    }.less);
    // tidy: allow(missing-reserve) the text's length depends on the value texts (arena-owned)
    var key: std.ArrayList(u8) = .empty;
    for (pairs.items, 0..) |p, i| {
        if (i > 0) try key.append(e.ar(), ' ');
        try key.print(e.ar(), "{s}={s}", .{ names.get(p.name), p.quoted });
    }
    var out: Tuple = .{ .key = key.items };
    errdefer out.deinit(gpa);
    try nets.reserveEach(gpa, pairs.items.len, .{ &out.names, &out.texts });
    for (pairs.items) |p| {
        out.names.appendAssumeCapacity(p.name);
        out.texts.appendAssumeCapacity(try names.intern(gpa, p.plain));
    }
    assert(out.names.items.len <= f.param_name.items.len);
    return out;
}

/// Where a definition is built: what decides its memoization and its inherited ports.
pub const Place = struct { sensitive: bool, is_top: bool };

/// The memo key `(cell, tuple text)` in the arena.
pub fn memoKey(e: *Elaborator, ci: u32, key: []const u8) Allocator.Error![]const u8 {
    assert(ci < e.out.cells.items.len);
    const k = try std.fmt.allocPrint(e.ar(), "{d}\x00{s}", .{ ci, key });
    assert(k.len > key.len);
    return k;
}

/// Returns the definition of cell `ci` with `t` and the rows `body`: an existing one with
/// the same children signature, else a new `Defs` row.
pub fn finishDef(
    e: *Elaborator,
    ci: u32,
    t: *const Tuple,
    body: *DefRows,
    place: Place,
) Allocator.Error!u32 {
    const gpa = e.gpa;
    assert(ci < e.out.cells.items.len);
    assert(t.names.items.len == t.texts.items.len);
    const order = try rowOrder(e, body.rows.items);
    defer gpa.free(order);
    var sig: std.ArrayList(u8) = .empty;
    try sig.print(e.ar(), "{d}\x00{s}\x00", .{ ci, t.key });
    if (!place.is_top) for (order) |i| {
        const r = body.rows.items[i];
        switch (r.target) {
            .def => |d| try sig.print(e.ar(), "{s}=d{d},", .{ e.out.names.get(r.name), d }),
            .leaf => |l| try sig.print(e.ar(), "{s}=l{d},", .{ e.out.names.get(r.name), l }),
        }
    };
    if (e.by_key.get(sig.items)) |d| {
        if (!place.sensitive) try e.memo.put(gpa, try memoKey(e, ci, t.key), d);
        return d;
    }
    const d: u32 = @intCast(e.out.defs.cell.items.len);
    const defs = &e.out.defs;
    try defs.param_name.appendSlice(gpa, t.names.items);
    try defs.param_text.appendSlice(gpa, t.texts.items);
    try ports(e, ci, body, place.is_top);
    var short = false;
    for (body.rows.items) |r| short = short or r.ignore == .short;
    if (short) try shortNets(e, body, defs.port_start.items[defs.port_start.items.len - 1]);
    try defs.body.append(gpa, try impls.defBody(e, ci));
    try defs.cell.append(gpa, ci);
    try impls.pushDefCode(e, ci);
    try defs.name.append(gpa, NO_NAME);
    try e.def_key.append(gpa, t.key);
    try defs.param_start.append(gpa, @intCast(defs.param_name.items.len));
    try defs.port_start.append(gpa, @intCast(defs.port_net.items.len));
    try defs.inh_start.append(gpa, @intCast(defs.inh_pin.items.len));
    try instRows(e, body, order);
    try defs.inst_start.append(gpa, @intCast(e.out.insts.name.items.len));
    try e.by_key.put(gpa, sig.items, d);
    if (!place.sensitive) try e.memo.put(gpa, try memoKey(e, ci, t.key), d);
    assert(defs.inst_start.items.len == defs.cell.items.len + 1);
    return d;
}

/// The rows by name text (stable): a radix sort of (prefix, row) keys, then runs of equal
/// prefixes by text.
fn rowOrder(e: *Elaborator, rows: []const RowTmp) Allocator.Error![]u32 {
    const gpa = e.gpa;
    const keys = try gpa.alloc(names_mod.KeyIdx, rows.len);
    defer gpa.free(keys);
    const tmp = try gpa.alloc(names_mod.KeyIdx, rows.len);
    defer gpa.free(tmp);
    for (keys, rows, 0..) |*k, r, i| k.* = .{ .key = r.prefix, .idx = @intCast(i) };
    const sorted = names_mod.radixSort(keys, tmp);
    var run: std.ArrayList(names_mod.NameTag) = .empty;
    defer run.deinit(gpa);
    var lo: usize = 0;
    while (lo < sorted.len) {
        var hi = lo + 1;
        while (hi < sorted.len and sorted[hi].key == sorted[lo].key) hi += 1;
        if (hi - lo > 1) {
            run.clearRetainingCapacity();
            try run.ensureUnusedCapacity(gpa, hi - lo);
            for (sorted[lo..hi]) |k| {
                run.appendAssumeCapacity(.{ .name = rows[k.idx].name, .tag = k.idx });
            }
            e.out.names.sortByText(run.items);
            for (sorted[lo..hi], run.items) |*k, r| k.idx = r.tag;
        }
        lo = hi;
    }
    assert(lo == sorted.len);
    const order = try gpa.alloc(u32, rows.len);
    for (order, sorted) |*o, k| o.* = k.idx;
    assert(order.len == rows.len);
    return order;
}

/// Ports: ordinary non-alias pins, declared inherited pins, propagated inherited pins.
fn ports(e: *Elaborator, ci: u32, body: *DefRows, is_top: bool) Allocator.Error!void {
    const gpa = e.gpa;
    const defs = &e.out.defs;
    const f = &e.out.cells.items[ci];
    const cn = &e.out.nets.items[ci].?;
    assert(f.pin_inherit.items.len == f.pin_name.items.len);
    // Each declared inherited pin, then each propagated one, adds one inherited port.
    const inh_max = f.pin_name.items.len + body.propagated.items.len;
    try nets.reserveEach(gpa, inh_max, .{ &defs.inh_pin, &defs.inh_default });
    for (0..f.pin_name.items.len) |p| {
        if (f.pin_inherit.items[p] != NO_NAME or f.pin_alias.items[p] != NONE) continue;
        try defs.port_net.ensureUnusedCapacity(gpa, cn.port(p).len);
        for (cn.port(p)) |b| defs.port_net.appendAssumeCapacity(cn.bit_name.items[b]);
    }
    assert(defs.inh_pin.items.len == defs.inh_default.items.len);
    for (0..f.pin_name.items.len) |p| {
        if (f.pin_inherit.items[p] == NO_NAME) continue;
        try defs.port_net.ensureUnusedCapacity(gpa, cn.port(p).len);
        for (cn.port(p)) |b| defs.port_net.appendAssumeCapacity(cn.bit_name.items[b]);
        defs.inh_pin.appendAssumeCapacity(f.pin_name.items[p]);
        defs.inh_default.appendAssumeCapacity(f.pin_inherit.items[p]);
    }
    if (is_top) return;
    var extra: std.ArrayList(names_mod.NameTag) = .empty;
    defer extra.deinit(gpa);
    try extra.ensureTotalCapacity(gpa, body.propagated.items.len);
    for (body.propagated.items, 0..) |pin, k| {
        var declared = false;
        for (f.pin_name.items, f.pin_inherit.items) |n, inh| {
            declared = declared or (n == pin.pin and inh != NO_NAME);
        }
        if (!declared) extra.appendAssumeCapacity(.{ .name = pin.pin, .tag = @intCast(k) });
    }
    e.out.names.sortByText(extra.items);
    var tmp: std.ArrayList(Name) = .empty;
    defer tmp.deinit(gpa);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    for (extra.items) |x| {
        const ip = body.propagated.items[x.tag];
        tmp.clearRetainingCapacity();
        _ = try e.expandName(ip.pin, &tmp, &buf);
        const cn2 = &e.out.nets.items[ci].?;
        try defs.port_net.ensureUnusedCapacity(gpa, tmp.items.len);
        for (tmp.items) |b| {
            defs.port_net.appendAssumeCapacity(if (cn2.bit(b)) |n| cn2.bit_name.items[n] else b);
        }
        defs.inh_pin.appendAssumeCapacity(ip.pin);
        defs.inh_default.appendAssumeCapacity(ip.default);
    }
    assert(defs.inh_pin.items.len == defs.inh_default.items.len);
}

fn instRows(e: *Elaborator, body: *const DefRows, order: []const u32) Allocator.Error!void {
    const gpa = e.gpa;
    const i = &e.out.insts;
    assert(order.len == body.rows.items.len);
    try nets.reserveEach(gpa, order.len, .{
        &i.name, &i.id, &i.target, &i.ignore, &i.conn_start, &i.param_start,
    });
    var nconn: usize = 0;
    var nparam: usize = 0;
    for (body.rows.items) |r| {
        nconn += r.conn[1] - r.conn[0];
        nparam += r.params[1] - r.params[0];
    }
    try i.conn.ensureUnusedCapacity(gpa, nconn);
    try nets.reserveEach(gpa, nparam, .{
        &i.param_name, &i.param_text, &i.param_val, &i.param_flags,
    });
    for (order) |o| {
        const r = body.rows.items[o];
        i.name.appendAssumeCapacity(r.name);
        i.id.appendAssumeCapacity(r.id);
        i.target.appendAssumeCapacity(r.target);
        i.ignore.appendAssumeCapacity(r.ignore);
        i.conn.appendSliceAssumeCapacity(body.conn.items[r.conn[0]..r.conn[1]]);
        i.conn_start.appendAssumeCapacity(@intCast(i.conn.items.len));
        for (body.params.items[r.params[0]..r.params[1]]) |p| {
            i.param_name.appendAssumeCapacity(p.name);
            i.param_text.appendAssumeCapacity(p.text);
            i.param_val.appendAssumeCapacity(p.value);
            i.param_flags.appendAssumeCapacity(p.flags);
        }
        i.param_start.appendAssumeCapacity(@intCast(i.param_name.items.len));
    }
    assert(i.param_start.items.len == i.name.items.len + 1);
}

/// `ignore short` rows: all nets of a shorted row become one net, renamed everywhere in the
/// definition to the set's best name (global, a port, then bytewise).
fn shortNets(e: *Elaborator, body: *DefRows, port0: u32) Allocator.Error!void {
    const gpa = e.gpa;
    const names = &e.out.names;
    const pts = e.out.defs.port_net.items[port0..];
    var ids: std.ArrayList(Name) = .empty;
    defer ids.deinit(gpa);
    assert(port0 <= e.out.defs.port_net.items.len);
    try ids.ensureTotalCapacity(gpa, body.conn.items.len + pts.len);
    for (body.rows.items) |r| for (body.conn.items[r.conn[0]..r.conn[1]]) |n| {
        if (n != NO_NAME) ids.appendAssumeCapacity(n);
    };
    for (pts) |n| if (n != NO_NAME) ids.appendAssumeCapacity(n);
    const set = names_mod.sortDedup(ids.items);
    const parent = try gpa.alloc(u32, set.len);
    defer gpa.free(parent);
    for (parent, 0..) |*p, i| p.* = @intCast(i);
    for (body.rows.items) |r| {
        if (r.ignore != .short) continue;
        var first: u32 = NONE;
        for (body.conn.items[r.conn[0]..r.conn[1]]) |n| {
            if (n == NO_NAME) continue;
            if (first == NONE) first = idx(set, n) else nets.@"union"(parent, first, idx(set, n));
        }
    }
    const best = try gpa.dupe(Name, set);
    defer gpa.free(best);
    // Name classes by set index: 0 global, 1 a port, 2 the rest (one pass, not a scan of
    // the ports per comparison).
    const class = try gpa.alloc(u8, set.len);
    defer gpa.free(class);
    for (set, class) |n, *c| c.* = if (nets.glob(e.globals.items, names, n)) 0 else 2;
    for (pts) |n| if (n != NO_NAME) {
        const j = idx(set, n);
        if (class[j] == 2) class[j] = 1;
    };
    for (set, 0..) |a, i| {
        const r = nets.find(parent, @intCast(i));
        const b = best[r];
        const ra = class[i];
        const rb = class[idx(set, b)];
        if (ra < rb or (ra == rb and std.mem.order(
            u8,
            names.get(a),
            names.get(b),
        ) == .lt)) best[r] = a;
    }
    for (body.rows.items) |r| for (body.conn.items[r.conn[0]..r.conn[1]]) |*n| {
        if (n.* != NO_NAME) n.* = best[nets.find(parent, idx(set, n.*))];
    };
    for (pts) |*n| {
        if (n.* != NO_NAME) n.* = best[nets.find(parent, idx(set, n.*))];
    }
    assert(best.len == set.len);
}

fn idx(set: []const Name, n: Name) u32 {
    assert(n != NO_NAME);
    const i = std.sort.binarySearch(Name, set, n, nets.orderName).?;
    assert(set[i] == n);
    return @intCast(i);
}

/// Names every definition, then gives each adjacent pair of equal names 13 digits (30-bit
/// collisions; only adjacent pairs).
pub fn nameDefs(e: *Elaborator) Allocator.Error!void {
    const gpa = e.gpa;
    const nd = e.out.defs.cell.items.len;
    assert(e.def_key.items.len == nd);
    var base: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    defer base.deinit(gpa);
    try bases(e, &base);
    var group: std.StringHashMapUnmanaged(u32) = .empty;
    defer group.deinit(gpa);
    assert(base.count() <= nd);
    const gkeys = try gpa.alloc([]const u8, nd);
    defer gpa.free(gkeys);
    try group.ensureTotalCapacity(gpa, @intCast(nd));
    for (0..nd) |d| {
        gkeys[d] = try memoKey(e, e.out.defs.cell.items[d], e.def_key.items[d]);
        const g = group.getOrPutAssumeCapacity(gkeys[d]);
        if (!g.found_existing) g.value_ptr.* = 0;
        g.value_ptr.* += 1;
    }
    const texts = try gpa.alloc([]const u8, nd);
    defer gpa.free(texts);
    for (0..nd) |d| {
        const ci = e.out.defs.cell.items[d];
        _ = try e.defaults(ci);
        const extended = group.get(gkeys[d]).? > 1;
        const dk = e.data.items[ci].default_key.?;
        const is_default = !extended and std.mem.eql(u8, dk, e.def_key.items[d]);
        texts[d] = "";
        // tidy: allow(missing-reserve) an arena name buffer per definition, written once
        var name: std.ArrayList(u8) = .empty;
        try name.appendSlice(e.ar(), base.get(ci).?);
        if (!is_default) {
            texts[d] = try defText(e, d, extended);
            try name.appendSlice(e.ar(), "__");
            try names_mod.pushBase32(e.ar(), format.fnv1a64(format.FNV_OFFSET, texts[d]), 6, &name);
        }
        e.out.defs.name.items[d] = try e.intern(name.items);
    }
    try collisions(e, &base, texts);
    assert(e.out.defs.name.items.len == nd);
}

fn defText(e: *Elaborator, d: usize, extended: bool) Allocator.Error![]const u8 {
    assert(d < e.def_key.items.len);
    assert(d + 1 < e.out.defs.inst_start.items.len);
    // tidy: allow(missing-reserve) the text's length depends on the instance names (arena-owned)
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(e.ar(), e.def_key.items[d]);
    if (!extended) return text.items;
    try text.append(e.ar(), '|');
    const n = &e.out.names;
    const s = e.out.defs.inst_start.items;
    for (s[d]..s[d + 1]) |r| {
        try text.print(e.ar(), "{s}=", .{n.get(e.out.insts.name.items[r])});
        switch (e.out.insts.target.items[r]) {
            .def => |c| try text.appendSlice(e.ar(), n.get(e.out.defs.name.items[c])),
            .leaf => |l| {
                const f = &e.out.cells.items[e.out.impls.cell.items[l]];
                try text.print(
                    e.ar(),
                    "{s}:{s}",
                    .{ n.get(f.cell), n.get(f.impl_name.items[e.out.impls.index.items[l]]) },
                );
            },
        }
        try text.append(e.ar(), ',');
    }
    assert(text.items.len > e.def_key.items[d].len);
    return text.items;
}

/// Base name per used cell: its stem, plus `__` and 6 base32 digits of its display name
/// when two used cells share the stem.
fn bases(e: *Elaborator, out: *std.AutoHashMapUnmanaged(u32, []const u8)) Allocator.Error!void {
    const gpa = e.gpa;
    var per_stem: std.AutoHashMapUnmanaged(Name, u32) = .empty;
    defer per_stem.deinit(gpa);
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(gpa);
    const nd: u32 = @intCast(e.out.defs.cell.items.len);
    try seen.ensureTotalCapacity(gpa, nd);
    try per_stem.ensureTotalCapacity(gpa, nd);
    for (e.out.defs.cell.items) |ci| {
        if (seen.getOrPutAssumeCapacity(ci).found_existing) continue;
        const g = per_stem.getOrPutAssumeCapacity(e.out.cells.items[ci].stem);
        if (!g.found_existing) g.value_ptr.* = 0;
        g.value_ptr.* += 1;
    }
    assert(out.count() == 0);
    try out.ensureTotalCapacity(gpa, seen.count());
    var it = seen.keyIterator();
    while (it.next()) |ci| { // order-free: one entry per cell
        const f = &e.out.cells.items[ci.*];
        // tidy: allow(missing-reserve) an arena name buffer per cell, written once
        var b: std.ArrayList(u8) = .empty;
        try b.appendSlice(e.ar(), e.out.names.get(f.stem));
        if (per_stem.get(f.stem).? > 1) {
            try b.appendSlice(e.ar(), "__");
            try names_mod.pushBase32(
                e.ar(),
                format.fnv1a64(format.FNV_OFFSET, e.out.names.get(f.cell)),
                6,
                &b,
            );
        }
        out.putAssumeCapacity(ci.*, b.items);
    }
    assert(out.count() == seen.count());
}

fn collisions(
    e: *Elaborator,
    base: *const std.AutoHashMapUnmanaged(u32, []const u8),
    texts: []const []const u8,
) Allocator.Error!void {
    const gpa = e.gpa;
    const nd = texts.len;
    assert(nd == e.out.defs.name.items.len);
    const order = try gpa.alloc(names_mod.NameTag, nd);
    defer gpa.free(order);
    for (order, 0..) |*o, d| o.* = .{ .name = e.out.defs.name.items[d], .tag = @intCast(d) };
    e.out.names.sortByText(order);
    for (0..nd -| 1) |w| {
        const a = order[w].tag;
        const b = order[w + 1].tag;
        if (e.out.defs.name.items[a] != e.out.defs.name.items[b]) continue;
        for ([_]u32{ a, b }) |d| {
            // tidy: allow(missing-reserve) an arena name buffer per colliding definition
            var name: std.ArrayList(u8) = .empty;
            try name.print(e.ar(), "{s}__", .{base.get(e.out.defs.cell.items[d]).?});
            try names_mod.pushBase32(
                e.ar(),
                format.fnv1a64(format.FNV_OFFSET, texts[d]),
                13,
                &name,
            );
            e.out.defs.name.items[d] = try e.intern(name.items);
        }
    }
    for (e.out.defs.name.items) |n| assert(n != NO_NAME);
}
