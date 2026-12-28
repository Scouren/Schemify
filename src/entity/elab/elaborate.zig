//! Hierarchy elaboration: a top document, a bench config, a corner and overrides in, the tables a
//! netlister walks (`Elab`) out. The output stays hierarchical: one `Defs` row per distinct
//! specialization of a schematic impl, so a design that flattens to 10^6 leaves costs only its
//! distinct definitions.
//!
//! Spine: request -> config and corner -> top cell -> discover (resolve every reachable
//! cell, collect global labels) -> `rows.buildDef` (depth first, children before parents)
//! -> W037 -> name definitions -> mark used -> globals -> bench lines -> sort violations.
//! Never fails on design problems: they are violations. No I/O: `needs_open` lists cells
//! the caller opens before elaborating again.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const names_mod = @import("names.zig");
const nets = @import("nets.zig");
const iface_mod = @import("iface.zig");
const values = @import("values.zig");
const violations = @import("violations.zig");
const cells = @import("cells.zig");
const tables = @import("tables.zig");
const prepare = @import("prepare.zig");
const rows = @import("rows.zig");
const defs = @import("defs.zig");
const bench = @import("bench.zig");
const port_lines = @import("port_lines.zig");
const Name = names_mod.Name;
const NONE = values.NONE;
const Elaborator = prepare.Elaborator;

/// Elaborates `top` (a bench or any cell) for `req`. Every reached cell must be indexed;
/// cells whose schematic or body is needed must be open (else they are in `needs_open`).
/// Asserts `top` is live. The result is `gpa`-owned (`Elab.deinit`).
pub fn elaborate(
    gpa: Allocator,
    project: *const doc.project.Project,
    top: doc.open.DocHandle,
    req: prepare.Request,
    funcs: values.Funcs,
) Allocator.Error!tables.Elab {
    const d = project.doc(top).?;
    var e: Elaborator = .{
        .gpa = gpa,
        .arena = .init(gpa),
        .project = project,
        .top = top,
        .req = req,
        .funcs = funcs,
        .ev = .init(gpa),
    };
    defer e.deinit();
    errdefer e.out.deinit(gpa);
    try seedStarts(&e);
    const is_bench = d.kind == .shbench;
    const config = req.config orelse if (is_bench) d.headerValue("config") else null;
    const corner = req.corner orelse if (is_bench) d.headerValue("corner") else null;
    const top_row = cells.rowOf(project, d);
    const cn = if (top_row) |r| try cells.display(e.ar(), project, r) else cells.CellName.top;
    const top_cell = try e.intern(cn.cell);
    if (config) |c| try e.readConfig(d, c, top_cell);
    const corner_row = if (corner) |c| prepare.recordRow(&d.corners, d, c) else null;
    if (corner != null and corner_row == null) try e.requestFinding(
        top_cell,
        "corner `{s}` does not exist",
        .{corner.?},
    );
    if (corner_row) |r| try cornerSets(&e, d, r);
    try e.subst.appendSlice(gpa, req.overrides);
    const f = try iface_mod.Iface.fromDoc(
        gpa,
        &e.ev,
        d,
        .{ .cell = cn.cell, .stem = cn.stem, .row = top_row orelse NONE, .held = .open },
        &e.out.names,
    );
    _ = try e.pushCell(d, f);
    if (top_row) |r| try e.row_cell.put(gpa, r, 0);
    try port_lines.cell(gpa, d, &e.out.cells.items[0], &e.out.names, &e.viol);
    try e.discover();
    const top_vals = try e.defaults(0);
    const top_def = try rows.buildDef(&e, 0, top_vals, "");
    assert(e.stack.items.len == 0);
    try e.unmatchedInstRules(top_cell);
    try defs.nameDefs(&e);
    try mark(&e, top_def);
    try usedGlobals(&e);
    if (is_bench) try bench.benchLines(&e, d, corner_row);
    const no = &e.out.needs_open;
    no.shrinkRetainingCapacity(names_mod.sortDedup(no.items).len);
    e.out.violations = try .fromRows(gpa, e.viol, &e.out.names);
    e.viol = .empty;
    e.out.top = top_def orelse NONE;
    const out = e.out;
    e.out = .{};
    assert(out.defs.inst_start.items.len == out.defs.cell.items.len + 1);
    assert(out.top == NONE or out.top < out.defs.cell.items.len);
    return out;
}

fn seedStarts(e: *Elaborator) Allocator.Error!void {
    const o = &e.out;
    assert(o.defs.inst_start.items.len == 0);
    inline for (.{
        &o.defs.param_start,
        &o.defs.port_start,
        &o.defs.inh_start,
        &o.defs.inst_start,
        &o.defs.code_start,
        &o.insts.conn_start,
        &o.insts.param_start,
        &o.impls.body_start,
    }) |s| {
        try s.append(e.gpa, 0);
    }
    assert(o.defs.inst_start.items.len == 1);
}

fn cornerSets(e: *Elaborator, d: *const doc.Document, r: usize) Allocator.Error!void {
    const s = &d.strings;
    assert(r < d.corners.len);
    const span = d.corners.items(.attrs)[r];
    try e.subst.ensureUnusedCapacity(e.gpa, span.len); // at most one per attribute
    for (span.start..span.end()) |a| {
        const vals = d.pool.values(@intCast(a));
        if (!std.mem.eql(u8, s.get(d.pool.attr_key.items[a]), "set") or vals.len != 2) continue;
        e.subst.appendAssumeCapacity(.{ .name = s.get(vals[0]), .value = s.get(vals[1]) });
    }
    assert(e.subst.items.len <= span.len);
}

/// Marks `top` and every definition reachable from it through rows that are not
/// ignored (an explicit stack; each definition is pushed at most once).
fn mark(e: *Elaborator, top: ?u32) Allocator.Error!void {
    const gpa = e.gpa;
    const o = &e.out;
    assert(o.defs.used.items.len == 0);
    try o.defs.used.appendNTimes(gpa, false, o.defs.cell.items.len);
    const t = top orelse return;
    assert(t < o.defs.cell.items.len);
    var stack: std.ArrayList(u32) = .empty;
    defer stack.deinit(gpa);
    try stack.ensureTotalCapacity(gpa, o.defs.cell.items.len); // each definition once
    stack.appendAssumeCapacity(t);
    o.defs.used.items[t] = true;
    while (stack.pop()) |dd| { // each definition enters once (its flag)
        const r = o.instsOf(dd);
        for (r[0]..r[1]) |row| {
            if (o.insts.ignore.items[row] != .no) continue;
            const c = switch (o.insts.target.items[row]) {
                .def => |c| c,
                .leaf => continue,
            };
            if (o.defs.used.items[c]) continue;
            o.defs.used.items[c] = true;
            stack.appendAssumeCapacity(c);
        }
    }
    assert(o.defs.used.items.len == o.defs.cell.items.len);
}

/// Global net names used anywhere (connections and ports), sorted by text.
// tidy: allow-fn(allocation-in-loop) few names are global; reserving one slot per connection
// would cost a column for a handful of names
fn usedGlobals(e: *Elaborator) Allocator.Error!void {
    const gpa = e.gpa;
    const o = &e.out;
    assert(o.globals.items.len == 0);
    var seen = try std.DynamicBitSetUnmanaged.initEmpty(gpa, o.names.len());
    defer seen.deinit(gpa);
    for ([_][]const Name{ o.insts.conn.items, o.defs.port_net.items }) |list| for (list) |n| {
        if (n == names_mod.NONE or seen.isSet(n)) continue;
        seen.set(n);
        if (nets.glob(e.globals.items, &o.names, n)) try o.globals.append(gpa, n);
    };
    o.names.sort(o.globals.items);
    assert(o.globals.items.len <= o.names.len());
}
