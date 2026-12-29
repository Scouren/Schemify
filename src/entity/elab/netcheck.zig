//! One cell's connectivity in, its connectivity findings out: element names with their width
//! findings (`E011`), lone pins (`W004`), bit findings (`W016`, `W010`), duplicate element names
//! (`E009`) and the port <-> interface pin findings (`E012`, `E002`). `connect` runs all of them;
//! the editor's patch reruns the per-bit and port ones per edit. Details are interned in `names`.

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
const bits = @import("bits.zig");
const Name = names_mod.Name;
const Names = names_mod.Names;
const NO_NAME = names_mod.NONE;
const Violation = violations.Violation;
const ObjId = doc.ObjId;
const NONE: u32 = std.math.maxInt(u32);

/// Element names of every instance (`X1[3]` ... for `X1[3:0]`, else the name) into
/// `cn.elem_start`/`cn.elem_name`; an instance name wider than 65535 elements is `E011`
/// (owner `OWN_STATIC`) and stays one verbatim element.
// tidy: allow-fn(allocation-in-loop) a bus instance name expands to a data-dependent element
// count; plain names fit the reservation
pub fn elementNames(
    gpa: Allocator,
    cx: connect.Cx,
    names: *Names,
    cn: *nets.CellNets,
    found: *connect.Found,
) Allocator.Error!void {
    const d = cx.doc;
    const inst_name = d.instances.items(.name);
    const ids = d.instances.items(.id);
    try cn.elem_start.ensureTotalCapacity(gpa, inst_name.len + 1);
    try cn.elem_name.ensureTotalCapacity(gpa, inst_name.len);
    cn.elem_start.appendAssumeCapacity(0);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    for (inst_name, ids) |sym, id| {
        const text = d.strings.get(sym);
        if (netexpr.isPlain(text)) {
            try cn.elem_name.append(gpa, try names.intern(gpa, text));
        } else _ = netexpr.expand(gpa, text, names, &cn.elem_name, &buf) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooWide => {
                try found.push(nets.OWN_STATIC, try violations.row(
                    gpa,
                    names,
                    .{ .code = .E011, .cell = cx.own.cell, .object = id },
                    "instance name `{s}` is wider than 65535",
                    .{text},
                ));
                try cn.elem_name.append(gpa, try names.intern(gpa, text));
            },
        };
        cn.elem_start.appendAssumeCapacity(@intCast(cn.elem_name.items.len));
    }
    assert(cn.elem_start.items.len == inst_name.len + 1);
    assert(cn.elem_name.items.len >= inst_name.len);
}

/// `W004`: pin `pin` of instance `obj` touches nothing else. The text the full pass and the
/// live patcher share.
pub fn unconnectedPin(
    gpa: Allocator,
    names: *Names,
    cell: Name,
    obj: ObjId,
    pin: Name,
) Allocator.Error!Violation {
    return violations.row(
        gpa,
        names,
        .{ .code = .W004, .cell = cell, .object = obj, .param = pin },
        "pin `{s}` is unconnected",
        .{names.get(pin)},
    );
}

/// `E009`: instance element `e` repeats a name an earlier element has.
pub fn usedTwice(gpa: Allocator, names: *Names, cell: Name, e: ElemId) Allocator.Error!Violation {
    return violations.row(
        gpa,
        names,
        .{ .code = .E009, .cell = cell, .object = e.id, .param = e.name },
        "instance name `{s}` is used twice",
        .{names.get(e.name)},
    );
}

/// `E011`: the label or port `obj` with text `text` expands to more than 65535 bits.
pub fn tooWide(
    gpa: Allocator,
    names: *Names,
    cell: Name,
    obj: ObjId,
    text: []const u8,
) Allocator.Error!Violation {
    return violations.row(
        gpa,
        names,
        .{ .code = .E011, .cell = cell, .object = obj },
        "`{s}` is wider than 65535 bits",
        .{text},
    );
}

/// `E011` from `v` (its `param` is the text of one source of a net) against source `other`
/// of another width; `v.code` becomes `E011`.
pub fn widthMismatch(
    gpa: Allocator,
    names: *Names,
    v: Violation,
    bits_n: usize,
    other: Name,
    other_bits: usize,
) Allocator.Error!Violation {
    var r = v;
    r.code = .E011;
    return violations.row(
        gpa,
        names,
        r,
        "`{s}` ({d} bits) and `{s}` ({d} bits) name one net",
        .{ names.get(v.param), bits_n, names.get(other), other_bits },
    );
}

/// What the bit findings of one bit net read; `global` marks a global name (no `W016`).
pub const BitCounts = struct { conns: u32, real: u32, other: u32, global: bool = false };

/// What `connect` built that the findings read.
pub const Built = struct {
    geo: *const nets.Seed,
    comps: connect.Comps,
    cn: *const nets.CellNets,
    dom: bits.DomainCounts,
};

/// Whether the cell is checked and stands for a model, with no schematic begun: no objects on the
/// sheet, and the impl it stands for (its default, else any) is not the schematic. The findings
/// about its own pins' connections (`E012`, `E002`, `W016`) are then about nothing.
pub fn modelOnly(cx: connect.Cx, names: *const Names) bool {
    const d = cx.doc;
    const f = cx.own;
    assert(f.impl_lang.items.len == f.impl_name.items.len);
    if (!cx.checking or d.instances.len + d.wires.len + d.labels.len > 0) return false;
    if (d.ports.len + d.noconns.len > 0) return false;
    for (f.impl_lang.items, 0..) |lang, k| {
        if (f.default_impl != NONE and f.default_impl != k) continue;
        if (!std.mem.eql(u8, names.get(lang), "schematic")) return true;
    }
    return false;
}

/// The findings after the outputs exist: `W004` per lone pin node, `W016`/`W010` per bit,
/// `E009` duplicate element names, and the port findings, each with its owner.
pub fn findings(
    gpa: Allocator,
    cx: connect.Cx,
    built: Built,
    names: *Names,
    found: *connect.Found,
) Allocator.Error!void {
    const geo = built.geo;
    const comps = built.comps;
    const cn = built.cn;
    const dom = built.dom;
    const ids = cx.doc.instances.items(.id);
    assert(geo.comp.items.len == geo.px.items.len);
    assert(dom.real.items.len == cn.bit_name.items.len);
    assert(dom.other.items.len == cn.bit_name.items.len);
    for (0..geo.labels0 - geo.pins0) |k| {
        const c = geo.comp.items[geo.pins0 + k];
        if (comps.nodes[c] != 1) continue;
        const i = geo.pin_inst.items[k];
        const f = cx.ifaceOf(i).?;
        const pin = f.pin_name.items[geo.pin_pin.items[k]];
        try found.push(c, try unconnectedPin(gpa, names, cx.own.cell, ids[i], pin));
    }
    var rows: std.ArrayList(Violation) = .empty;
    defer rows.deinit(gpa);
    if (modelOnly(cx, names)) return; // nothing is drawn: no bit, name or port finding either
    for (0..cn.bit_name.items.len) |b| {
        const counts: BitCounts = .{
            .conns = cn.bit_conns.items[b],
            .real = dom.real.items[b],
            .other = dom.other.items[b],
            .global = cn.bit_global.items[b] != 0,
        };
        rows.clearRetainingCapacity();
        try bitFindings(gpa, cx.own.cell, cn.bit_name.items[b], counts, names, &rows);
        for (rows.items) |v| try found.push(nets.OWN_BITS, v);
    }
    try duplicates(gpa, cx, cn, names, found);
    rows.clearRetainingCapacity();
    try portFindings(gpa, cx.doc, cx.own, names, &rows);
    for (rows.items) |v| try found.push(nets.OWN_PORTS, v);
    assert(found.owner.items.len <= found.out.items.len);
}

pub const ElemId = struct { name: Name, id: ObjId };

/// `E009`: duplicate element names (a bitset over the arena finds whether any; only then
/// are they sorted to name each). The later id of each adjacent equal pair is reported.
fn duplicates(
    gpa: Allocator,
    cx: connect.Cx,
    cn: *const nets.CellNets,
    names: *Names,
    found: *connect.Found,
) Allocator.Error!void {
    var seen = try std.DynamicBitSetUnmanaged.initEmpty(gpa, names.len());
    defer seen.deinit(gpa);
    var twice = false;
    assert(cn.elem_start.items.len == cx.doc.instances.len + 1);
    for (cn.elem_name.items) |e| {
        if (seen.isSet(e)) twice = true;
        seen.set(e);
    }
    if (!twice) return;
    const ids = cx.doc.instances.items(.id);
    assert(cn.elem_start.items.len == ids.len + 1);
    var elems: std.ArrayList(ElemId) = .empty;
    defer elems.deinit(gpa);
    try elems.ensureTotalCapacity(gpa, cn.elem_name.items.len);
    for (0..ids.len) |i| for (cn.elems(i)) |e| elems.appendAssumeCapacity(
        .{ .name = e, .id = ids[i] },
    );
    std.mem.sortUnstable(ElemId, elems.items, &cx.doc.strings, lessElem);
    for (1..@max(1, elems.items.len)) |k| {
        const w = elems.items[k];
        if (elems.items[k - 1].name != w.name) continue;
        try found.push(nets.OWN_STATIC, try usedTwice(gpa, names, cx.own.cell, w));
    }
    assert(elems.items.len == cn.elem_name.items.len);
}

/// Orders elements by (name, id): after the first of a name, each is a duplicate.
pub fn lessElem(s: *const doc.Strings, a: ElemId, b: ElemId) bool {
    assert(a.name != NO_NAME);
    if (a.name != b.name) return a.name < b.name;
    return nets.idCmp(a.id, b.id, s) == .lt;
}

/// `W016` and `W010` of a bit named `name` (the bit-owned findings).
pub fn bitFindings(
    gpa: Allocator,
    cell: Name,
    name: Name,
    c: BitCounts,
    names: *Names,
    out: *std.ArrayList(Violation),
) Allocator.Error!void {
    assert(name != NO_NAME);
    const before = out.items.len;
    if (c.conns == 1 and !c.global) {
        try out.append(gpa, try violations.row(
            gpa,
            names,
            .{ .code = .W016, .cell = cell, .param = name },
            "net `{s}` has a single connection",
            .{names.get(name)},
        ));
    }
    if (c.real > 0 and c.other > 0) {
        try out.append(gpa, try violations.row(
            gpa,
            names,
            .{ .code = .W010, .cell = cell, .param = name },
            "net `{s}` joins real and analog/digital pins",
            .{names.get(name)},
        ));
    }
    assert(out.items.len - before <= 2);
}

/// `E012` (ports <-> own interface pins) and `E002` once when the schematic impl breaks it; one
/// `E012` of no object for a cell without any pin.
pub fn portFindings(
    gpa: Allocator,
    d: *const doc.Document,
    own: *const iface_mod.Iface,
    names: *Names,
    out: *std.ArrayList(Violation),
) Allocator.Error!void {
    const s = &d.strings;
    const texts = d.ports.items(.text);
    const pids = d.ports.items(.id);
    if (own.impl_name.items.len == 0 and texts.len == 0) return;
    assert(own.pin_inherit.items.len == own.pin_name.items.len);
    const before = out.items.len;
    if (own.pin_name.items.len == 0 and texts.len > 0) {
        // No symbol at all is one finding, not one a port.
        const detail = "the cell has ports but no symbol yet: Symbol > Make the symbol from the " ++
            "schematic makes it";
        const at: Violation = .{ .code = .E012, .cell = own.cell };
        return out.append(gpa, try violations.row(gpa, names, at, "{s}", .{detail}));
    }
    // At most one per port, one per pin, and the `E002`.
    try out.ensureUnusedCapacity(gpa, texts.len + own.pin_name.items.len + 1);
    // Each port text looked up once; the per-pin scan below compares handles only.
    const port_name = try gpa.alloc(Name, texts.len);
    defer gpa.free(port_name);
    for (texts, port_name) |t, *n| n.* = names.find(s.get(t)) orelse NO_NAME;
    for (texts, pids, port_name) |t, id, pname| {
        const text: ?Name = if (pname == NO_NAME) null else pname;
        const known = if (text) |n| std.mem.indexOfScalar(
            Name,
            own.pin_name.items,
            n,
        ) != null else false;
        if (known) continue;
        out.appendAssumeCapacity(try violations.row(
            gpa,
            names,
            .{ .code = .E012, .cell = own.cell, .object = id, .param = text orelse NO_NAME },
            "port `{s}` names no interface pin",
            .{s.get(t)},
        ));
    }
    for (own.pin_name.items, 0..) |pn, p| {
        var has = false;
        for (port_name) |n| has = has or n == pn;
        if (has or own.pin_inherit.items[p] != NO_NAME or own.pin_alias.items[p] != NONE) continue;
        out.appendAssumeCapacity(try violations.row(
            gpa,
            names,
            .{ .code = .E012, .cell = own.cell, .param = pn },
            "interface pin `{s}` has no port",
            .{names.get(pn)},
        ));
    }
    if (out.items.len > before) if (own.schematicImpl(names)) |si| {
        const imp = own.impl_name.items[si];
        out.appendAssumeCapacity(try violations.row(
            gpa,
            names,
            .{ .code = .E002, .cell = own.cell, .param = imp },
            "schematic impl `{s}` ports differ from the symbol pins",
            .{names.get(imp)},
        ));
    };
    assert(out.items.len >= before);
    assert(out.items.len - before <= texts.len + own.pin_name.items.len + 1);
}
