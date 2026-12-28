//! One cell document and its interfaces in, its expression graph out: one node per value the cell
//! defines or instantiates, edges "depends on", a topological order, and the in-place dependency
//! edits an incremental recompute needs. Evaluation over the graph is `eval.zig`'s.
//!
//! Node layout: `[0, P)` own params; `[P, P + V)` own vars (substituted vars appended);
//! then per resolved instance one node per param of its cell (`inst_first[i] + k`); then
//! child vars created on demand. Nodes < 2^32 - 2. Lifetime: until a structural edit.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const expr = @import("../expr/expr.zig");
const names_mod = @import("names.zig");
const iface_mod = @import("iface.zig");
const values = @import("values.zig");
const overrides = @import("overrides.zig");
const Name = names_mod.Name;
const Names = names_mod.Names;
const Iface = iface_mod.Iface;
const Val = values.Val;
const Ref = values.Ref;
const VAR = values.VAR;
const NONE = values.NONE;
const Sym = doc.Sym;

/// Program table of a node: the graph's own table (overrides, substituted vars).
pub const OWN: u32 = std.math.maxInt(u32) - 1;

/// A node on a dependency cycle and its `X005` error.
const CyclicNode = struct { node: u32, err: values.XErr };

/// One node's identity columns, as `Graph.push` appends them.
/// `owner` is `NONE` for an own node.
const Row = struct { owner: u32 = NONE, slot: u32, table: u32, prog: u32, src: Sym = .none };

/// The node a child var of one instance got.
const ChildVar = struct { inst: u32, var_: u32, node: u32 };

/// One substitution of an own var's expression (`set` lines, request overrides).
pub const Subst = struct { name: Name, text: []const u8 };

/// What building and evaluating a graph reads besides the graph.
pub const Env = struct {
    gpa: Allocator,
    ifaces: []const Iface,
    funcs: values.Funcs,
    ev: *values.Ev,
    names: *Names,

    /// The evaluation memory and plugins of this environment, as `Progs.eval` takes them.
    pub fn run(env: Env) values.Run {
        return .{ .gpa = env.gpa, .funcs = env.funcs, .ev = env.ev, .names = env.names };
    }
};

/// One cell's dependency graph and its current values.
pub const Graph = struct {
    /// Instance row owning the node, or `NONE` for own params/vars.
    owner: std.ArrayList(u32) = .empty,
    /// Param index (own or child), or `VAR | var index`.
    slot: std.ArrayList(u32) = .empty,
    /// Program table of the node: `OWN`, or the interface index holding it.
    table: std.ArrayList(u32) = .empty,
    prog: std.ArrayList(u32) = .empty,
    /// Doc symbol of the node's text in the own document (change detection), or `.none`.
    src: std.ArrayList(Sym) = .empty,
    dep_start: std.ArrayList(u32) = .empty,
    dep_end: std.ArrayList(u32) = .empty,
    deps: std.ArrayList(u32) = .empty,
    /// Dependents; a superset after `setDeps` dropped an edge.
    rdep_start: std.ArrayList(u32) = .empty,
    rdep_end: std.ArrayList(u32) = .empty,
    rdeps: std.ArrayList(u32) = .empty,
    /// Edges at the last build (`setDeps` gives up past four times this).
    edges: usize = 0,
    rank: std.ArrayList(u32) = .empty,
    /// Nodes in topological order (dependencies first).
    order: std.ArrayList(u32) = .empty,
    /// Nodes on a dependency cycle (`X005`), sorted by node.
    cyclic: std.ArrayList(CyclicNode) = .empty,
    /// Current value per node (default context in the editor).
    vals: std.ArrayList(Val) = .empty,
    /// The value rests on a `cached` stand-in for a missing plugin function.
    unverified: std.ArrayList(bool) = .empty,
    own: u32 = 0,
    params: u32 = 0,
    vars: u32 = 0,
    /// Own var names (interface vars, then added ones).
    var_name: std.ArrayList(Name) = .empty,
    /// First node of each instance's block, or `NONE`.
    inst_first: std.ArrayList(u32) = .empty,
    inst_iface: std.ArrayList(u32) = .empty,
    /// Child var nodes, sorted by `(inst, var)`.
    child_vars: std.ArrayList(ChildVar) = .empty,
    /// Programs the graph compiled itself: overrides and substituted vars.
    progs: values.Progs = .{},

    /// Frees every column.
    pub fn deinit(g: *Graph, gpa: Allocator) void {
        assert(g.owner.items.len == g.slot.items.len);
        inline for (@typeInfo(Graph).@"struct".field_names) |f| {
            const T = @TypeOf(@field(g, f));
            if (T != u32 and T != usize) @field(g, f).deinit(gpa);
        }
        g.* = undefined;
    }

    /// Returns the node count.
    pub fn len(g: *const Graph) u32 {
        assert(g.slot.items.len == g.owner.items.len);
        return @intCast(g.owner.items.len);
    }

    /// Builds the graph of `d`. `own` indexes `env.ifaces`; `inst_iface[i]` is instance row
    /// `i`'s interface or `NONE`; `subst` replaces own var expressions by name (later wins),
    /// adding vars that do not exist. Values start as `upstream`. O(nodes + edges).
    pub fn build(
        env: Env,
        d: *const doc.Document,
        own: u32,
        inst_iface: []const u32,
        subst: []const Subst,
    ) Allocator.Error!Graph {
        const gpa = env.gpa;
        assert(inst_iface.len == d.instances.len);
        assert(own < env.ifaces.len);
        const me = &env.ifaces[own];
        var g: Graph = .{ .own = own, .params = @intCast(me.param_name.items.len) };
        errdefer g.deinit(gpa);
        try g.var_name.appendSlice(gpa, me.var_name.items);
        try g.inst_iface.appendSlice(gpa, inst_iface);
        try g.ownNodes(env, d, me, subst);
        try g.instBlocks(env, d, me);
        try g.resolveDeps(env);
        try g.finish(env);
        assert(g.inst_first.items.len == d.instances.len);
        assert(g.vals.items.len == g.len());
        return g;
    }

    /// The param or var name node `n` is the value of.
    pub fn nodeParam(g: *const Graph, n: u32, ifaces: []const Iface) Name {
        assert(n < g.len());
        assert(g.owner.items.len == g.slot.items.len);
        const owner = g.owner.items[n];
        const slot = g.slot.items[n];
        const f = if (owner == NONE) &ifaces[g.own] else &ifaces[g.inst_iface.items[owner]];
        if (slot & VAR == 0) return f.param_name.items[slot];
        if (owner == NONE) return g.var_name.items[slot & ~VAR];
        return f.var_name.items[slot & ~VAR];
    }

    /// The node of child var `v` of instance row `i`, if the graph made one.
    pub fn childVar(g: *const Graph, i: u32, v: u32) ?u32 {
        const at = childAt(g.child_vars.items, i, v);
        if (at >= g.child_vars.items.len) return null;
        const e = g.child_vars.items[at];
        if (e.inst != i or e.var_ != v) return null;
        assert(e.node < g.len());
        assert(g.owner.items[e.node] == i);
        return e.node;
    }

    /// Returns the nodes node `n` depends on, in its program's identifier order.
    pub fn nodeDeps(g: *const Graph, n: u32) []const u32 {
        assert(n < g.dep_end.items.len);
        const s = g.dep_start.items[n];
        const e = g.dep_end.items[n];
        assert(s <= e);
        assert(e <= g.deps.items.len);
        return g.deps.items[s..e];
    }

    /// Whether node `n` is on a dependency cycle; its index in `cyclic`.
    pub fn cyclicAt(g: *const Graph, n: u32) ?usize {
        assert(n < g.len());
        const items = g.cyclic.items;
        return std.sort.binarySearch(CyclicNode, items, n, orderCyclic);
    }

    /// Replaces node `n`'s dependencies by `new` when every one precedes `n` in the order;
    /// returns false, changing nothing, when one does not, when `n` is cyclic, or when the
    /// appended lists outgrew the build (the caller rebuilds).
    // tidy: allow-fn(allocation-in-loop) a dependent run moves to the end only when it is not there
    // already: the growth depends on the edit history
    pub fn setDeps(g: *Graph, gpa: Allocator, n: u32, new: []const u32) Allocator.Error!bool {
        assert(n < g.len());
        const r = g.rank.items[n];
        for (new) |dd| if (g.rank.items[dd] >= r) return false;
        if (g.cyclicAt(n) != null) return false;
        if (g.deps.items.len + g.rdeps.items.len > 4 * g.edges + (1 << 16)) return false;
        const start = g.dep_start.items[n];
        const end = g.dep_end.items[n];
        const old = try gpa.dupe(u32, g.deps.items[start..end]);
        defer gpa.free(old);
        if (new.len <= old.len) {
            @memcpy(g.deps.items[start..][0..new.len], new);
            g.dep_end.items[n] = start + @as(u32, @intCast(new.len));
        } else {
            g.dep_start.items[n] = @intCast(g.deps.items.len);
            try g.deps.appendSlice(gpa, new);
            g.dep_end.items[n] = @intCast(g.deps.items.len);
        }
        for (new) |dd| {
            if (std.mem.indexOfScalar(u32, old, dd) != null) continue;
            const a = g.rdep_start.items[dd];
            const b = g.rdep_end.items[dd];
            if (b != g.rdeps.items.len) {
                g.rdep_start.items[dd] = @intCast(g.rdeps.items.len);
                try g.rdeps.ensureUnusedCapacity(gpa, b - a + 1);
                g.rdeps.appendSliceAssumeCapacity(g.rdeps.items[a..b]);
            }
            try g.rdeps.append(gpa, n);
            g.rdep_end.items[dd] = @intCast(g.rdeps.items.len);
        }
        assert(std.mem.eql(u32, g.nodeDeps(n), new));
        return true;
    }

    /// Returns the node of param `k` of instance row `i`, if the instance resolved.
    pub fn instParam(g: *const Graph, i: usize, k: usize) ?u32 {
        if (i >= g.inst_first.items.len) return null;
        const first = g.inst_first.items[i];
        if (first == NONE) return null;
        const node = first + @as(u32, @intCast(k));
        assert(node < g.len());
        assert(g.owner.items[node] == i);
        return node;
    }

    /// Returns the program table holding node `n`'s program.
    pub fn progsOf(g: *const Graph, n: u32, ifaces: []const Iface) *const values.Progs {
        assert(n < g.len());
        const t = g.table.items[n];
        return if (t == OWN) &g.progs else &ifaces[t].progs;
    }

    /// Returns the compiled program of node `n`.
    pub fn code(g: *const Graph, n: u32, ifaces: []const Iface) *const values.Code {
        assert(n < g.prog.items.len);
        const p = g.progsOf(n, ifaces);
        assert(g.prog.items[n] < p.len());
        return &p.code.items[g.prog.items[n]];
    }

    fn push(g: *Graph, gpa: Allocator, row: Row) Allocator.Error!void {
        assert(g.owner.items.len + 1 < NONE - 1);
        assert(row.table != NONE);
        try g.owner.append(gpa, row.owner);
        try g.slot.append(gpa, row.slot);
        try g.table.append(gpa, row.table);
        try g.prog.append(gpa, row.prog);
        try g.src.append(gpa, row.src);
        assert(g.src.items.len == g.owner.items.len);
    }

    fn scope(g: *const Graph, env: Env, me: *const Iface) iface_mod.OwnScope {
        assert(me.param_name.items.len == g.params);
        assert(g.var_name.items.len >= me.var_name.items.len);
        return .{ .names = env.names, .params = me.param_name.items, .vars = g.var_name.items };
    }

    fn ownNodes(
        g: *Graph,
        env: Env,
        d: *const doc.Document,
        me: *const Iface,
        subst: []const Subst,
    ) Allocator.Error!void {
        const gpa = env.gpa;
        assert(g.len() == 0);
        var var_subst: std.ArrayList(?[]const u8) = .empty;
        defer var_subst.deinit(gpa);
        // Each substitution adds at most one var.
        try var_subst.ensureTotalCapacity(gpa, me.var_name.items.len + subst.len);
        try g.var_name.ensureUnusedCapacity(gpa, subst.len);
        var_subst.appendNTimesAssumeCapacity(null, me.var_name.items.len);
        for (subst) |s| {
            if (std.mem.indexOfScalar(Name, g.var_name.items, s.name)) |v| {
                var_subst.items[v] = s.text;
            } else {
                g.var_name.appendAssumeCapacity(s.name);
                var_subst.appendAssumeCapacity(s.text);
            }
        }
        assert(var_subst.items.len == g.var_name.items.len);
        g.vars = @intCast(g.var_name.items.len);
        var srcs = try ownSources(gpa, d);
        defer srcs.deinit(gpa);
        for (0..g.params) |k| {
            const src = if (k < srcs.params.items.len) srcs.params.items[k] else .none;
            const prog = me.param_prog.items[k];
            try g.push(gpa, .{ .slot = @intCast(k), .table = g.own, .prog = prog, .src = src });
        }
        const sc = g.scope(env, me);
        for (0..g.vars) |v| {
            const slot = VAR | @as(u32, @intCast(v));
            if (var_subst.items[v]) |text| {
                const p = try g.progs.push(gpa, env.ev, env.names, .{ .text = text }, sc);
                try g.push(gpa, .{ .slot = slot, .table = OWN, .prog = p });
            } else {
                const src = if (v < srcs.vars.items.len) srcs.vars.items[v] else .none;
                const prog = me.var_prog.items[v];
                try g.push(gpa, .{ .slot = slot, .table = g.own, .prog = prog, .src = src });
            }
        }
        assert(g.len() == g.params + g.vars);
    }

    // tidy: allow-fn(allocation-in-loop) one dedupe entry per distinct override text: the count
    // depends on the instances' override lines
    fn instBlocks(
        g: *Graph,
        env: Env,
        d: *const doc.Document,
        me: *const Iface,
    ) Allocator.Error!void {
        const gpa = env.gpa;
        assert(g.inst_first.items.len == 0);
        assert(g.inst_iface.items.len == d.instances.len);
        var dedupe: std.AutoHashMapUnmanaged(u64, u32) = .empty;
        defer dedupe.deinit(gpa);
        var rows: std.ArrayList(overrides.OverrideRow) = .empty;
        defer rows.deinit(gpa);
        try g.inst_first.ensureTotalCapacity(gpa, g.inst_iface.items.len);
        for (g.inst_iface.items, 0..) |t, i| {
            if (t == NONE) {
                g.inst_first.appendAssumeCapacity(NONE);
                continue;
            }
            const c = &env.ifaces[t];
            g.inst_first.appendAssumeCapacity(g.len());
            try overrides.overridesOf(gpa, d, i, &rows);
            const owner: u32 = @intCast(i);
            for (0..c.param_name.items.len) |k| {
                const slot: u32 = @intCast(k);
                const ovr = if (c.param_computed.items[k]) null else overrides.overrideIn(
                    rows.items,
                    env.names.get(c.param_name.items[k]),
                );
                const sym = ovr orelse {
                    const prog = c.param_prog.items[k];
                    try g.push(gpa, .{ .owner = owner, .slot = slot, .table = t, .prog = prog });
                    continue;
                };
                const syntax = c.param_kind.items[k].syntax();
                const key = (@as(u64, @backingInt(sym)) << 1) | @intFromBool(syntax == .template);
                const e = try dedupe.getOrPut(gpa, key);
                if (!e.found_existing) {
                    e.value_ptr.* = try g.progs.push(
                        gpa,
                        env.ev,
                        env.names,
                        .{ .text = d.strings.get(sym), .syntax = syntax },
                        g.scope(env, me),
                    );
                }
                const prog = e.value_ptr.*;
                try g.push(gpa, .{
                    .owner = owner,
                    .slot = slot,
                    .table = OWN,
                    .prog = prog,
                    .src = sym,
                });
            }
        }
        assert(g.inst_first.items.len == g.inst_iface.items.len);
    }

    // tidy: allow-fn(allocation-in-loop) child var nodes append while the loop runs, so the node
    // and edge counts are unknown up front; `refs` is cleared and reused
    fn resolveDeps(g: *Graph, env: Env) Allocator.Error!void {
        const gpa = env.gpa;
        assert(g.dep_start.items.len == 0);
        try g.dep_start.append(gpa, 0);
        var refs: std.ArrayList(Ref) = .empty;
        defer refs.deinit(gpa);
        var n: u32 = 0;
        while (n < g.len()) : (n += 1) { // child var nodes append: ends at the final count
            const owner = g.owner.items[n];
            const table = g.table.items[n];
            const child_scope = owner != NONE and table != OWN;
            const progs = if (table == OWN) &g.progs else &env.ifaces[table].progs;
            refs.clearRetainingCapacity();
            try refs.appendSlice(gpa, progs.refsOf(g.prog.items[n]));
            for (refs.items) |r| {
                const dd = if (child_scope) try g.childRef(
                    env,
                    owner,
                    table,
                    r,
                ) else ownNode(g.params, r);
                try g.deps.append(gpa, dd);
            }
            if (child_scope and g.slot.items[n] & VAR == 0) {
                const c = &env.ifaces[table];
                for (c.param_bound.items[g.slot.items[n]]) |b| {
                    if (b == NONE) continue;
                    for (c.progs.refsOf(b)) |r| {
                        if (r & VAR != 0) _ = try g.childRef(env, owner, table, r);
                    }
                }
            }
            try g.dep_start.append(gpa, @intCast(g.deps.items.len));
        }
        assert(g.dep_start.items.len == g.len() + 1);
    }

    fn childRef(g: *Graph, env: Env, owner: u32, table: u32, r: Ref) Allocator.Error!u32 {
        assert(r != NONE);
        assert(g.inst_first.items[owner] != NONE);
        if (r & VAR == 0) return g.inst_first.items[owner] + r;
        const v = r & ~VAR;
        const at = childAt(g.child_vars.items, owner, v);
        if (at < g.child_vars.items.len) {
            const e = g.child_vars.items[at];
            if (e.inst == owner and e.var_ == v) return e.node;
        }
        const node = g.len();
        assert(v < env.ifaces[table].var_prog.items.len);
        const prog = env.ifaces[table].var_prog.items[v];
        try g.push(env.gpa, .{ .owner = owner, .slot = VAR | v, .table = table, .prog = prog });
        try g.child_vars.insert(env.gpa, at, .{ .inst = owner, .var_ = v, .node = node });
        return node;
    }

    fn finish(g: *Graph, env: Env) Allocator.Error!void {
        const gpa = env.gpa;
        const n = g.len();
        assert(g.dep_start.items.len == n + 1);
        assert(g.dep_end.items.len == 0);
        try g.dep_end.appendSlice(gpa, g.dep_start.items[1..]);
        var cycle: std.ArrayList(u32) = .empty;
        defer cycle.deinit(gpa);
        const deps: expr.Deps = .{ .offsets = g.dep_start.items, .targets = g.deps.items };
        if (!try expr.topoOrder(gpa, deps, &g.order, &cycle)) {
            try g.cycles(env, deps);
            try g.cut(gpa);
        }
        const kept: expr.Deps = .{ .offsets = g.dep_start.items, .targets = g.deps.items };
        try expr.reverse(gpa, kept, &g.rdep_start, &g.rdeps);
        try g.rdep_end.appendSlice(gpa, g.rdep_start.items[1..]);
        g.edges = g.deps.items.len;
        try g.rank.resize(gpa, n);
        for (g.order.items, 0..) |node, r| g.rank.items[node] = @intCast(r);
        try g.vals.appendNTimes(gpa, .upstream, n);
        try g.unverified.appendNTimes(gpa, false, n);
        assert(g.order.items.len == n);
        assert(g.rdep_end.items.len == n);
    }

    /// Every node of each reported cycle gets that cycle's `X005` (a node on several cycles
    /// keeps the first).
    fn cycles(g: *Graph, env: Env, deps: expr.Deps) Allocator.Error!void {
        const gpa = env.gpa;
        var cs: expr.Cycles = .{};
        defer cs.deinit(gpa);
        try expr.topoOrderAll(gpa, deps, &g.order, &cs);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var total: usize = 0;
        for (0..cs.count()) |k| total += cs.get(k).len;
        assert(total > 0);
        try g.cyclic.ensureUnusedCapacity(gpa, total);
        for (0..cs.count()) |k| {
            var d = expr.Diag.init(arena.allocator());
            const ctx: NameCtx = .{ .g = g, .env = env };
            const e = expr.cycleDiag(cs.get(k), ctx, &d);
            if (e == error.OutOfMemory) return error.OutOfMemory;
            const xe: values.XErr = .{
                .code = d.code,
                .span = d.span,
                .msg = try env.names.intern(gpa, d.msg),
            };
            for (cs.get(k)) |node| g.cyclic.appendAssumeCapacity(.{ .node = node, .err = xe });
        }
        std.mem.sort(CyclicNode, g.cyclic.items, {}, lessCyclic);
        var kept: usize = 0;
        for (g.cyclic.items) |c| {
            if (kept > 0 and g.cyclic.items[kept - 1].node == c.node) continue;
            g.cyclic.items[kept] = c;
            kept += 1;
        }
        g.cyclic.shrinkRetainingCapacity(kept);
        assert(kept > 0);
    }

    /// Drops the edges of the cyclic nodes (rebuilds the CSR).
    fn cut(g: *Graph, gpa: Allocator) Allocator.Error!void {
        assert(g.cyclic.items.len > 0);
        var start: std.ArrayList(u32) = .empty;
        errdefer start.deinit(gpa);
        var deps: std.ArrayList(u32) = .empty;
        errdefer deps.deinit(gpa);
        try start.ensureTotalCapacity(gpa, g.len() + 1);
        try deps.ensureTotalCapacity(gpa, g.deps.items.len); // cutting only drops edges
        start.appendAssumeCapacity(0);
        for (0..g.len()) |node| {
            const n: u32 = @intCast(node);
            if (g.cyclicAt(n) == null) deps.appendSliceAssumeCapacity(g.nodeDeps(n));
            start.appendAssumeCapacity(@intCast(deps.items.len));
        }
        assert(deps.items.len <= g.deps.items.len);
        g.dep_start.deinit(gpa);
        g.deps.deinit(gpa);
        g.dep_start = start;
        g.deps = deps;
        g.dep_end.clearRetainingCapacity();
        try g.dep_end.appendSlice(gpa, g.dep_start.items[1..]);
        assert(g.dep_end.items.len == g.len());
    }
};

const NameCtx = struct {
    g: *const Graph,
    env: Env,
    pub fn name(c: NameCtx, n: u32) []const u8 {
        assert(n < c.g.len());
        return c.env.names.get(c.g.nodeParam(n, c.env.ifaces));
    }
};

fn lessCyclic(_: void, a: CyclicNode, b: CyclicNode) bool {
    return a.node < b.node;
}

fn orderCyclic(n: u32, c: CyclicNode) std.math.Order {
    return std.math.order(n, c.node);
}

/// Where `(i, v)` is or belongs in `child_vars` (sorted by (inst, var)).
fn childAt(items: []const ChildVar, i: u32, v: u32) usize {
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const e = items[mid];
        if (e.inst < i or (e.inst == i and e.var_ < v)) lo = mid + 1 else hi = mid;
    }
    assert(lo <= items.len);
    assert(lo == items.len or items[lo].inst >= i);
    return lo;
}

/// The own-scope node of ref `r` (params first, then vars).
pub fn ownNode(params: u32, r: Ref) u32 {
    assert(r != NONE);
    return if (r & VAR == 0) r else params + (r & ~VAR);
}

const Sources = struct {
    params: std.ArrayList(Sym) = .empty,
    vars: std.ArrayList(Sym) = .empty,
    fn deinit(s: *Sources, gpa: Allocator) void {
        s.params.deinit(gpa);
        s.vars.deinit(gpa);
    }
};

/// Doc symbols of the own params' expressions (computed, else default) and own vars'.
fn ownSources(gpa: Allocator, d: *const doc.Document) Allocator.Error!Sources {
    var out: Sources = .{};
    errdefer out.deinit(gpa);
    const params = d.params.slice();
    const blocks = d.doc_blocks.slice();
    try out.params.ensureTotalCapacity(gpa, params.len);
    try out.vars.ensureTotalCapacity(gpa, blocks.len); // at most one var per block
    for (0..params.len) |r| {
        const computed = d.pool.findAttr(&d.strings, params.items(.attrs)[r], "computed");
        const sym = if (computed) |v| (if (v.len > 0) v[0] else params.items(
            .fields,
        )[r][1]) else params.items(.fields)[r][1];
        out.params.appendAssumeCapacity(sym);
    }
    for (0..blocks.len) |r| {
        if (blocks.items(.kind)[r] != .@"var") continue;
        out.vars.appendAssumeCapacity(blocks.items(.fields)[r][1]);
    }
    assert(out.params.items.len == params.len);
    assert(out.vars.items.len <= blocks.len);
    return out;
}
