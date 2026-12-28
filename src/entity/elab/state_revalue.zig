//! Value edits in, the graph's programs and edges patched and the dirty nodes out: what lets
//! `CellState.recompute` re-evaluate only an edit's dependents. A change the graph cannot absorb in
//! place returns false and the caller rebuilds the graph.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const values = @import("values.zig");
const iface_mod = @import("iface.zig");
const graph_mod = @import("graph.zig");
const overrides = @import("overrides.zig");
const state = @import("state.zig");
const CellState = state.CellState;
const NONE = values.NONE;
const VAR = values.VAR;
const OWN = graph_mod.OWN;
const Sym = doc.Sym;

/// A node whose program source changed: own-scope text, or null (back to the cell's
/// default in the child scope) for override node `(inst, param)`.
const Retext = struct {
    node: u32,
    sym: ?Sym,
    syntax: values.Syntax = .expr,
    inst: usize = 0,
    param: usize = 0,
};

/// Recompiles the expressions whose text changed and points a node whose override was
/// added or removed at its new program. False when the change is structural.
pub fn diffValues(
    st: *CellState,
    gpa: Allocator,
    d: *const doc.Document,
    insts: []const doc.ObjId,
    vars: bool,
    dirty: *std.ArrayList(u32),
) Allocator.Error!bool {
    if (st.graph.cyclic.items.len > 0) return false; // cycle nodes had their edges cut
    var nodes: std.ArrayList(Retext) = .empty;
    defer nodes.deinit(gpa);
    for (insts) |id| {
        const loc = d.findId(id) orelse return false;
        try instTexts(st, gpa, d, loc.row, &nodes);
    }
    if (vars and !try varTexts(st, gpa, d, &nodes)) return false;
    var new_deps: std.ArrayList(u32) = .empty;
    defer new_deps.deinit(gpa);
    for (nodes.items) |rt| assert(rt.node < st.graph.len());
    try dirty.ensureUnusedCapacity(gpa, nodes.items.len);
    for (nodes.items) |rt| {
        if (!try retext(st, gpa, d, rt, &new_deps)) return false;
        dirty.appendAssumeCapacity(rt.node);
    }
    for (dirty.items) |n| assert(n < st.graph.len());
    return true;
}

fn retext(
    st: *CellState,
    gpa: Allocator,
    d: *const doc.Document,
    rt: Retext,
    new_deps: *std.ArrayList(u32),
) Allocator.Error!bool {
    const g = &st.graph;
    const n = rt.node;
    assert(n < g.len());
    new_deps.clearRetainingCapacity();
    var table: u32 = undefined;
    var prog: u32 = undefined;
    var src: Sym = .none;
    if (rt.sym) |sym| {
        const me = &st.ifaces.items[0];
        const scope: iface_mod.OwnScope = .{
            .names = &st.names,
            .params = me.param_name.items,
            .vars = g.var_name.items,
        };
        prog = try g.progs.push(
            gpa,
            &st.ev.?,
            &st.names,
            .{ .text = d.strings.get(sym), .syntax = rt.syntax },
            scope,
        );
        const refs = g.progs.refsOf(prog);
        try new_deps.ensureTotalCapacity(gpa, refs.len);
        for (refs) |r| new_deps.appendAssumeCapacity(graph_mod.ownNode(g.params, r));
        table = OWN;
        src = sym;
    } else {
        const i = rt.inst;
        table = st.inst_iface.items[i];
        const c = &st.ifaces.items[table];
        prog = c.param_prog.items[rt.param];
        for (c.param_bound.items[rt.param]) |b| {
            if (b == NONE) continue;
            for (c.progs.refsOf(b)) |r| {
                if (r & VAR != 0 and g.childVar(@intCast(i), r & ~VAR) == null) return false;
            }
        }
        const refs = c.progs.refsOf(prog);
        try new_deps.ensureTotalCapacity(gpa, refs.len);
        for (refs) |r| {
            const dd = if (r & VAR == 0) g.inst_first.items[i] + r else g.childVar(
                @intCast(i),
                r & ~VAR,
            ) orelse return false;
            new_deps.appendAssumeCapacity(dd);
        }
    }
    assert(table != NONE);
    for (new_deps.items) |dep| assert(dep < g.len()); // a dependency is a graph node
    if (!std.mem.eql(
        u32,
        new_deps.items,
        g.nodeDeps(n),
    ) and !try g.setDeps(gpa, n, new_deps.items)) return false;
    g.table.items[n] = table;
    g.prog.items[n] = prog;
    g.src.items[n] = src;
    return true;
}

/// Points the programs of own vars `vars` and own params `params` at their current `cached`
/// attribute, marking dirty the ones whose value rests on it. False when a name is not an own var
/// or param.
pub fn refreshCached(
    st: *CellState,
    gpa: Allocator,
    d: *const doc.Document,
    vars: []const []const u8,
    params: []const []const u8,
    dirty: *std.ArrayList(u32),
) Allocator.Error!bool {
    const g = &st.graph;
    assert(g.unverified.items.len == g.len());
    try dirty.ensureUnusedCapacity(gpa, vars.len + params.len);
    for (0..vars.len + params.len) |k| {
        const is_param = k >= vars.len;
        const name = if (is_param) params[k - vars.len] else vars[k];
        const n = st.names.find(name) orelse return false;
        const slot: ?usize = if (is_param)
            std.mem.indexOfScalar(u32, st.ifaces.items[0].param_name.items, n)
        else if (std.mem.indexOfScalar(u32, g.var_name.items, n)) |v| g.params + v else null;
        const node: u32 = @intCast(slot orelse return false);
        const table = if (is_param) &d.params else &d.doc_blocks;
        const kind: @import("../format/format.zig").RecordKind = if (is_param) .param else .@"var";
        const r = for (0..table.len) |r| {
            if (table.items(
                .kind,
            )[r] == kind and std.mem.eql(
                u8,
                d.strings.get(table.items(.fields)[r][0]),
                name,
            )) break r;
        } else return false;
        const cached = try iface_mod.cached(gpa, d, table.items(.attrs)[r], &st.names);
        const prog = g.prog.items[node];
        const progs = if (g.table.items[node] == OWN) &g.progs else blk: {
            assert(g.table.items[node] == g.own);
            break :blk &st.ifaces.items[g.own].progs;
        };
        assert(prog < progs.cached.items.len);
        progs.cached.items[prog] = cached;
        const stale = g.unverified.items[node] or g.vals.items[node].isErr();
        if (stale) dirty.appendAssumeCapacity(node);
    }
    return true;
}

/// Appends the param nodes of instance row `i` whose source changed.
fn instTexts(
    st: *const CellState,
    gpa: Allocator,
    d: *const doc.Document,
    i: u32,
    out: *std.ArrayList(Retext),
) Allocator.Error!void {
    const g = &st.graph;
    assert(i < st.inst_iface.items.len);
    const t = st.inst_iface.items[i];
    if (t == NONE) return;
    const c = &st.ifaces.items[t];
    const first = g.inst_first.items[i];
    assert(first + c.param_name.items.len <= g.len());
    var rows: std.ArrayList(overrides.OverrideRow) = .empty;
    defer rows.deinit(gpa);
    try overrides.overridesOf(gpa, d, i, &rows);
    try out.ensureUnusedCapacity(gpa, c.param_name.items.len);
    for (0..c.param_name.items.len) |k| {
        const n = first + @as(u32, @intCast(k));
        const now = if (c.param_computed.items[k]) null else overrides.overrideIn(
            rows.items,
            st.names.get(c.param_name.items[k]),
        );
        const was: ?Sym = if (g.table.items[n] == OWN) g.src.items[n] else null;
        if (was == null and now == null) continue;
        if (was != null and now != null and was.? == now.?) continue;
        out.appendAssumeCapacity(.{
            .node = n,
            .sym = now,
            .syntax = c.param_kind.items[k].syntax(),
            .inst = i,
            .param = k,
        });
    }
}

/// Appends the own var nodes whose expression text changed; false when a var was added or
/// removed (structural).
fn varTexts(
    st: *const CellState,
    gpa: Allocator,
    d: *const doc.Document,
    out: *std.ArrayList(Retext),
) Allocator.Error!bool {
    const g = &st.graph;
    const kinds = d.doc_blocks.items(.kind);
    var count: usize = 0;
    for (kinds) |k| count += @intFromBool(k == .@"var");
    if (count != st.ifaces.items[0].var_name.items.len) return false;
    assert(g.params + count <= g.len());
    try out.ensureUnusedCapacity(gpa, count);
    var v: u32 = 0;
    for (kinds, 0..) |k, r| {
        if (k != .@"var") continue;
        const n = g.params + v;
        v += 1;
        const sym = d.doc_blocks.items(.fields)[r][1];
        if (g.src.items[n] != sym) out.appendAssumeCapacity(.{ .node = n, .sym = sym });
    }
    assert(v == count);
    return true;
}
