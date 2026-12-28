//! Default templates: a row whose impl has no `format` for the dialect in, its element text out. A
//! subcircuit row is spelled as SpiceRack's `push_instance`; Verilog-A and Verilog leaves are `N`
//! cards, XSPICE `A` lines or module instances, and record their `.model`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const elab = @import("../../entity/elab/elab.zig");
const dialect = @import("dialect.zig");
const inst = @import("inst.zig");
const Name = dialect.Name;
const NONE = dialect.NONE;
const List = dialect.List;
const Row = inst.Row;
const COMPUTED = elab.tables.COMPUTED;
const DEFAULT = elab.tables.DEFAULT;

/// Appends the default-template text of `row` (`leaf` its impl row, `NONE` for a definition
/// row). Returns null, or the `E013` message for a lang with no default in the dialect.
pub fn defaultLine(row: *const Row, leaf: u32, s: *inst.RowScratch, out: *List) !?[]const u8 {
    const e = row.elab;
    const d = row.dialect;
    const a = s.a;
    assert((leaf == NONE) == (e.insts.target.items[row.index] == .def));
    const start = out.items.len;
    const lang = row.plan.lang;
    if ((lang == .Schematic or lang == .Spice) and dialect.isSpice(d)) {
        try instance(row, a, out);
    } else if (lang == .Schematic and (d == .spectre or d == .verilog)) {
        assert(e.insts.target.items[row.index] == .def);
        try instance(row, a, out);
    } else if (lang == .Verilog and d == .verilog) {
        try inst.writeSource(row, row.plan.model, a, out);
        try modulePorts(row, a, out);
    } else if ((lang == .VerilogA and (d == .ngspice or d == .espice)) or
        (lang == .Verilog and d == .espice))
    {
        // ESPice runs a Verilog design as a device too: its `N` card.
        try pushPrefixed(a, out, 'N', row.name, d);
        for (row.conn) |net| {
            try out.append(a, ' ');
            try inst.pushNets(row, a, out, &.{net});
        }
        try out.append(a, ' ');
        try inst.writeSource(row, row.plan.model, a, out);
        if (d == .espice) try nParams(row, a, out);
        try pushModel(&s.uses, a, row.plan.modelName(e, row.index, row.cell), leaf);
    } else if (lang == .Verilog and d == .ngspice) {
        try pushPrefixed(a, out, 'A', row.name, d);
        try out.appendSlice(a, " [ ");
        try inst.dirNets(row, a, out, true);
        try out.appendSlice(a, " ] [ ");
        try inst.dirNets(row, a, out, false);
        try out.appendSlice(a, " ] ");
        try inst.writeSource(row, row.plan.model, a, out);
        try pushModel(&s.uses, a, row.plan.modelName(e, row.index, row.cell), leaf);
    } else {
        const fmt = "E013: no default template for a {s} impl in {s}";
        return try s.fail(fmt, .{ @tagName(lang), d.asStr() });
    }
    assert(out.items.len > start);
    return null;
}

/// The subcircuit instance of a default-template row as SpiceRack spells it: SPICE
/// `X<name> <nets> <cell>`, Spectre `<name> (<nets>) <cell>`, Verilog
/// `<cell> <name> (.<port>(<net>), …);` pairing the definition's port nets with the row's.
fn instance(row: *const Row, a: Allocator, out: *List) !void {
    const e = row.elab;
    const d = row.dialect;
    assert(dialect.isSpice(d) or e.insts.target.items[row.index] == .def);
    const start = out.items.len;
    const cell = e.names.get(row.cell);
    switch (d) {
        .spectre => {
            try dialect.pushElementName(a, out, row.name, d);
            try out.appendSlice(a, " (");
            for (row.conn, 0..) |n, k| {
                if (k > 0) try out.append(a, ' ');
                try dialect.pushNet(a, out, connText(row, n), d);
            }
            try out.appendSlice(a, ") ");
            try dialect.pushIdent(a, out, cell, d);
        },
        .verilog => {
            try dialect.pushIdent(a, out, cell, d);
            try out.append(a, ' ');
            try dialect.pushElementName(a, out, row.name, d);
            try out.appendSlice(a, " (");
            const ports = e.ports(e.insts.target.items[row.index].def);
            const n = @min(ports.len, row.conn.len);
            for (ports[0..n], row.conn[0..n], 0..) |p, net, k| {
                if (k > 0) try out.appendSlice(a, ", ");
                try out.append(a, '.');
                try dialect.pushIdent(a, out, dialect.netText(e, p), d);
                try out.append(a, '(');
                try dialect.pushNet(a, out, connText(row, net), d);
                try out.append(a, ')');
            }
            try out.appendSlice(a, ");");
        },
        else => {
            try dialect.pushElementName(a, out, row.name, d);
            for (row.conn) |n| {
                try out.append(a, ' ');
                try dialect.pushNet(a, out, connText(row, n), d);
            }
            try out.append(a, ' ');
            try dialect.pushIdent(a, out, cell, d);
        },
    }
    assert(out.items.len > start);
}

fn connText(row: *const Row, n: Name) []const u8 {
    assert(n == NONE or n < row.elab.names.len());
    const t = if (n == NONE) "?" else row.nets.text(n);
    assert(t.len > 0 or n != NONE);
    return t;
}

/// Appends `name` with the device letter `letter` in front unless it already starts with it (ASCII
/// case-insensitive): `X1` stays `X1`, `M1` becomes `XM1`.
fn pushPrefixed(a: Allocator, out: *List, letter: u8, name: []const u8, d: dialect.Dialect) !void {
    assert(std.ascii.isUpper(letter));
    const start = out.items.len;
    if (name.len == 0 or std.ascii.toUpper(name[0]) != letter) try out.append(a, letter);
    try dialect.pushIdent(a, out, name, d);
    assert(out.items.len > start);
}

/// Appends ` k=v` for the params of an ESPice `N` row in schema order, except computed params
/// and the `model` param the line already names; a Verilog-A row skips defaults too and
/// writes `m` as `mfactor`.
fn nParams(row: *const Row, a: Allocator, out: *List) !void {
    const e = row.elab;
    const va = row.plan.lang == .VerilogA;
    assert(va or row.plan.lang == .Verilog);
    const r = row.params();
    const model: usize = switch (row.plan.model) {
        .param => |k| r[0] + k,
        else => std.math.maxInt(usize),
    };
    assert(model == std.math.maxInt(usize) or (model >= r[0] and model < r[1]));
    const skip: u8 = if (va) COMPUTED | DEFAULT else COMPUTED;
    for (r[0]..r[1]) |k| {
        if (e.insts.param_flags.items[k] & skip != 0 or k == model) continue;
        const name = e.names.get(e.insts.param_name.items[k]);
        try out.append(a, ' ');
        try out.appendSlice(a, if (va and std.ascii.eqlIgnoreCase(name, "m")) "mfactor" else name);
        try out.append(a, '=');
        try out.appendSlice(a, e.names.get(e.insts.param_text.items[k]));
    }
}

/// Records that leaf impl row `leaf` needs a `.model` named `model` (consecutive duplicates
/// folded; the rest are folded when written).
fn pushModel(uses: *inst.Uses, a: Allocator, model: Name, leaf: u32) !void {
    assert(leaf != NONE);
    assert(uses.impl_used[leaf]);
    const m: inst.ModelUse = .{ .model = model, .leaf = leaf };
    const ms = uses.models.items;
    if (ms.len > 0 and ms[ms.len - 1].model == m.model and ms[ms.len - 1].leaf == m.leaf) return;
    try uses.models.append(a, m);
}

/// Appends ` <name> (.<bit>(<net>), …);` for a verilog leaf over ordinary non-alias pins'
/// bits then inherited pins' bits, zipped with the row's connections.
fn modulePorts(row: *const Row, a: Allocator, out: *List) !void {
    const e = row.elab;
    const f = row.iface;
    assert(out.items.len > 0);
    assert(row.dialect == .verilog);
    try out.append(a, ' ');
    try dialect.pushIdent(a, out, row.name, .verilog);
    try out.appendSlice(a, " (");
    var k: usize = 0;
    for ([_]bool{ false, true }) |inherited| {
        for (0..f.pin_name.items.len) |p| {
            const inh = f.pin_inherit.items[p] != NONE;
            if (inh != inherited or (!inh and f.pin_alias.items[p] != NONE)) continue;
            for (f.bits(p)) |b| {
                if (k == row.conn.len) break;
                if (k > 0) try out.appendSlice(a, ", ");
                try out.append(a, '.');
                try dialect.pushIdent(a, out, e.names.get(b), .verilog);
                try out.append(a, '(');
                try inst.pushNets(row, a, out, row.conn[k .. k + 1]);
                try out.append(a, ')');
                k += 1;
            }
        }
    }
    try out.appendSlice(a, ");");
}
