//! One definition's instance rows: a cell and its own-param values in, every element row with its
//! target (a child definition, built depth first, or a leaf impl), connections (inherited pins
//! included, `E011`, `E036`) and canonical param texts out, handed to `defs.zig`.
//!
//! Here the walk is an explicit stack of frames with the same order of every side effect: a frame
//! is entered (memo, depth check, preparation), its elements are visited in row order, a schematic
//! element suspends the frame until its child definition is finished, and a finished frame is
//! shared or appended (children before parents).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const names_mod = @import("names.zig");
const nets = @import("nets.zig");
const values = @import("values.zig");
const violations = @import("violations.zig");
const graph_mod = @import("graph.zig");
const cells = @import("cells.zig");
const tables = @import("tables.zig");
const prepare = @import("prepare.zig");
const impls = @import("impls.zig");
const defs = @import("defs.zig");
const Name = names_mod.Name;
const NO_NAME = names_mod.NONE;
const Val = values.Val;
const NONE = values.NONE;
const Elaborator = prepare.Elaborator;

/// Deepest hierarchy elaborated before `E014` is reported.
pub const DEPTH_MAX: u32 = 1024;

/// Canonical text of recent scalar values; (tag, bits) -> name, in 64 hashed slots.
const ValTexts = struct {
    slots: [64]struct { u8, u64, Name } = @splat(.{ 0, 0, NO_NAME }),
    text: std.ArrayList(u8) = .empty,

    fn get(t: *ValTexts, gpa: Allocator, v: Val, names: *names_mod.Names) Allocator.Error!Name {
        const key: struct { u8, u64 } = switch (v) {
            .int => |x| .{ 1, @bitCast(x) },
            .num => |x| .{ 2, @bitCast(x) },
            .bool => |b| .{ 3, @intFromBool(b) },
            else => .{ 0, 0 },
        };
        const slot: usize = @intCast((key[1] *% 0x9e37_79b9_7f4a_7c15) >> 58);
        assert(slot < t.slots.len);
        const hit = t.slots[slot];
        if (key[0] != 0 and hit[0] == key[0] and hit[1] == key[1]) {
            assert(hit[2] < names.len());
            return hit[2];
        }
        t.text.clearRetainingCapacity();
        try v.writeText(gpa, names, &t.text);
        const n = try names.intern(gpa, t.text.items);
        if (key[0] != 0) t.slots[slot] = .{ key[0], key[1], n };
        return n;
    }
};

/// The instance being visited and its element cursor.
const Cur = struct {
    i: usize,
    c: u32,
    first: usize,
    pc: usize,
    params: [2]u32,
    e0: u32,
    e1: u32,
    k: u32 = 0,
    ignore: nets.Ignore,
    pathed: bool,
};

/// A schematic element waiting for its child definition.
const Wait = struct { imp: u32 };

/// One definition being built.
const Frame = struct {
    ci: u32,
    depth: u32,
    path: []const u8,
    tuple: defs.Tuple,
    sensitive: bool,
    vals: std.ArrayList(Val) = .empty,
    out: defs.DefRows = .{},
    texts: ValTexts = .{},
    next_i: usize = 0,
    cur: ?Cur = null,
    wait: ?Wait = null,
    child_path: std.ArrayList(u8) = .empty,
    /// The last child cell looked at and whether its instances have paths.
    pathed_of: struct { cell: u32, pathed: bool } = .{ .cell = NONE, .pathed = false },
    /// The last leaf (cell, impl) resolved and its impl row (null: none).
    leaf_of: struct { cell: u32, impl: u32, id: ?u32 } = .{
        .cell = NONE,
        .impl = NONE,
        .id = null,
    },

    fn deinit(f: *Frame, gpa: Allocator) void {
        f.tuple.deinit(gpa);
        f.vals.deinit(gpa);
        f.out.deinit(gpa);
        f.texts.text.deinit(gpa);
        f.child_path.deinit(gpa);
    }
};

const Entered = union(enum) { done: ?u32, frame: Frame };

/// Builds (or reuses) the definition of cell `ci` for own-param values `own_vals` at
/// instance path `path`; null when the cell cannot be elaborated there.
pub fn buildDef(
    e: *Elaborator,
    ci: u32,
    own_vals: []const Val,
    path: []const u8,
) Allocator.Error!?u32 {
    const gpa = e.gpa;
    var stack: std.ArrayList(Frame) = .empty;
    defer {
        for (stack.items) |*f| f.deinit(gpa);
        stack.deinit(gpa);
    }
    assert(ci < e.data.items.len);
    switch (try enter(e, ci, own_vals, path, 0)) {
        .done => |r| return r,
        .frame => |f| try stack.append(gpa, f),
    }
    while (stack.items.len > 0) { // each frame is entered once and finished once
        assert(stack.items.len <= DEPTH_MAX + 1);
        const top = &stack.items[stack.items.len - 1];
        if (try advance(e, top)) |child| {
            switch (try enter(e, child.c, child.vals, child.path, top.depth + 1)) {
                .done => |r| try resumeWith(e, top, r),
                // tidy: allow(allocation-in-loop) one frame per level of the hierarchy (bounded
                // by DEPTH_MAX); reserving the bound would cost 1025 frames per build
                .frame => |f| try stack.append(gpa, f),
            }
            continue;
        }
        var f = stack.pop().?;
        defer f.deinit(gpa);
        const d = try finish(e, &f);
        if (stack.items.len == 0) return d;
        try resumeWith(e, &stack.items[stack.items.len - 1], d);
    }
    unreachable;
}

/// Starts cell `ci`'s definition: the memo, the depth bound, the preparation.
fn enter(
    e: *Elaborator,
    ci: u32,
    own_vals: []const Val,
    path: []const u8,
    depth: u32,
) Allocator.Error!Entered {
    const gpa = e.gpa;
    assert(e.stack.items.len == depth);
    assert(own_vals.len == e.out.cells.items[ci].param_name.items.len);
    assert(depth <= DEPTH_MAX + 1);
    var t = try defs.tuple(e, ci, own_vals);
    errdefer t.deinit(gpa);
    const sensitive = e.config.inst_above.contains(path);
    if (!sensitive) if (e.memo.get(try defs.memoKey(e, ci, t.key))) |d| {
        t.deinit(gpa);
        return .{ .done = d };
    };
    if (depth >= DEPTH_MAX) {
        const v: violations.Violation = .{
            .code = .E014,
            .cell = e.out.cells.items[ci].cell,
            .path = try e.intern(path),
        };
        try e.push(v, "hierarchy deeper than {d}", .{DEPTH_MAX});
        t.deinit(gpa);
        return .{ .done = null };
    }
    var f: Frame = .{
        .ci = ci,
        .depth = depth,
        .path = try e.ar().dupe(u8, path),
        .tuple = t,
        .sensitive = sensitive,
    };
    errdefer f.deinit(gpa);
    try e.prepareEval(ci, own_vals, &f.vals);
    try e.stack.append(gpa, ci);
    return .{ .frame = f };
}

const Child = struct { c: u32, vals: []const Val, path: []const u8 };

/// Visits the frame's elements until one needs a child definition (returned) or every
/// instance is done (null).
fn advance(e: *Elaborator, f: *Frame) Allocator.Error!?Child {
    assert(f.wait == null);
    assert(f.ci < e.data.items.len);
    const d = e.data.items[f.ci].doc;
    while (true) { // ends when the last instance is done; bound: the frame's elements
        if (f.cur == null) {
            if (f.next_i >= d.instances.len) return null;
            const i = f.next_i;
            // tidy: allow(member-accumulator) the frame is resumable: `next_i` must survive the
            // returns in this loop
            f.next_i += 1;
            f.cur = try startInstance(e, f, i) orelse continue;
        }
        const cur = &f.cur.?;
        if (cur.k == cur.e1 - cur.e0) {
            f.cur = null;
            continue;
        }
        const k = cur.k;
        cur.k += 1;
        if (try element(e, f, k)) |child| return child;
    }
}

/// The state of instance row `i`, or null when it yields no rows.
fn startInstance(e: *Elaborator, f: *Frame, i: usize) Allocator.Error!?Cur {
    assert(f.cur == null);
    assert(i < e.data.items[f.ci].inst_iface.items.len);
    const c = e.data.items[f.ci].inst_iface.items[i];
    if (c == NONE) return null;
    const first = e.data.items[f.ci].graph.inst_first.items[i];
    const pc = e.out.cells.items[c].param_name.items.len;
    for (f.vals.items[first..][0..pc]) |v| if (v.isErr()) return null; // E008 reported
    if (e.data.items[c].defaults == null) _ = try e.defaults(c);
    const params = try pushParams(e, f, c, first);
    const cn = &e.out.nets.items[f.ci].?;
    if (f.pathed_of.cell != c) {
        const fc = &e.out.cells.items[c];
        var pathed = e.config.inst.items.len > 0 or fc.schematicImpl(&e.out.names) != null;
        for (fc.pin_inherit.items) |p| pathed = pathed or p != NO_NAME;
        f.pathed_of = .{ .cell = c, .pathed = pathed };
    }
    return .{
        .i = i,
        .c = c,
        .first = first,
        .pc = pc,
        .params = params,
        .e0 = cn.elem_start.items[i],
        .e1 = cn.elem_start.items[i + 1],
        .ignore = cn.ignore.items[i],
        .pathed = f.pathed_of.pathed,
    };
}

/// Element `k` of the current instance: a leaf row now, or the child definition to build
/// (the frame then waits).
fn element(e: *Elaborator, f: *Frame, k: u32) Allocator.Error!?Child {
    const cur = f.cur.?;
    assert(f.wait == null);
    assert(k < cur.e1 - cur.e0);
    const c = cur.c;
    assert(c < e.out.cells.items.len);
    const elem = e.out.nets.items[f.ci].?.elem_name.items[cur.e0 + k];
    f.child_path.clearRetainingCapacity();
    if (cur.pathed) try f.child_path.print(e.gpa, "{s}/{s}", .{ f.path, e.out.names.get(elem) });
    const imp = try impls.select(e, f.child_path.items, c) orelse return null;
    const fc = &e.out.cells.items[c];
    if (std.mem.eql(u8, e.out.names.get(fc.impl_lang.items[imp]), "schematic")) {
        if (!fc.open) {
            try e.out.needs_open.append(e.gpa, fc.row);
            return null;
        }
        if (std.mem.indexOfScalar(u32, e.stack.items, c) != null) {
            const d = e.data.items[f.ci].doc;
            const v: violations.Violation = .{
                .code = .E014,
                .cell = e.out.cells.items[f.ci].cell,
                .object = d.instances.items(.id)[cur.i],
                .path = try e.intern(f.child_path.items),
            };
            try e.push(v, "{s} instantiates itself", .{e.out.names.get(fc.cell)});
            return null;
        }
        f.wait = .{ .imp = imp };
        return .{
            .c = c,
            .vals = f.vals.items[cur.first..][0..cur.pc],
            .path = f.child_path.items,
        };
    }
    if (!fc.open and fc.row != NONE) try e.out.needs_open.append(e.gpa, fc.row);
    if (f.leaf_of.cell != c or f.leaf_of.impl != imp) f.leaf_of = .{
        .cell = c,
        .impl = imp,
        .id = try impls.leafImpl(e, c, imp),
    };
    const id = f.leaf_of.id orelse return null;
    try emitRow(e, f, k, imp, .{ .leaf = id });
    return null;
}

/// Continues a waiting frame with its child definition (null: the element is skipped).
fn resumeWith(e: *Elaborator, f: *Frame, d: ?u32) Allocator.Error!void {
    assert(f.cur != null);
    const w = f.wait.?;
    f.wait = null;
    const cur = f.cur.?;
    assert(cur.k > 0); // the element that waited was taken
    const def = d orelse return;
    try emitRow(e, f, cur.k - 1, w.imp, .{ .def = def });
}

/// Appends element `k`'s row: its connections, its `ignore`, its params range.
fn emitRow(
    e: *Elaborator,
    f: *Frame,
    k: u32,
    imp: u32,
    target: tables.Target,
) Allocator.Error!void {
    const cur = f.cur.?;
    assert(k < cur.e1 - cur.e0);
    const d = e.data.items[f.ci].doc;
    const c0 = f.out.conn.items.len;
    const rows0 = f.out.rows.items.len;
    try instanceConns(e, f, k, target);
    const impl_ignore = e.out.cells.items[cur.c].impl_ignore.items[imp];
    var ignore = if (cur.ignore == .no) impl_ignore else cur.ignore;
    const cellref = d.strings.get(d.instances.items(.cell)[cur.i]);
    if (ignore == .no and e.req.dialect == .cdl and cells.schematicOnly(cellref)) ignore = .true;
    if (ignore == .open) @memset(f.out.conn.items[c0..], NO_NAME);
    const elem = e.out.nets.items[f.ci].?.elem_name.items[cur.e0 + k];
    try f.out.rows.append(e.gpa, .{
        .name = elem,
        .prefix = namePrefix(e.out.names.get(elem)),
        .id = d.instances.items(.id)[cur.i],
        .target = target,
        .ignore = ignore,
        .conn = .{ @intCast(c0), @intCast(f.out.conn.items.len) },
        .params = cur.params,
    });
    assert(f.out.rows.items.len == rows0 + 1);
}

/// Ends a frame: pops the cell and shares or appends its definition.
fn finish(e: *Elaborator, f: *Frame) Allocator.Error!u32 {
    assert(f.cur == null);
    assert(e.stack.pop().? == f.ci);
    const d = try defs.finishDef(
        e,
        f.ci,
        &f.tuple,
        &f.out,
        .{ .sensitive = f.sensitive, .is_top = f.depth == 0 },
    );
    assert(d < e.out.defs.cell.items.len);
    return d;
}

/// Appends the param entries of the instance at `first` (child cell `c`) with their text
/// and flags; returns their range.
fn pushParams(e: *Elaborator, f: *Frame, c: u32, first: usize) Allocator.Error![2]u32 {
    const p0: u32 = @intCast(f.out.params.items.len);
    const fc = &e.out.cells.items[c];
    const dflt = e.data.items[c].defaults.?;
    assert(dflt.len == fc.param_name.items.len);
    const table = e.data.items[f.ci].graph.table.items;
    assert(first + fc.param_name.items.len <= f.vals.items.len);
    try f.out.params.ensureUnusedCapacity(e.gpa, fc.param_name.items.len);
    for (0..fc.param_name.items.len) |k| {
        const v = f.vals.items[first + k];
        var flags: u8 = 0;
        if (fc.param_computed.items[k]) flags |= tables.COMPUTED;
        if (dflt[k].eql(v)) flags |= tables.DEFAULT;
        if (table[first + k] == graph_mod.OWN) flags |= tables.OVERRIDDEN;
        const text = try f.texts.get(e.gpa, v, &e.out.names);
        f.out.params.appendAssumeCapacity(
            .{ .name = fc.param_name.items[k], .text = text, .value = v, .flags = flags },
        );
    }
    assert(f.out.params.items.len - p0 == fc.param_name.items.len);
    return .{ p0, @intCast(f.out.params.items.len) };
}

/// Appends element `k`'s connection names: ordinary pin bits, then the target's inherited pins: a
/// local `inherit` override, else (top) the default net, else the definition's own inherited port
/// (recorded in `out.propagated`).
fn instanceConns(e: *Elaborator, f: *Frame, k: u32, target: tables.Target) Allocator.Error!void {
    const gpa = e.gpa;
    assert(e.stack.items[e.stack.items.len - 1] == f.ci);
    const cur = f.cur.?;
    const cn = &e.out.nets.items[f.ci].?;
    const bits = e.out.cells.items[cur.c].bits_total;
    const start = cn.conn_start.items[cur.i] + k * bits;
    assert(start + bits <= cn.conns.items.len);
    try f.out.conn.ensureUnusedCapacity(gpa, bits);
    for (cn.conns.items[start..][0..bits]) |b| {
        f.out.conn.appendAssumeCapacity(if (b == nets.NO_NET) NO_NAME else cn.bit_name.items[b]);
    }
    var inherited: std.ArrayList(defs.InheritedPin) = .empty;
    defer inherited.deinit(gpa);
    switch (target) {
        .leaf => {
            const fc = &e.out.cells.items[cur.c];
            try inherited.ensureTotalCapacity(gpa, fc.pin_name.items.len);
            for (fc.pin_name.items, fc.pin_inherit.items) |n, inh| {
                if (inh != NO_NAME) inherited.appendAssumeCapacity(.{ .pin = n, .default = inh });
            }
        },
        .def => |d| {
            const s = e.out.defs.inh_start.items;
            const ds = &e.out.defs;
            try inherited.ensureTotalCapacity(gpa, s[d + 1] - s[d]);
            for (s[d]..s[d + 1]) |j| {
                const ip: defs.InheritedPin = .{
                    .pin = ds.inh_pin.items[j],
                    .default = ds.inh_default.items[j],
                };
                inherited.appendAssumeCapacity(ip);
            }
        },
    }
    for (inherited.items) |ip| try inheritedConn(e, f, ip);
}

fn inheritedConn(e: *Elaborator, f: *Frame, ip: defs.InheritedPin) Allocator.Error!void {
    const gpa = e.gpa;
    assert(ip.pin != NO_NAME);
    const cur = f.cur.?;
    const cn = &e.out.nets.items[f.ci].?;
    var tmp: std.ArrayList(Name) = .empty;
    defer tmp.deinit(gpa);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    if (localOverride(cn, cur.i, ip.pin)) |j| {
        const r = cn.inh_bit_start.items;
        const text = try e.expandName(ip.pin, &tmp, &buf);
        const n = r[j + 1] - r[j];
        if (tmp.items.len != n) {
            const id = e.data.items[f.ci].doc.instances.items(.id)[cur.i];
            try e.push(
                .{
                    .code = .E011,
                    .cell = e.out.cells.items[f.ci].cell,
                    .object = id,
                    .param = ip.pin,
                },
                "inherit `{s}` ({d} bits) set to {d} bits",
                .{ text, tmp.items.len, n },
            );
        }
        const cn2 = &e.out.nets.items[f.ci].?;
        try f.out.conn.ensureUnusedCapacity(gpa, n);
        for (cn2.inh_bits.items[r[j]..r[j + 1]]) |b| {
            f.out.conn.appendAssumeCapacity(cn2.bit_name.items[b]);
        }
        return;
    }
    assert(e.stack.items.len > 0);
    const via = if (e.stack.items.len == 1) ip.default else blk: {
        try propagate(e, f, ip);
        break :blk ip.pin;
    };
    _ = try e.expandName(via, &tmp, &buf);
    const cn2 = &e.out.nets.items[f.ci].?;
    try f.out.conn.ensureUnusedCapacity(gpa, tmp.items.len);
    for (tmp.items) |b| {
        f.out.conn.appendAssumeCapacity(if (cn2.bit(b)) |x| cn2.bit_name.items[x] else b);
    }
}

/// This instance's `inherit` override of `pin` (`inh_inst` is in instance order).
fn localOverride(cn: *const nets.CellNets, i: usize, pin: Name) ?usize {
    const inst = cn.inh_inst.items;
    var lo: usize = 0;
    var hi: usize = inst.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (inst[mid] < i) lo = mid + 1 else hi = mid;
    }
    assert(lo <= inst.len);
    assert(pin != NO_NAME);
    var j = lo;
    while (j < inst.len and inst[j] == i) : (j += 1) if (cn.inh_pin.items[j] == pin) return j;
    return null;
}

/// Records an inherited pin reaching this definition; `E036` when one of the same name
/// came with another default.
fn propagate(e: *Elaborator, f: *Frame, ip: defs.InheritedPin) Allocator.Error!void {
    assert(ip.pin != NO_NAME);
    assert(e.stack.items.len > 1);
    assert(f.ci < e.out.cells.items.len);
    for (f.out.propagated.items) |p| {
        if (p.pin != ip.pin) continue;
        if (p.default == ip.default) return;
        const n = &e.out.names;
        const v: violations.Violation = .{
            .code = .E036,
            .cell = e.out.cells.items[f.ci].cell,
            .path = try e.intern(f.child_path.items),
            .param = ip.pin,
        };
        return e.push(
            v,
            "inherited pin `{s}` defaults to `{s}` and `{s}`",
            .{ n.get(ip.pin), n.get(p.default), n.get(ip.default) },
        );
    }
    try f.out.propagated.append(e.gpa, ip);
}

/// The first 8 bytes of `text` as a big-endian number (zero-padded).
fn namePrefix(text: []const u8) u64 {
    var b: [8]u8 = @splat(0);
    const n = @min(text.len, 8);
    @memcpy(b[0..n], text[0..n]);
    const p = std.mem.readInt(u64, &b, .big);
    assert(p >> 56 == (if (text.len > 0) text[0] else 0));
    return p;
}
