//! Once-only text: the used impls and recorded row models in; a deck's Verilog-A loads, its
//! `.model` lines, espice's `.verilog` loads and the impl bodies out, each sorted and deduplicated.
//! Only impls some emitted row uses (or a used definition's body) count.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const elab = @import("../../entity/elab/elab.zig");
const dialect = @import("dialect.zig");
const layout = @import("layout.zig");
const inst = @import("inst.zig");
const deck = @import("deck.zig");
const Dialect = dialect.Dialect;
const NONE = dialect.NONE;
const Elab = elab.Elab;

fn dedupStr(v: [][]const u8) [][]const u8 {
    assert(v.len < std.math.maxInt(u32));
    if (v.len == 0) return v;
    var n: usize = 1;
    for (v[1..]) |x| {
        if (!std.mem.eql(u8, x, v[n - 1])) {
            v[n] = x;
            n += 1;
        }
    }
    assert(n <= v.len);
    return v[0..n];
}

fn orderOpt(x: ?[]const u8, y: ?[]const u8) std.math.Order {
    if (x == null) return if (y == null) .eq else .lt;
    if (y == null) return .gt;
    return std.mem.order(u8, x.?, y.?);
}

fn cmpModel(x: layout.Model, y: layout.Model) std.math.Order {
    const n = std.mem.order(u8, x.name, y.name);
    if (n != .eq) return n;
    const k = std.mem.order(u8, x.kind, y.kind);
    if (k != .eq) return k;
    return orderOpt(x.simulation, y.simulation);
}

fn lessModel(_: void, x: layout.Model, y: layout.Model) bool {
    return cmpModel(x, y) == .lt;
}

/// Fills `out`'s loads, models and bodies for the rows that used `uses`.
pub fn onceOnly(
    a: Allocator,
    out: *layout.Deck,
    e: *const Elab,
    d: Dialect,
    uses: *const inst.Uses,
) !void {
    assert(out.osdi_loads.len == 0);
    assert(uses.impl_used.len == e.impls.cell.items.len);
    assert(out.bodies.len == 0);
    assert(out.models.len == 0);
    var osdi: std.ArrayList([]const u8) = .empty;
    var verilog: std.ArrayList([]const u8) = .empty;
    var models: std.ArrayList(layout.Model) = .empty;
    // Loads and models: ngspice and espice only.
    if (d == .ngspice or d == .espice) try loadsAndModels(
        a,
        e,
        d,
        uses,
        .{ .osdi = &osdi, .verilog = &verilog, .models = &models },
    );
    std.mem.sort([]const u8, osdi.items, {}, dialect.lessStr);
    std.mem.sort([]const u8, verilog.items, {}, dialect.lessStr);
    std.mem.sort(layout.Model, models.items, {}, lessModel);
    const stems = dedupStr(osdi.items);
    const files = dedupStr(verilog.items);
    assert(files.len == 0 or d == .espice);
    var m: usize = 0;
    for (models.items) |x| {
        if (m > 0 and cmpModel(models.items[m - 1], x) == .eq) continue;
        models.items[m] = x;
        m += 1;
    }
    const loads = try a.alloc([]const u8, stems.len);
    for (loads, stems) |*l, s| l.* = try std.fmt.allocPrint(a, "{s}.va", .{s});
    out.osdi_loads = loads;
    out.models = models.items[0..m];
    // ponytail: SpiceRack's deck spells no `.verilog` load, so espice's are once-only text ahead of
    // the bodies.
    var bodies_list: std.ArrayList([]const u8) = .empty;
    for (files) |f| try bodies_list.append(
        a,
        try std.fmt.allocPrint(a, ".verilog \"{s}\"\n", .{f}),
    );
    try bodies(a, e, d, uses, &bodies_list);
    out.bodies = bodies_list.items;
    out.verilog_loads = @intCast(files.len);
}

/// The lists `loadsAndModels` fills (each empty on entry).
const Collected = struct {
    osdi: *std.ArrayList([]const u8),
    verilog: *std.ArrayList([]const u8),
    models: *std.ArrayList(layout.Model),
};

/// Collects the OSDI stems, espice's `.verilog` file names and the `.model` lines of the used
/// impls.
fn loadsAndModels(
    a: Allocator,
    e: *const Elab,
    d: Dialect,
    uses: *const inst.Uses,
    out: Collected,
) !void {
    assert(d == .ngspice or d == .espice);
    const osdi = out.osdi;
    const verilog = out.verilog;
    const models = out.models;
    assert(osdi.items.len == 0);
    assert(verilog.items.len == 0);
    assert(models.items.len == 0);
    const espice = d == .espice;
    const eql = std.mem.eql;
    const n: u32 = @intCast(e.impls.cell.items.len);
    for (0..n) |l32| {
        const leaf: u32 = @intCast(l32);
        if (!uses.impl_used[leaf] or !deck.compiledSource(e, leaf)) continue;
        const word = deck.lang(e, leaf);
        if (eql(u8, word, "veriloga")) try osdi.append(a, deck.stem(e, leaf));
        if (eql(u8, word, "verilog") and espice) {
            const f = try std.fmt.allocPrint(
                a,
                "{s}.{s}",
                .{ deck.stem(e, leaf), deck.verilogExt(e, leaf) },
            );
            try verilog.append(a, f);
        }
    }
    var all: std.ArrayList(inst.ModelUse) = .empty;
    for (0..n) |l32| {
        const leaf: u32 = @intCast(l32);
        if (!uses.impl_used[leaf]) continue;
        const iface = &e.cells.items[e.impls.cell.items[leaf]];
        const model = iface.impl_model.items[e.impls.index.items[leaf]];
        if (model != NONE) try all.append(a, .{ .model = model, .leaf = leaf });
    }
    try all.appendSlice(a, uses.models.items);
    for (all.items) |mu| {
        assert(uses.impl_used[mu.leaf]);
        const name = e.names.get(mu.model);
        const word = deck.lang(e, mu.leaf);
        const compiled = deck.compiledSource(e, mu.leaf);
        const is_verilog = eql(u8, word, "verilog");
        if ((eql(u8, word, "veriloga") and compiled) or (is_verilog and espice and compiled)) {
            const kind = deck.stem(e, mu.leaf);
            try models.append(a, .{ .name = name, .kind = kind, .verilog = is_verilog });
        } else if (is_verilog and d == .ngspice) {
            const sim = try std.fmt.allocPrint(a, "\"{s}.vvp\"", .{deck.stem(e, mu.leaf)});
            try models.append(
                a,
                .{ .name = name, .kind = "d_cosim", .simulation = sim, .verilog = true },
            );
        }
    }
}

const BodyKey = struct { cell: []const u8, imp: []const u8, leaf: u32 };

fn lessBody(_: void, x: BodyKey, y: BodyKey) bool {
    const c = std.mem.order(u8, x.cell, y.cell);
    if (c != .eq) return c == .lt;
    // Rust's `sort_by` is stable: equal keys keep row order.
    const i = std.mem.order(u8, x.imp, y.imp);
    if (i != .eq) return i == .lt;
    return x.leaf < y.leaf;
}

/// The impl bodies written once, by (cell, impl name).
fn bodies(
    a: Allocator,
    e: *const Elab,
    d: Dialect,
    uses: *const inst.Uses,
    out: *std.ArrayList([]const u8),
) !void {
    assert(out.items.len == 0 or d == .espice);
    assert(e.defs.body.items.len == e.defs.used.items.len);
    const used = try a.dupe(bool, uses.impl_used);
    for (e.defs.body.items, e.defs.used.items) |leaf, u| {
        if (leaf != NONE and u) used[leaf] = true;
    }
    var rows: std.ArrayList(BodyKey) = .empty;
    const eql = std.mem.eql;
    for (0..e.impls.cell.items.len) |l| {
        const leaf: u32 = @intCast(l);
        const word = deck.lang(e, leaf);
        const wanted = if (d == .verilog)
            eql(u8, word, "verilog")
        else if (eql(u8, word, "spice"))
            true
        else if (eql(u8, word, "veriloga"))
            !deck.compiledSource(e, leaf) and d != .cdl
        else if (eql(u8, word, "schematic"))
            d != .cdl
        else
            false;
        const im = &e.impls;
        const has_body = im.body_start.items[leaf] < im.body_start.items[leaf + 1];
        if (!(used[leaf] and wanted and has_body)) continue;
        const iface = &e.cells.items[im.cell.items[leaf]];
        const imp = e.names.get(iface.impl_name.items[im.index.items[leaf]]);
        try rows.append(a, .{ .cell = e.names.get(iface.cell), .imp = imp, .leaf = leaf });
    }
    std.mem.sort(BodyKey, rows.items, {}, lessBody);
    for (rows.items) |r| {
        var text: dialect.List = .empty;
        const im = &e.impls;
        for (im.body.items[im.body_start.items[r.leaf]..im.body_start.items[r.leaf + 1]]) |ln| {
            try text.appendSlice(a, e.names.get(ln));
            try text.append(a, '\n');
        }
        assert(text.items.len > 0);
        assert(text.items[text.items.len - 1] == '\n');
        try out.append(a, text.items);
    }
}
