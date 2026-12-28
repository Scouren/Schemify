//! Connectivity of one cell: geometry -> connected components ("nets") -> bit nets, with names, bus
//! slicing, iterated instances, inherited connection overrides and `ignore short`. This file holds
//! the spine and its first phases (geometry, components, name sources); `geometry.zig` holds the
//! node sorts and wire joins, `bits.zig` turns components into bit nets, `bit_rows.zig` writes the
//! rows and `netcheck.zig` the findings.
//!
//! Up to 2^22 objects per kind; a 100k-object cell has ~300k nodes. The hot loops are two radix
//! sorts of the nodes ((x, y) and (y, x); the second skipped without horizontal wires) and
//! union-find; diagonal wires take the cheaper of a lattice-point binary search and a scan of the
//! nodes in their x-range. O(n log n) in nodes. Temporaries live in an arena freed on return;
//! outputs (`CellNets`, `Seed`, findings) are `gpa`-owned. this port is serial.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const names_mod = @import("names.zig");
const netexpr = @import("netexpr.zig");
const nets = @import("nets.zig");
const iface_mod = @import("iface.zig");
const violations = @import("violations.zig");
const bits = @import("bits.zig");
const bit_rows = @import("bit_rows.zig");
const netcheck = @import("netcheck.zig");
const geom = @import("geometry.zig");
const Name = names_mod.Name;
const Names = names_mod.Names;
const NO_NAME = names_mod.NONE;
const Iface = iface_mod.Iface;
const Violation = violations.Violation;
const ObjId = doc.ObjId;
const NetKey = nets.NetKey;
const Seed = nets.Seed;
const CellNets = nets.CellNets;
const NONE: u32 = std.math.maxInt(u32);

/// The inputs every phase of one `connect` run reads.
pub const Cx = struct {
    doc: *const doc.Document,
    /// The cell's own interface (ports and inherited pins bind to its pins).
    own: *const Iface,
    ifaces: []const Iface,
    /// Interface of each instance row, `NONE` when unresolved.
    inst_iface: []const u32,
    /// Names made global by `global true` labels, sorted handles.
    globals: []const Name,
    /// The cell is checked, not netlisted from its schematic (`netcheck.modelOnly`).
    checking: bool = false,

    /// The interface of instance row `i` (asserted resolved).
    pub fn iface(cx: Cx, i: usize) *const Iface {
        assert(cx.inst_iface[i] != NONE);
        return &cx.ifaces[cx.inst_iface[i]];
    }

    /// The interface of instance row `i`, if it resolved.
    pub fn ifaceOf(cx: Cx, i: usize) ?*const Iface {
        assert(i < cx.inst_iface.len);
        const k = cx.inst_iface[i];
        if (k == NONE) return null;
        assert(k < cx.ifaces.len);
        return &cx.ifaces[k];
    }
};

/// Findings with their owners (what the editor's patch drops when the owner changes).
pub const Found = struct {
    gpa: Allocator,
    out: *std.ArrayList(Violation),
    /// Owner of each finding appended to `out` since this run began.
    owner: std.ArrayList(u32) = .empty,

    /// Appends finding `v`, owned by `owner`.
    pub fn push(f: *Found, owner: u32, v: Violation) Allocator.Error!void {
        try f.out.ensureUnusedCapacity(f.gpa, 1);
        try f.owner.append(f.gpa, owner);
        f.out.appendAssumeCapacity(v);
        assert(f.owner.items.len > 0);
        assert(f.owner.items.len <= f.out.items.len);
    }
};

/// Per-component facts the naming and width rules read (arena slices).
pub const Comps = struct {
    nodes: []u32,
    /// Instance pins and ports touching it.
    pins: []u32,
    /// Naming key: an owned object id (pin `NONE_PIN`), else its smallest pin node.
    key: []NetKey,
    /// Best name source (`Sources` row), `NONE` when unnamed.
    best: []u32,
    /// Bits it carries: its best name's, else its widest pin's.
    width: []u32,
};

/// Name sources: labels, then ports, each with its bit names (arena lists).
pub const Sources = struct {
    comp: std.ArrayList(u32) = .empty,
    /// `GLOBAL`, `PORT` or `LABEL`.
    class: std.ArrayList(u8) = .empty,
    text: std.ArrayList(Name) = .empty,
    obj: std.ArrayList(ObjId) = .empty,
    start: std.ArrayList(u32) = .empty,
    /// `gpa`-owned (`netexpr.expand` interns with the same allocator).
    bits: std.ArrayList(Name) = .empty,
    /// Whether the source's bits name its component's slots (false: an `E011`).
    usable: []bool = &.{},

    /// The bit names of source `k`.
    pub fn bitsOf(s: *const Sources, k: usize) []const Name {
        assert(k + 1 < s.start.items.len);
        return nets.csr(Name, s.start.items, s.bits.items, k);
    }
};

/// Builds the connectivity of `cx.doc`; findings (`E003 E009 E011 E012 E002 W004 W010
/// W016`) are appended to `out`, details interned in `names`.
pub fn connect(
    gpa: Allocator,
    cx: Cx,
    names: *Names,
    out: *std.ArrayList(Violation),
) Allocator.Error!CellNets {
    assert(cx.inst_iface.len == cx.doc.instances.len);
    return connectSeeded(gpa, cx, names, out, null);
}

/// `connect`, also filling `seed` (the editor's incremental start) when given.
pub fn connectSeeded(
    gpa: Allocator,
    cx: Cx,
    names: *Names,
    out: *std.ArrayList(Violation),
    seed: ?*Seed,
) Allocator.Error!CellNets {
    const ni = cx.doc.instances.len;
    assert(cx.inst_iface.len == ni);
    assert(std.sort.isSorted(Name, cx.globals, {}, std.sort.asc(Name)));
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var found: Found = .{ .gpa = gpa, .out = out };
    defer found.owner.deinit(gpa);
    var cn: CellNets = .{};
    errdefer cn.deinit(gpa);
    try names.reserve(gpa, ni + nodeCount(cx) / 2);
    try netcheck.elementNames(gpa, cx, names, &cn, &found);
    try ignoreModes(gpa, cx.doc, &cn);
    var geo: Seed = .{};
    const sa = if (seed != null) gpa else arena;
    errdefer if (seed != null) geo.deinit(gpa);
    const nc = try geometry(sa, arena, cx, &geo);
    const comps = try components(arena, cx, &geo, nc);
    var src = try sources(gpa, arena, cx, &geo, names, &found);
    defer src.bits.deinit(gpa);
    const merged = try nameComponents(gpa, cx, comps, &src, names, &found);
    const in: bits.In = .{ .cx = cx, .geo = &geo, .comps = comps, .src = &src };
    const sl = try bits.slots(gpa, arena, in, names, &cn, &found);
    const bn = try bits.merge(arena, sl, &cn);
    try bits.nameBits(gpa, arena, in, &bn, names, &cn);
    try bit_rows.outputs(gpa, in, &bn, names, &cn);
    const dom = try bits.domains(sa, &bn);
    const built: netcheck.Built = .{ .geo = &geo, .comps = comps, .cn = &cn, .dom = dom };
    try netcheck.findings(gpa, cx, built, names, &found);
    if (seed) |sd| {
        try geo.named.ensureTotalCapacity(gpa, nc);
        for (comps.best) |b| geo.named.appendAssumeCapacity(b != NONE);
        geo.owner = found.owner;
        found.owner = .empty;
        geo.real = dom.real;
        geo.other = dom.other;
        geo.merged = merged or std.mem.indexOfScalar(nets.Ignore, cn.ignore.items, .short) != null;
        sd.* = geo;
    }
    assert(cn.net_name.items.len == nc);
    assert(cn.bit_name.items.len == bn.count);
    assert(cn.conn_start.items.len == ni + 1);
    return cn;
}

/// Geometric nodes: two per wire, one per ordinary instance pin, label, port and noconn.
fn nodeCount(cx: Cx) usize {
    const d = cx.doc;
    assert(cx.inst_iface.len == d.instances.len);
    var pins: usize = 0;
    for (0..d.instances.len) |i| {
        const f = cx.ifaceOf(i) orelse continue;
        for (f.pin_inherit.items) |p| pins += @intFromBool(p == NO_NAME);
    }
    const n = 2 * d.wires.len + pins + d.labels.len + d.ports.len + d.noconns.len;
    assert(n < NONE);
    return n;
}

/// Nodes, the two node sorts, and the components numbered densely in node order; returns
/// the component count. `sa` owns the seed lists.
fn geometry(sa: Allocator, arena: Allocator, cx: Cx, geo: *Seed) Allocator.Error!usize {
    const d = cx.doc;
    const w = d.wires.slice();
    const nw = w.len;
    const x1 = w.items(.x1);
    const y1 = w.items(.y1);
    const x2 = w.items(.x2);
    const y2 = w.items(.y2);
    const n = nodeCount(cx);
    try geo.px.ensureTotalCapacity(sa, n);
    try geo.py.ensureTotalCapacity(sa, n);
    for (0..nw) |k| {
        geo.px.appendSliceAssumeCapacity(&.{ x1[k], x2[k] });
        geo.py.appendSliceAssumeCapacity(&.{ y1[k], y2[k] });
    }
    geo.pins0 = @intCast(geo.px.items.len);
    var aliased: std.ArrayList([2]u32) = .empty;
    try pinNodes(sa, arena, cx, geo, &aliased);
    geo.labels0 = @intCast(geo.px.items.len);
    geo.px.appendSliceAssumeCapacity(d.labels.items(.x));
    geo.py.appendSliceAssumeCapacity(d.labels.items(.y));
    geo.ports0 = @intCast(geo.px.items.len);
    geo.px.appendSliceAssumeCapacity(d.ports.items(.x));
    geo.py.appendSliceAssumeCapacity(d.ports.items(.y));
    geo.noconns0 = @intCast(geo.px.items.len);
    geo.px.appendSliceAssumeCapacity(d.noconns.items(.x));
    geo.py.appendSliceAssumeCapacity(d.noconns.items(.y));
    assert(geo.px.items.len == n);
    assert(geo.py.items.len == n);
    const parent = try arena.alloc(u32, n);
    for (parent, 0..) |*p, i| p.* = @intCast(i);
    for (0..nw) |k| nets.@"union"(parent, @intCast(2 * k), @intCast(2 * k + 1));
    for (aliased.items) |pair| nets.@"union"(parent, pair[0], pair[1]);
    try geom.sortedNodes(sa, arena, geo.px.items, geo.py.items, &geo.xy);
    const xy = geo.xy.items;
    for (1..@max(
        1,
        xy.len,
    )) |k| if (xy[k - 1].key == xy[k].key) nets.@"union"(parent, xy[k - 1].idx, xy[k].idx);
    var horizontal = false;
    for (0..nw) |k| horizontal = horizontal or (y1[k] == y2[k] and x1[k] != x2[k]);
    if (horizontal) try geom.sortedNodes(sa, arena, geo.py.items, geo.px.items, &geo.yx);
    for (0..nw) |k| geom.joinWire(geo, parent, .{ x1[k], y1[k], x2[k], y2[k] }, @intCast(2 * k));
    try geo.comp.ensureTotalCapacity(sa, n);
    var ncomp: u32 = 0;
    for (0..n) |i| {
        const r = nets.find(parent, @intCast(i));
        if (r == i) {
            geo.comp.appendAssumeCapacity(ncomp);
            ncomp += 1;
        } else geo.comp.appendAssumeCapacity(geo.comp.items[r]);
    }
    assert(ncomp <= n);
    assert(n == 0 or ncomp > 0);
    return ncomp;
}

/// The instance pin nodes (ordinary and alias pins, interface order) and the
/// (alias node, target node) pairs.
fn pinNodes(
    sa: Allocator,
    arena: Allocator,
    cx: Cx,
    geo: *Seed,
    aliased: *std.ArrayList([2]u32),
) Allocator.Error!void {
    const inst = cx.doc.instances.slice();
    assert(geo.pins0 == geo.px.items.len);
    assert(geo.pin_inst.items.len == 0);
    for (0..inst.len) |i| {
        const f = cx.ifaceOf(i) orelse continue;
        const first = geo.px.items.len;
        for (0..f.pin_name.items.len) |p| {
            if (f.pin_inherit.items[p] != NO_NAME) continue; // inherited pins are not geometric
            const q = f.pin_alias.items[p];
            if (q != NONE) {
                const mine = geo.pin_pin.items[first - geo.pins0 ..];
                const qq: u16 = @intCast(q);
                if (std.sort.binarySearch(u16, mine, qq, orderU16)) |k| {
                    try aliased.append(arena, .{ @intCast(geo.px.items.len), @intCast(first + k) });
                }
            }
            const xy = nets.place(
                f.pin_x.items[p],
                f.pin_y.items[p],
                inst.items(.orient)[i],
                inst.items(.x)[i],
                inst.items(.y)[i],
            );
            geo.px.appendAssumeCapacity(xy[0]);
            geo.py.appendAssumeCapacity(xy[1]);
            try geo.pin_inst.append(sa, @intCast(i));
            try geo.pin_pin.append(sa, @intCast(p));
        }
    }
    assert(geo.pin_inst.items.len == geo.pin_pin.items.len);
}

fn orderU16(a: u16, b: u16) std.math.Order {
    return std.math.order(a, b);
}

/// The `ignore` attribute of every instance (absent or unknown: `no`).
fn ignoreModes(gpa: Allocator, d: *const doc.Document, cn: *CellNets) Allocator.Error!void {
    const attrs = d.instances.items(.attrs);
    assert(cn.ignore.items.len == 0);
    try cn.ignore.ensureTotalCapacity(gpa, attrs.len);
    for (attrs) |span| cn.ignore.appendAssumeCapacity(
        nets.Ignore.parse(iface_mod.attrOne(d, span, "ignore")),
    );
    assert(cn.ignore.items.len == d.instances.len);
}

/// Node and pin counts, widest pin and naming key of each of the `nc` components.
fn components(arena: Allocator, cx: Cx, geo: *const Seed, nc: usize) Allocator.Error!Comps {
    const d = cx.doc;
    const s = &d.strings;
    assert(geo.comp.items.len == geo.px.items.len);
    const c: Comps = .{
        .nodes = try arena.alloc(u32, nc),
        .pins = try arena.alloc(u32, nc),
        .key = try arena.alloc(NetKey, nc),
        .best = try arena.alloc(u32, nc),
        .width = try arena.alloc(u32, nc),
    };
    @memset(c.nodes, 0);
    @memset(c.pins, 0);
    @memset(c.best, NONE);
    @memset(c.width, 1);
    const minid = try arena.alloc(ObjId, nc);
    @memset(minid, .none);
    @memset(c.key, .{ .id = .none, .pin = 0 });
    const ids = [_][]const ObjId{ d.wires.items(
        .id,
    ), d.labels.items(.id), d.ports.items(.id), d.noconns.items(.id) };
    const inst_id = d.instances.items(.id);
    for (geo.comp.items, 0..) |comp, i| {
        c.nodes[comp] += 1;
        if (i < geo.pins0) {
            better(minid, comp, ids[0][i / 2], s);
        } else if (i < geo.labels0) {
            const k = i - geo.pins0;
            const f = cx.ifaceOf(geo.pin_inst.items[k]).?;
            const p = geo.pin_pin.items[k];
            c.pins[comp] += 1;
            c.width[comp] = @max(c.width[comp], @as(u32, @intCast(f.bits(p).len)));
            const id = inst_id[geo.pin_inst.items[k]];
            const held = c.key[comp];
            const take = held.id == .none or switch (nets.idCmp(id, held.id, s)) {
                .lt => true,
                .eq => p < held.pin,
                .gt => false,
            };
            if (take) c.key[comp] = .{ .id = id, .pin = p };
        } else if (i < geo.ports0) {
            better(minid, comp, ids[1][i - geo.labels0], s);
        } else if (i < geo.noconns0) {
            c.pins[comp] += 1;
            better(minid, comp, ids[2][i - geo.ports0], s);
        } else better(minid, comp, ids[3][i - geo.noconns0], s);
    }
    for (c.key, minid) |*k, id| {
        if (id != .none) k.* = .{ .id = id, .pin = nets.NONE_PIN };
        assert(k.id != .none);
    }
    assert(c.nodes.len == nc);
    return c;
}

fn better(minid: []ObjId, c: u32, id: ObjId, s: *const doc.Strings) void {
    assert(c < minid.len);
    if (minid[c] == .none or nets.idCmp(id, minid[c], s) == .lt) minid[c] = id;
}

/// The name sources: every label, then every port, with its bits and class. An over-wide
/// text is `E011` and no source.
fn sources(
    gpa: Allocator,
    arena: Allocator,
    cx: Cx,
    geo: *const Seed,
    names: *Names,
    found: *Found,
) Allocator.Error!Sources {
    const d = cx.doc;
    var src: Sources = .{};
    errdefer src.bits.deinit(gpa);
    try src.start.append(arena, 0);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const n = d.labels.len + d.ports.len;
    assert(geo.noconns0 - geo.ports0 == d.ports.len);
    assert(geo.ports0 - geo.labels0 == d.labels.len);
    for (0..n) |k| {
        const is_label = k < d.labels.len;
        const r = if (is_label) k else k - d.labels.len;
        const t = if (is_label) d.labels.items(.text)[r] else d.ports.items(.text)[r];
        const obj = if (is_label) d.labels.items(.id)[r] else d.ports.items(.id)[r];
        const c = geo.comp.items[(if (is_label) geo.labels0 else geo.ports0) + r];
        const text = d.strings.get(t);
        const before = src.bits.items.len;
        _ = netexpr.expand(gpa, text, names, &src.bits, &buf) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooWide => {
                try found.push(c, try netcheck.tooWide(gpa, names, cx.own.cell, obj, text));
                continue;
            },
        };
        const global = nets.allGlobal(cx.globals, names, src.bits.items[before..]);
        try src.comp.append(arena, c);
        try src.class.append(
            arena,
            if (global) nets.GLOBAL else if (is_label) nets.LABEL else nets.PORT,
        );
        try src.text.append(arena, try names.intern(gpa, text));
        try src.obj.append(arena, obj);
        try src.start.append(arena, @intCast(src.bits.items.len));
    }
    src.usable = try arena.alloc(bool, src.comp.items.len);
    @memset(src.usable, true);
    assert(src.start.items.len == src.comp.items.len + 1);
    return src;
}

/// Picks each component's best name (smallest (class, text)), sets its width, and checks
/// the other names on it: `E011` for another width (unusable), `E003` for a distinct name
/// of the same width (a short). Returns whether any short merges names.
fn nameComponents(
    gpa: Allocator,
    cx: Cx,
    comps: Comps,
    src: *Sources,
    names: *Names,
    found: *Found,
) Allocator.Error!bool {
    const ns = src.comp.items.len;
    assert(src.usable.len == ns);
    assert(src.text.items.len == ns);
    for (0..ns) |k| {
        const c = src.comp.items[k];
        const b = comps.best[c];
        if (b == NONE or lessSource(src, names, k, b)) comps.best[c] = @intCast(k);
    }
    for (comps.best, comps.width) |b, *w| {
        if (b != NONE) w.* = @intCast(src.bitsOf(b).len);
    }
    var merged = false;
    for (0..ns) |k| {
        const c = src.comp.items[k];
        const b = comps.best[c];
        const bk = src.bitsOf(k);
        const bb = src.bitsOf(b);
        if (b == k or std.mem.eql(Name, bk, bb)) continue;
        const v: Violation = .{
            .code = .E003,
            .cell = cx.own.cell,
            .object = src.obj.items[k],
            .param = src.text.items[k],
        };
        if (bk.len != bb.len) {
            src.usable[k] = false;
            const other = src.text.items[b];
            try found.push(c, try netcheck.widthMismatch(gpa, names, v, bk.len, other, bb.len));
        } else {
            merged = true;
            try found.push(c, try violations.row(
                gpa,
                names,
                v,
                "`{s}` is shorted to `{s}`",
                .{ names.get(v.param), names.get(src.text.items[b]) },
            ));
        }
    }
    assert(comps.width.len == comps.best.len);
    return merged;
}

fn lessSource(src: *const Sources, names: *const Names, k: usize, b: usize) bool {
    assert(k < src.class.items.len);
    assert(b < src.class.items.len);
    const ck = src.class.items[k];
    const cb = src.class.items[b];
    if (ck != cb) return ck < cb;
    return std.mem.order(u8, names.get(src.text.items[k]), names.get(src.text.items[b])) == .lt;
}
