//! The snapshot tables of the active document: `instances`, `wires` and `labels` from its tables,
//! `nets` and `violations` (with the wires' and labels' `net` columns) from its elab state, and
//! `results` from the shown run. Never filled: `inst_params`, `paths`, `name_map`, `doc_vars`,
//! `bench_specs`, `bench_outputs`, `ui_nodes`. ponytail: every group is refilled whole when its key
//! moved (O(rows)); patch along the document's change log when a profile asks. Allocation failure
//! is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../../abi/abi.zig");
const doc = @import("../../../entity/doc/doc.zig");
const elab = @import("../../../entity/elab/elab.zig");
const expr = @import("../../../entity/expr/expr.zig");
const editor = @import("../../commands/editor.zig");

const Editor = editor.Editor;
const Document = doc.Document;
const none_net = std.math.maxInt(u32);

/// Fills `instances`, `wires` and `labels` from `d` (the document with wire id `id`); the
/// wires' and labels' `net` columns from `st` when its nets cover them, else `u32::MAX`.
pub fn fillDoc(
    snap: *abi.Snapshots,
    gpa: Allocator,
    a: Allocator,
    d: *const Document,
    id: u32,
    st: ?*const elab.CellState,
) !void {
    assert(d.instances.len <= abi.snapshot.rows_max);
    assert(d.wires.len <= abi.snapshot.rows_max);
    const inst = d.instances.slice();
    const n = inst.len;
    const col = abi.col;
    try snap.fill(gpa, .instances, col.instances.doc, u32, try repeat(a, id, n));
    try snap.fill(gpa, .instances, col.instances.id, u32, try rawIds(a, inst.items(.id)));
    try snap.fill(gpa, .instances, col.instances.x, i32, inst.items(.x));
    try snap.fill(gpa, .instances, col.instances.y, i32, inst.items(.y));
    const orient = try a.alloc(u8, n);
    for (orient, inst.items(.orient)) |*o, v| o.* = @backingInt(v);
    try snap.fill(gpa, .instances, col.instances.orient, u8, orient);
    try snap.fillStrings(gpa, .instances, col.instances.cell, try texts(a, d, inst.items(.cell)));
    try snap.fillStrings(gpa, .instances, col.instances.name, try texts(a, d, inst.items(.name)));

    const w = d.wires.slice();
    try snap.fill(gpa, .wires, col.wires.doc, u32, try repeat(a, id, w.len));
    try snap.fill(gpa, .wires, col.wires.id, u32, try rawIds(a, w.items(.id)));
    try snap.fill(gpa, .wires, col.wires.x1, i32, w.items(.x1));
    try snap.fill(gpa, .wires, col.wires.y1, i32, w.items(.y1));
    try snap.fill(gpa, .wires, col.wires.x2, i32, w.items(.x2));
    try snap.fill(gpa, .wires, col.wires.y2, i32, w.items(.y2));
    const wire_net = if (st) |s| s.nets.wire_net.items else &.{};
    try snap.fill(gpa, .wires, col.wires.net, u32, try netsOf(a, wire_net, w.len));

    const l = d.labels.slice();
    try snap.fill(gpa, .labels, col.labels.doc, u32, try repeat(a, id, l.len));
    try snap.fill(gpa, .labels, col.labels.id, u32, try rawIds(a, l.items(.id)));
    try snap.fill(gpa, .labels, col.labels.x, i32, l.items(.x));
    try snap.fill(gpa, .labels, col.labels.y, i32, l.items(.y));
    const label_net = if (st) |s| s.nets.label_net.items else &.{};
    try snap.fill(gpa, .labels, col.labels.net, u32, try netsOf(a, label_net, l.len));
    try snap.fillStrings(gpa, .labels, col.labels.text, try texts(a, d, l.items(.text)));
}

/// Empties every table `fillDoc` writes (no active document).
pub fn clearDoc(snap: *abi.Snapshots, gpa: Allocator) !void {
    for ([_]abi.Table{ .instances, .wires, .labels }) |t| {
        for (abi.columns(t), 0..) |def, c| try clearColumn(snap, gpa, t, @intCast(c), def.ty);
    }
}

/// Fills `nets` and `violations` from `st` (empty tables without it).
pub fn fillCell(
    snap: *abi.Snapshots,
    gpa: Allocator,
    a: Allocator,
    st: ?*const elab.CellState,
) !void {
    const col = abi.col;
    assert(snap.tables.len == abi.Table.count);
    const empty: elab.CellState = .{};
    const c = st orelse &empty;
    const nets = &c.nets;
    const names = try a.alloc([]const u8, nets.net_name.items.len);
    for (names, nets.net_name.items) |*o, nm| o.* = c.names.get(nm);
    try snap.fillStrings(gpa, .nets, col.nets.name, names);
    try snap.fill(gpa, .nets, col.nets.width, u16, nets.net_width.items);
    try snap.fill(gpa, .nets, col.nets.global, u8, nets.net_global.items);
    try snap.fill(gpa, .nets, col.nets.pin_count, u32, nets.net_pins.items);

    const rows = c.violations.rows.items;
    const codes = try a.alloc([]const u8, rows.len);
    const sev = try a.alloc(u8, rows.len);
    const obj = try a.alloc(u32, rows.len);
    const param = try a.alloc([]const u8, rows.len);
    for (rows, codes, sev, obj, param) |r, *cd, *s, *o, *p| {
        cd.* = r.code.asStr();
        s.* = @backingInt(r.code.severity());
        o.* = @backingInt(r.object);
        p.* = if (r.param == elab.names.NONE) "" else c.names.get(r.param);
    }
    try snap.fillStrings(gpa, .violations, col.violations.code, codes);
    try snap.fill(gpa, .violations, col.violations.severity, u8, sev);
    try snap.fill(gpa, .violations, col.violations.object, u32, obj);
    try snap.fillStrings(gpa, .violations, col.violations.param, param);
}

/// Fills `results`: one row per finished job and output of the shown run: job, output name, value
/// text (empty when none) and pass (1 pass, 2 fail, 0 no spec).
pub fn fillResults(snap: *abi.Snapshots, gpa: Allocator, a: Allocator, e: *const Editor) !void {
    const col = abi.col;
    var jobs: std.ArrayList(u32) = .empty;
    var outs: std.ArrayList([]const u8) = .empty;
    var vals: std.ArrayList([]const u8) = .empty;
    var pass: std.ArrayList(u8) = .empty;
    if (e.sim.run) |*r| {
        const res = &r.results;
        const spec_of = try a.alloc(?u16, res.outputs.len);
        for (spec_of, 0..) |*s, o| s.* = for (res.specs, 0..) |out, k| {
            if (out == o) break @intCast(k);
        } else null;
        const states = r.jobs.state.items;
        assert(states.len == r.jobs.len());
        for (states, 0..) |st, j| {
            if (!st.finished()) continue;
            for (res.outputs, spec_of, 0..) |name, spec, o| {
                try jobs.append(a, @intCast(j));
                try outs.append(a, name);
                try vals.append(a, try valueText(a, res.valueOf(@intCast(j), @intCast(o))));
                const p: u8 = if (spec) |k| switch (res.passOf(@intCast(j), k)) {
                    .pass => 1,
                    .fail => 2,
                    .unknown => 0,
                } else 0;
                try pass.append(a, p);
            }
        }
    }
    try snap.fill(gpa, .results, col.results.job, u32, jobs.items);
    try snap.fillStrings(gpa, .results, col.results.output, outs.items);
    try snap.fillStrings(gpa, .results, col.results.value, vals.items);
    try snap.fill(gpa, .results, col.results.pass, u8, pass.items);
    assert(snap.rows(.results) == jobs.items.len);
}

fn valueText(a: Allocator, v: ?f64) Allocator.Error![]const u8 {
    const x = v orelse return "";
    var buf: [expr.num_text.num_text_max]u8 = undefined;
    return a.dupe(u8, expr.num_text.formatNum(&buf, x));
}

fn repeat(a: Allocator, v: u32, n: usize) Allocator.Error![]u32 {
    const out = try a.alloc(u32, n);
    @memset(out, v);
    return out;
}

fn rawIds(a: Allocator, ids: []const doc.strings.ObjId) Allocator.Error![]u32 {
    const out = try a.alloc(u32, ids.len);
    for (out, ids) |*o, i| o.* = @backingInt(i);
    return out;
}

fn texts(a: Allocator, d: *const Document, syms: []const doc.strings.Sym) ![][]const u8 {
    const out = try a.alloc([]const u8, syms.len);
    for (out, syms) |*o, s| o.* = d.strings.get(s);
    return out;
}

/// The net of each of `n` rows: `have` when it covers them, else unelaborated.
fn netsOf(a: Allocator, have: []const u32, n: usize) Allocator.Error![]const u32 {
    if (have.len == n) return have;
    const out = try a.alloc(u32, n);
    @memset(out, none_net);
    return out;
}

fn clearColumn(
    snap: *abi.Snapshots,
    gpa: Allocator,
    t: abi.Table,
    c: u32,
    ty: abi.ColType,
) !void {
    switch (ty) {
        .u8 => try snap.fill(gpa, t, c, u8, &.{}),
        .u16 => try snap.fill(gpa, t, c, u16, &.{}),
        .u32 => try snap.fill(gpa, t, c, u32, &.{}),
        .i32 => try snap.fill(gpa, t, c, i32, &.{}),
        .str => try snap.fillStrings(gpa, t, c, &.{}),
    }
}
