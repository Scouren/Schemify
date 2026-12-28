//! Rows on their default template, written from elab's tables rather than from text: a subcircuit
//! instance is `add("instance", <local name>, *nets, <cell>)` (each dialect spells its own element
//! name: `X1` in SPICE, `\B[0] ` in Verilog), and a Verilog leaf is
//! `verilog(<local name>, *bits, <model>, module=, file=, pins=, dirs=, params…, code=)` with its
//! buses expanded one bit per node, most significant first. Every other row is read from its
//! rendered text.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const elab = @import("../../entity/elab/elab.zig");
const dialect = @import("dialect.zig");
const plan_mod = @import("plan.zig");
const deck = @import("deck.zig");
const py = @import("py.zig");
const rd = @import("spice_read.zig");
const NONE = dialect.NONE;
const Elab = elab.Elab;
const COMPUTED = elab.tables.COMPUTED;

/// What the structural rows read.
pub const Rows = struct {
    e: *const Elab,
    plans: *const plan_mod.Plans,
    d: dialect.Dialect,
    respellings: []const dialect.Respelling,
};

/// Writes instance row `row` as a builder call when it is on its default template as an
/// instance or a Verilog leaf; returns false when its text is to be read instead.
pub fn structural(r: *rd.Reader, rows: Rows, row: u32) !bool {
    const e = rows.e;
    assert(row < e.insts.name.items.len);
    const p = rows.plans.ofRow(e, row);
    if (p.form != .default) return false;
    const spice = rows.d != .verilog;
    const inst_row = switch (p.lang) {
        .Schematic => true,
        .Spice => spice,
        else => false,
    };
    if (inst_row) {
        try instance(r, rows, row);
        return true;
    }
    if (p.lang == .Verilog) {
        try verilog(r, rows, row, p);
        return true;
    }
    assert(p.lang != .Schematic);
    return false;
}

fn netArg(rows: Rows, n: dialect.Name) py.Arg {
    assert(rows.e.names.len() > 0);
    if (n == NONE) return .{ .str = "?" };
    const t = dialect.spelled(rows.e, rows.respellings, n);
    assert(t.len > 0);
    return .{ .str = t };
}

/// The cell an instance row names: its definition's subckt name, or the leaf's stem.
fn cellName(e: *const Elab, row: u32) []const u8 {
    assert(row < e.insts.target.items.len);
    const n = switch (e.insts.target.items[row]) {
        .def => |d| e.defs.name.items[d],
        .leaf => |l| e.cells.items[e.impls.cell.items[l]].stem,
    };
    assert(n != NONE);
    return e.names.get(n);
}

fn instance(r: *rd.Reader, rows: Rows, row: u32) !void {
    assert(row < rows.e.insts.name.items.len);
    const e = rows.e;
    const a = r.a;
    const conn = e.conns(row);
    const args = try a.alloc(py.Arg, conn.len + 3);
    args[0] = .{ .str = "instance" };
    args[1] = .{ .str = e.names.get(e.insts.name.items[row]) };
    for (args[2 .. args.len - 1], conn) |*x, n| x.* = netArg(rows, n);
    args[args.len - 1] = .{ .str = cellName(e, row) };
    try r.emit(.netlist, .{ .method = "add", .args = args });
    assert(args.len == conn.len + 3);
}

/// A Verilog leaf: ordinary non-alias pins' bits, then inherited pins' bits, `in` for an ordinary
/// `in` pin, `out` for every other.
fn verilog(r: *rd.Reader, rows: Rows, row: u32, p: *const plan_mod.Plan) !void {
    assert(p.lang == .Verilog);
    const e = rows.e;
    const a = r.a;
    const leaf = e.insts.target.items[row].leaf;
    const f = &e.cells.items[e.impls.cell.items[leaf]];
    const conn = e.conns(row);
    var args: std.ArrayList(py.Arg) = .empty;
    var pins: std.ArrayList([]const u8) = .empty;
    var dirs: std.ArrayList([]const u8) = .empty;
    try args.append(a, .{ .str = e.names.get(e.insts.name.items[row]) });
    for ([_]bool{ false, true }) |inherited| {
        for (0..f.pin_name.items.len) |pin| {
            const inh = f.pin_inherit.items[pin] != NONE;
            if (inh != inherited or (!inh and f.pin_alias.items[pin] != NONE)) continue;
            const bits = p.slots[pin].of(conn);
            const names = f.bits(pin);
            for (bits, 0..) |n, k| {
                try args.append(a, netArg(rows, n));
                try pins.append(a, if (k < names.len) e.names.get(names[k]) else "?");
                try dirs.append(a, if (plan_mod.isInput(f, pin)) "in" else "out");
            }
        }
    }
    try args.append(a, .{ .str = e.names.get(p.modelName(e, row, f.stem)) });
    var kws: std.ArrayList(py.Kw) = .empty;
    try kws.append(a, .{ .k = "module", .v = .{ .str = deck.stem(e, leaf) } });
    if (deck.compiledSource(e, leaf)) {
        const file = try std.fmt.allocPrint(
            a,
            "{s}.{s}",
            .{ deck.stem(e, leaf), deck.verilogExt(e, leaf) },
        );
        try kws.append(a, .{ .k = "file", .v = .{ .str = file } });
    }
    try kws.append(a, .{ .k = "pins", .v = .{ .raw = try py.seq(a, pins.items, true) } });
    try kws.append(a, .{ .k = "dirs", .v = .{ .raw = try py.seq(a, dirs.items, true) } });
    try params(a, e, row, p, &kws);
    try code(a, e, leaf, &kws);
    try r.emit(.netlist, .{ .method = "verilog", .args = args.items, .kws = kws.items });
    assert(pins.items.len == dirs.items.len);
}

/// Every non-computed param but the `model` one, defaults included.
fn params(
    a: Allocator,
    e: *const Elab,
    row: u32,
    p: *const plan_mod.Plan,
    kws: *std.ArrayList(py.Kw),
) !void {
    assert(row < e.insts.name.items.len);
    const ps = e.paramsOf(row);
    const model: usize = switch (p.model) {
        .param => |k| ps[0] + k,
        else => std.math.maxInt(usize),
    };
    assert(ps[0] <= ps[1]);
    for (ps[0]..ps[1]) |k| {
        if (e.insts.param_flags.items[k] & COMPUTED != 0 or k == model) continue;
        const name = e.names.get(e.insts.param_name.items[k]);
        try kws.append(
            a,
            .{ .k = name, .v = .{ .str = e.names.get(e.insts.param_text.items[k]) } },
        );
    }
}

/// The impl's `body` (the module source), for the dialects that write it (Verilog).
fn code(a: Allocator, e: *const Elab, leaf: u32, kws: *std.ArrayList(py.Kw)) !void {
    assert(leaf < e.impls.cell.items.len);
    const im = &e.impls;
    const lines = im.body.items[im.body_start.items[leaf]..im.body_start.items[leaf + 1]];
    if (lines.len == 0) return;
    var text: std.ArrayList(u8) = .empty;
    for (lines) |l| {
        try text.appendSlice(a, e.names.get(l));
        try text.append(a, '\n');
    }
    assert(text.items.len > 0);
    try kws.append(a, .{ .k = "code", .v = .{ .str = text.items } });
}
