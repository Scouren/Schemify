//! Dependency-graph algorithms over caller-owned CSR tables: elab owns the graph, these are the
//! transforms it runs. Edges are "depends on". Results depend only on node and edge order, never on
//! hashing. All loops are iterative (explicit paths and queues). Invalid CSR input is a programmer
//! error (asserted).

const std = @import("std");
const assert = std.debug.assert;
const expr = @import("expr.zig");

const Allocator = std.mem.Allocator;

/// Adjacency in compressed sparse rows: node i depends on `targets[offsets[i]..offsets[i+1]]`.
pub const Deps = struct {
    offsets: []const u32,
    targets: []const u32,

    /// Node count.
    pub fn len(g: Deps) usize {
        assert(g.offsets.len > 0);
        return g.offsets.len - 1;
    }

    /// The nodes node `i` depends on.
    pub fn edges(g: Deps, i: u32) []const u32 {
        assert(i < g.len());
        assert(g.offsets[i] <= g.offsets[i + 1]);
        return g.targets[g.offsets[i]..g.offsets[i + 1]];
    }

    fn check(g: Deps) void {
        assert(g.offsets.len > 0);
        assert(g.offsets[0] == 0);
        for (g.offsets[1..], g.offsets[0 .. g.offsets.len - 1]) |b, a| assert(a <= b);
        assert(g.offsets[g.offsets.len - 1] == g.targets.len);
        const n = g.len();
        for (g.targets) |t| assert(t < n);
    }
};

const none = std.math.maxInt(u32);

const PathEntry = struct { node: u32, next_edge: u32 };

/// Writes a topological order into `order` (cleared): every node after the nodes it depends
/// on, lower indices first among independents. O(nodes + edges). On a cycle returns it (in
/// dependency order, `cycle` cleared first) and `order` is partial.
pub fn topoOrder(
    gpa: Allocator,
    g: Deps,
    order: *std.ArrayList(u32),
    cycle: *std.ArrayList(u32),
) !bool {
    g.check();
    const n = g.len();
    order.clearRetainingCapacity();
    cycle.clearRetainingCapacity();
    const state = try gpa.alloc(u8, n);
    defer gpa.free(state);
    @memset(state, 0);
    var path: std.ArrayList(PathEntry) = .empty;
    defer path.deinit(gpa);
    try order.ensureTotalCapacity(gpa, n);
    try path.ensureTotalCapacity(gpa, n);
    for (0..n) |r| {
        const root: u32 = @intCast(r);
        if (state[root] != 0) continue;
        state[root] = 1;
        path.appendAssumeCapacity(.{ .node = root, .next_edge = g.offsets[root] });
        while (path.items.len > 0) {
            const top = &path.items[path.items.len - 1];
            const v = top.node;
            if (top.next_edge == g.offsets[v + 1]) {
                state[v] = 2;
                order.appendAssumeCapacity(v);
                _ = path.pop();
                continue;
            }
            const w = g.targets[top.next_edge];
            top.next_edge += 1;
            if (state[w] == 0) {
                state[w] = 1;
                assert(path.items.len < n);
                path.appendAssumeCapacity(.{ .node = w, .next_edge = g.offsets[w] });
            } else if (state[w] == 1) {
                const at = for (path.items, 0..) |e, k| {
                    if (e.node == w) break k;
                } else unreachable; // state 1 is on the path
                // tidy: allow(allocation-in-loop) once: the cycle is returned right after
                try cycle.ensureTotalCapacity(gpa, path.items.len - at);
                for (path.items[at..]) |e| cycle.appendAssumeCapacity(e.node);
                return false;
            }
            assert(path.items.len <= n);
        }
    }
    assert(order.items.len == n);
    return true;
}

/// Cycles of `topoOrderAll`: node lists back to back (`ends[k]` is one past cycle k).
pub const Cycles = struct {
    nodes: std.ArrayList(u32) = .empty,
    ends: std.ArrayList(u32) = .empty,

    /// Cycle `k`: `[0]` depends on `[1]`, …, the last on `[0]`.
    pub fn get(c: *const Cycles, k: usize) []const u32 {
        const start = if (k == 0) 0 else c.ends.items[k - 1];
        assert(start < c.ends.items[k]);
        return c.nodes.items[start..c.ends.items[k]];
    }

    /// Number of cycles.
    pub fn count(c: *const Cycles) usize {
        assert(c.nodes.items.len >= c.ends.items.len);
        return c.ends.items.len;
    }

    /// Frees both lists.
    pub fn deinit(c: *Cycles, gpa: Allocator) void {
        c.nodes.deinit(gpa);
        c.ends.deinit(gpa);
        c.* = undefined;
    }
};

const Tarjan = struct {
    index: []u32,
    low: []u32,
    on_stack: []bool,
    stack: std.ArrayList(u32) = .empty,
    path: std.ArrayList(PathEntry) = .empty,
    next: u32 = 0,

    fn visit(t: *Tarjan, g: Deps, v: u32) void {
        assert(t.index[v] == none);
        t.index[v] = t.next;
        t.low[v] = t.next;
        t.next += 1;
        t.stack.appendAssumeCapacity(v);
        t.on_stack[v] = true;
        t.path.appendAssumeCapacity(.{ .node = v, .next_edge = g.offsets[v] });
        assert(t.path.items.len <= t.index.len);
    }
};

/// Every node into `order` (strongly connected components, dependencies first, each
/// component's nodes together; equals `topoOrder` on an acyclic graph) and every cycle into
/// `cycles`: per cyclic component, the shortest cycle through its lowest uncovered node,
/// until each of its nodes is on a reported cycle. Both cleared first.
pub fn topoOrderAll(gpa: Allocator, g: Deps, order: *std.ArrayList(u32), cycles: *Cycles) !void {
    g.check();
    const n = g.len();
    order.clearRetainingCapacity();
    cycles.nodes.clearRetainingCapacity();
    cycles.ends.clearRetainingCapacity();
    const ints = try gpa.alloc(u32, 2 * n);
    defer gpa.free(ints);
    const on = try gpa.alloc(bool, n);
    defer gpa.free(on);
    @memset(ints[0..n], none);
    @memset(on, false);
    var t: Tarjan = .{ .index = ints[0..n], .low = ints[n..], .on_stack = on };
    defer t.stack.deinit(gpa);
    defer t.path.deinit(gpa);
    try t.stack.ensureTotalCapacity(gpa, n);
    try t.path.ensureTotalCapacity(gpa, n);
    try order.ensureTotalCapacity(gpa, n);
    var cover = try Cover.init(gpa, n);
    defer cover.deinit(gpa);
    for (0..n) |r| {
        if (t.index[r] != none) continue;
        t.visit(g, @intCast(r));
        while (t.path.items.len > 0) {
            const top = &t.path.items[t.path.items.len - 1];
            const v = top.node;
            if (top.next_edge < g.offsets[v + 1]) {
                const w = g.targets[top.next_edge];
                top.next_edge += 1;
                if (t.index[w] == none) {
                    t.visit(g, w);
                } else if (t.on_stack[w]) {
                    t.low[v] = @min(t.low[v], t.index[w]);
                }
                continue;
            }
            _ = t.path.pop();
            if (t.path.items.len > 0) {
                const u = t.path.items[t.path.items.len - 1].node;
                t.low[u] = @min(t.low[u], t.low[v]);
            }
            if (t.low[v] == t.index[v]) try popComponent(
                gpa,
                g,
                &t,
                v,
                &cover,
                .{ .order = order, .cycles = cycles },
            );
        }
    }
    assert(order.items.len == n);
    assert(t.stack.items.len == 0);
    assert(t.path.items.len == 0);
}

/// Where `topoOrderAll` writes: the order and the cycles.
const Sinks = struct { order: *std.ArrayList(u32), cycles: *Cycles };

fn popComponent(gpa: Allocator, g: Deps, t: *Tarjan, v: u32, cover: *Cover, out: Sinks) !void {
    assert(t.on_stack[v]);
    const start = out.order.items.len;
    while (true) { // bounded: the component root v is on the stack
        const w = t.stack.pop().?;
        t.on_stack[w] = false;
        out.order.appendAssumeCapacity(w);
        if (w == v) break;
    }
    const comp = out.order.items[start..];
    assert(comp.len > 0);
    const self_loop = std.mem.indexOfScalar(u32, g.edges(v), v) != null;
    if (comp.len > 1 or self_loop) try cover.component(gpa, g, comp, out.cycles);
}

/// Scratch for covering a cyclic component with shortest cycles; reset after each use.
const Cover = struct {
    in_component: []bool,
    covered: []bool,
    parent: []u32,
    queue: std.ArrayList(u32) = .empty,
    members: std.ArrayList(u32) = .empty,

    fn init(gpa: Allocator, n: usize) !Cover {
        assert(n < none);
        const flags = try gpa.alloc(bool, 2 * n);
        errdefer gpa.free(flags);
        @memset(flags, false);
        const parent = try gpa.alloc(u32, n);
        errdefer gpa.free(parent);
        @memset(parent, none);
        var queue: std.ArrayList(u32) = .empty;
        try queue.ensureTotalCapacity(gpa, n);
        assert(queue.capacity >= n);
        return .{
            .in_component = flags[0..n],
            .covered = flags[n..],
            .parent = parent,
            .queue = queue,
        };
    }

    fn deinit(c: *Cover, gpa: Allocator) void {
        gpa.free(c.in_component.ptr[0 .. 2 * c.in_component.len]);
        assert(c.parent.len == c.in_component.len);
        gpa.free(c.parent);
        c.queue.deinit(gpa);
        c.members.deinit(gpa);
    }

    // tidy: allow-fn(allocation-in-loop) one end per cycle found; the count is not known first
    fn component(c: *Cover, gpa: Allocator, g: Deps, comp: []const u32, cycles: *Cycles) !void {
        assert(comp.len > 0);
        c.members.clearRetainingCapacity();
        try c.members.appendSlice(gpa, comp);
        std.mem.sortUnstable(u32, c.members.items, {}, std.sort.asc(u32));
        for (c.members.items) |v| c.in_component[v] = true;
        for (c.members.items) |v| {
            if (c.covered[v]) continue;
            const start = cycles.nodes.items.len;
            try c.shortestCycle(gpa, g, v, &cycles.nodes);
            for (cycles.nodes.items[start..]) |u| {
                assert(c.in_component[u]);
                c.covered[u] = true;
            }
            try cycles.ends.append(gpa, @intCast(cycles.nodes.items.len));
        }
        for (c.members.items) |v| {
            assert(c.covered[v]);
            c.in_component[v] = false;
        }
    }

    /// Appends the shortest cycle through `v` inside the marked component, starting at v.
    fn shortestCycle(c: *Cover, gpa: Allocator, g: Deps, v: u32, out: *std.ArrayList(u32)) !void {
        assert(c.in_component[v]);
        c.queue.clearRetainingCapacity();
        c.queue.appendAssumeCapacity(v);
        var head: usize = 0;
        var last: u32 = none;
        search: while (head < c.queue.items.len) {
            const u = c.queue.items[head];
            head += 1;
            for (g.edges(u)) |w| {
                if (w == v) {
                    last = u;
                    break :search;
                }
                if (c.in_component[w] and c.parent[w] == none) {
                    c.parent[w] = u;
                    c.queue.appendAssumeCapacity(w);
                }
            }
        }
        assert(last != none);
        const start = out.items.len;
        try out.ensureUnusedCapacity(gpa, c.queue.items.len + 1);
        out.appendAssumeCapacity(last);
        while (out.items[out.items.len - 1] != v) {
            const p = c.parent[out.items[out.items.len - 1]];
            assert(p != none);
            assert(out.items.len - start <= c.queue.items.len);
            out.appendAssumeCapacity(p);
        }
        std.mem.reverse(u32, out.items[start..]);
        for (c.queue.items) |u| c.parent[u] = none;
        assert(out.items[start] == v);
    }
};

/// The reverse table (dependents) into `offsets`/`targets` (cleared); each node's
/// dependents in increasing index order (counting sort).
pub fn reverse(
    gpa: Allocator,
    g: Deps,
    offsets: *std.ArrayList(u32),
    targets: *std.ArrayList(u32),
) !void {
    g.check();
    const n = g.len();
    try offsets.resize(gpa, n + 1);
    @memset(offsets.items, 0);
    for (g.targets) |t| offsets.items[t + 1] += 1;
    for (0..n) |i| offsets.items[i + 1] += offsets.items[i];
    try targets.resize(gpa, g.targets.len);
    const fill = try gpa.dupe(u32, offsets.items[0..n]);
    defer gpa.free(fill);
    for (0..n) |i| for (g.edges(@intCast(i))) |t| {
        targets.items[fill[t]] = @intCast(i);
        fill[t] += 1;
    };
    assert(offsets.items[n] == targets.items.len);
    assert(std.mem.eql(u32, fill, offsets.items[1..]));
}

/// X005 `dependency cycle: a -> b -> a` (span 0..0); `ctx.name(node) []const u8`.
pub fn cycleDiag(cycle: []const u32, ctx: anytype, d: *expr.Diag) expr.Error {
    assert(cycle.len > 0);
    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(d.arena);
    for (cycle) |k| try msg.print(d.arena, "{s} -> ", .{ctx.name(k)});
    try msg.appendSlice(d.arena, ctx.name(cycle[0]));
    assert(msg.items.len > 0);
    return d.fail(.X005, .{}, "dependency cycle: {s}", .{msg.items});
}
