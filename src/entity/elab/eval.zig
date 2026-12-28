//! A built `Graph` and its programs in, node values out: full evaluation in topological order,
//! own-scope-only evaluation (a cell's defaults), incremental re-evaluation over the affected set
//! after an edit, and one bound of one instance param for gating.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const expr = @import("../expr/expr.zig");
const graph_mod = @import("graph.zig");
const iface_mod = @import("iface.zig");
const values = @import("values.zig");
const Graph = graph_mod.Graph;
const Env = graph_mod.Env;
const Val = values.Val;
const VAR = values.VAR;
const NONE = values.NONE;

/// Reusable evaluation memory of one owner (the affected walk's marks and buffers).
pub const Work = struct {
    affected: std.ArrayList(u32) = .empty,
    /// Epoch marks of the affected walk, one per node.
    seen: std.ArrayList(u32) = .empty,
    epoch: u32 = 0,
    inputs: std.ArrayList(expr.Value) = .empty,

    /// Frees the buffers.
    pub fn deinit(w: *Work, gpa: Allocator) void {
        assert(w.affected.items.len <= w.seen.items.len or w.seen.items.len == 0);
        w.affected.deinit(gpa);
        w.seen.deinit(gpa);
        w.inputs.deinit(gpa);
        w.* = undefined;
    }
};

/// One bound of one instance param: what `bound` evaluates.
const BoundOf = struct { inst: usize, param: usize, which: usize };

/// Value columns being written (`Graph.vals`/`unverified` or an elaboration's own).
pub const Out = struct { vals: *std.ArrayList(Val), unv: *std.ArrayList(bool) };

/// Evaluates every node into `out` in topological order. With `fixed`, own params take
/// those values (an elaboration context) instead of their defaults.
pub fn evalAll(
    g: *const Graph,
    env: Env,
    w: *Work,
    fixed: ?[]const Val,
    out: Out,
) Allocator.Error!void {
    const n = g.len();
    assert(g.order.items.len == n);
    try reset(env.gpa, out, n);
    if (fixed) |f| {
        assert(f.len == g.params);
        @memcpy(out.vals.items[0..f.len], f);
    }
    for (g.order.items) |node| {
        if (fixed != null and node < g.params) continue;
        try evalNode(g, env, w, node, out.vals.items, out.unv.items);
    }
    assert(out.vals.items.len == n);
}

/// Evaluates only the own params and vars (they never read instance nodes); instance
/// nodes are left `upstream`.
pub fn evalOwn(g: *const Graph, env: Env, w: *Work, out: Out) Allocator.Error!void {
    assert(g.order.items.len == g.len());
    try reset(env.gpa, out, g.len());
    for (g.order.items) |node| {
        if (g.owner.items[node] != NONE) continue;
        try evalNode(g, env, w, node, out.vals.items, out.unv.items);
    }
    assert(out.unv.items.len == g.len());
}

fn reset(gpa: Allocator, out: Out, n: usize) Allocator.Error!void {
    out.vals.clearRetainingCapacity();
    try out.vals.appendNTimes(gpa, .upstream, n);
    out.unv.clearRetainingCapacity();
    try out.unv.appendNTimes(gpa, false, n);
    assert(out.vals.items.len == n);
    assert(out.unv.items.len == n);
}

/// Re-evaluates the `dirty` nodes and everything depending on them, in order, appending
/// to `changed` each node whose value or `unverified` flag differs from before. Returns
/// the number of nodes evaluated. O(affected + their edges).
pub fn recompute(
    g: *Graph,
    env: Env,
    w: *Work,
    dirty: []const u32,
    changed: *std.ArrayList(u32),
) Allocator.Error!usize {
    assert(g.vals.items.len == g.len());
    assert(g.unverified.items.len == g.len());
    try affected(g, env.gpa, w, dirty);
    const before = changed.items.len;
    for (w.affected.items) |node| {
        const was = g.vals.items[node];
        const was_unv = g.unverified.items[node];
        g.vals.items[node] = .upstream;
        try evalNode(g, env, w, node, g.vals.items, g.unverified.items);
        if (!g.vals.items[node].eql(was) or g.unverified.items[node] != was_unv) {
            try changed.append(env.gpa, node);
        }
    }
    assert(changed.items.len - before <= w.affected.items.len);
    return w.affected.items.len;
}

/// Evaluates bound `at.which` of param `at.param` for instance row `at.inst` in its child
/// scope; null when absent or failing.
pub fn bound(
    g: *const Graph,
    env: Env,
    w: *Work,
    at: BoundOf,
    vals: []const Val,
) Allocator.Error!?Val {
    assert(at.which < iface_mod.BOUNDS);
    assert(vals.len == g.len());
    const first = g.inst_first.items[at.inst];
    assert(first != NONE);
    const c = &env.ifaces[g.inst_iface.items[at.inst]];
    assert(at.param < c.param_name.items.len);
    const b = c.param_bound.items[at.param][at.which];
    if (b == NONE) return null;
    w.inputs.clearRetainingCapacity();
    for (c.progs.refsOf(b)) |r| {
        const d = if (r & VAR == 0) first + r else g.childVar(
            @intCast(at.inst),
            r & ~VAR,
        ) orelse return null;
        try w.inputs.append(env.gpa, vals[d].value(env.names) orelse return null);
    }
    const r = try c.progs.eval(b, w.inputs.items, env.run());
    return if (r.val.isErr()) null else r.val;
}

/// The `dirty` nodes and every node depending on them, in topological order, into
/// `w.affected`. Marks are epoch stamps, so a walk clears nothing.
fn affected(g: *const Graph, gpa: Allocator, w: *Work, dirty: []const u32) Allocator.Error!void {
    const n = g.len();
    if (w.seen.items.len != n) {
        w.seen.clearRetainingCapacity();
        try w.seen.appendNTimes(gpa, 0, n);
        w.epoch = 0;
    }
    w.epoch +%= 1;
    if (w.epoch == 0) {
        @memset(w.seen.items, 0);
        w.epoch = 1;
    }
    const seen = w.seen.items;
    w.affected.clearRetainingCapacity();
    try w.affected.ensureTotalCapacity(gpa, n); // each node enters at most once
    for (dirty) |d| {
        assert(d < n);
        if (seen[d] == w.epoch) continue;
        seen[d] = w.epoch;
        w.affected.appendAssumeCapacity(d);
    }
    var i: usize = 0;
    while (i < w.affected.items.len) : (i += 1) { // each node enters once: <= n steps
        const v = w.affected.items[i];
        for (g.rdeps.items[g.rdep_start.items[v]..g.rdep_end.items[v]]) |x| {
            if (seen[x] == w.epoch) continue;
            seen[x] = w.epoch;
            w.affected.appendAssumeCapacity(x);
        }
    }
    std.mem.sortUnstable(u32, w.affected.items, g, lessRank);
    assert(w.affected.items.len <= n);
}

fn lessRank(g: *const Graph, a: u32, b: u32) bool {
    assert(a < g.rank.items.len);
    assert(b < g.rank.items.len);
    return g.rank.items[a] < g.rank.items[b];
}

fn evalNode(
    g: *const Graph,
    env: Env,
    w: *Work,
    node: u32,
    vals: []Val,
    unv: []bool,
) Allocator.Error!void {
    assert(node < vals.len);
    assert(vals.len == unv.len);
    if (g.cyclicAt(node)) |i| {
        vals[node] = .{ .err = g.cyclic.items[i].err };
        return;
    }
    w.inputs.clearRetainingCapacity();
    var upstream = false;
    var u = false;
    for (g.nodeDeps(node)) |d| {
        if (vals[d].value(env.names)) |v| try w.inputs.append(env.gpa, v) else upstream = true;
        u = u or unv[d];
    }
    const r: values.Evaluated = if (upstream) .{
        .val = .upstream,
    } else try g.progsOf(
        node,
        env.ifaces,
    ).eval(g.prog.items[node], w.inputs.items, env.run());
    vals[node] = r.val;
    unv[node] = r.unverified or u;
}
