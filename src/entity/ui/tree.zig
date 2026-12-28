//! The pre-order node tree of `compose`: the live rows the edits left become `UiNodes` in
//! depth-first pre-order from the roots, siblings sorted by (order, declaration seq). An explicit
//! stack walks the tree (no recursion on input depth); unreachable live rows are `orphaned` health
//! rows unless an ancestor was removed (those went with it). Ancestor walks are bounded by the row
//! count, so a cycle ends.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const kinds = @import("kinds.zig");
const strings_mod = @import("strings.zig");
const tables = @import("tables.zig");

const Kind = kinds.Kind;
const Prop = kinds.Prop;
const Sym = strings_mod.Sym;
const NodeIx = tables.NodeIx;
const NO_NODE = tables.NO_NODE;
const NO_STYLE = tables.NO_STYLE;
const UiNodes = tables.UiNodes;
const UiTables = tables.UiTables;

/// A node as the edits leave it, before the tree is built.
pub const Row = struct {
    props: [Prop.COUNT]Sym,
    id: Sym,
    parent: Sym,
    order: i32,
    /// Declaration order (kept by a re-declaration): the sibling tie-break.
    seq: u32,
    kind: Kind,
    /// The contribution that declared it.
    owner: u8,
    /// False once removed.
    live: bool,
};

comptime {
    assert(@sizeOf(Row) == 60);
}

/// Sort key of a live row among its siblings: parent row (`ROOT` for a root), order, seq,
/// row. Sorting makes every sibling group contiguous and ordered.
const Edge = u128;
const ROOT: u32 = std.math.maxInt(u32);

fn edge(parent: u32, order: i32, seq: u32, row: u32) Edge {
    assert(seq == row); // a row keeps the seq it was declared at, its index
    const o: u32 = @bitCast(order ^ std.math.minInt(i32)); // signed order as unsigned
    const e = (@as(u128, parent) << 96) | (@as(u128, o) << 64) | (@as(u128, seq) << 32) | row;
    assert(edgeParent(e) == parent);
    return e;
}

fn edgeParent(e: Edge) u32 {
    return @intCast(e >> 96);
}

/// Lays the live `rows` out in pre-order into `out.nodes`, reporting orphans into
/// `out.health`. `by_id` maps ids to rows, `selector_row` style selectors to style rows.
pub fn build(
    gpa: Allocator,
    scratch: Allocator,
    rows: []const Row,
    by_id: *const std.AutoHashMapUnmanaged(Sym, u32),
    selector_row: *const std.AutoHashMapUnmanaged(Sym, u32),
    out: *UiTables,
) (Allocator.Error || error{CapacityExceeded})!void {
    assert(by_id.count() == rows.len);
    assert(out.nodes.len() == 0);
    var edges: std.ArrayList(Edge) = try .initCapacity(scratch, rows.len);
    for (rows, 0..) |row, r| {
        if (!row.live) continue;
        const parent = if (row.parent == .none) ROOT else blk: {
            const p = by_id.get(row.parent) orelse continue; // an orphan, reported below
            if (!rows[p].live) continue;
            break :blk p;
        };
        edges.appendAssumeCapacity(edge(parent, row.order, row.seq, @intCast(r)));
    }
    std.mem.sortUnstable(Edge, edges.items, {}, std.sort.asc(Edge));
    if (edges.items.len > UiNodes.CAPACITY) return error.CapacityExceeded;
    const visited = try scratch.alloc(bool, rows.len);
    @memset(visited, false);
    const in: WalkIn = .{
        .rows = rows,
        .edges = edges.items,
        .selector_row = selector_row,
        .visited = visited,
    };
    try walk(gpa, scratch, in, &out.nodes);
    for (rows, 0..) |row, r| {
        if (row.live and !visited[r] and !removedAncestor(rows, by_id, row)) {
            try out.health.push(gpa, .{
                .target = row.id,
                .kind = .orphaned,
                .by = row.owner,
                .over = row.owner,
            });
        }
    }
    assert(out.nodes.len() <= edges.items.len);
}

/// What the walk reads: the rows, their sorted edges, the style rows; it marks `visited`.
const WalkIn = struct {
    rows: []const Row,
    edges: []const Edge,
    selector_row: *const std.AutoHashMapUnmanaged(Sym, u32),
    visited: []bool,
};

/// The pre-order walk from the roots, then the subtree ends.
fn walk(gpa: Allocator, scratch: Allocator, in: WalkIn, nodes: *UiNodes) Allocator.Error!void {
    const rows = in.rows;
    const edges = in.edges;
    const visited = in.visited;
    assert(edges.len <= UiNodes.CAPACITY);
    assert(visited.len == rows.len);
    try nodes.rows.ensureTotalCapacity(gpa, edges.len);
    try nodes.index.ensureTotalCapacity(gpa, @intCast(edges.len));
    const Item = struct { row: u32, parent: NodeIx };
    // Every edge is pushed at most once: the stack never outgrows the edge count.
    var stack: std.ArrayList(Item) = try .initCapacity(scratch, edges.len);
    pushGroup(&stack, edges, ROOT, NO_NODE);
    while (stack.pop()) |item| {
        assert(nodes.rows.len < edges.len or edges.len == 0);
        const row = rows[item.row];
        const ix: NodeIx = @intCast(nodes.rows.len);
        visited[item.row] = true;
        const class = row.props[@backingInt(Prop.style)];
        var node: tables.Node = .{
            .id = row.id,
            .parent = item.parent,
            .end = ix + 1,
            .class = if (class == .none) NO_STYLE else styleRow(in.selector_row, class),
            .kind = row.kind,
            .owner = row.owner,
            .label = undefined,
            .command = undefined,
            .accel = undefined,
            .style = undefined,
            .checked = undefined,
            .value = undefined,
            .tooltip = undefined,
            .disabled = undefined,
            .input = undefined,
            .icon = undefined,
        };
        inline for (@typeInfo(Prop).@"enum".field_names, 0..) |name, p| {
            @field(node, name) = row.props[p];
        }
        nodes.rows.appendAssumeCapacity(node);
        nodes.index.putAssumeCapacityNoClobber(row.id, ix);
        pushGroup(&stack, edges, item.row, ix);
    }
    // Pre-order: every descendant follows its parent, so one reverse pass propagates ends.
    const parent = nodes.rows.items(.parent);
    const end = nodes.rows.items(.end);
    var i = nodes.rows.len;
    while (i > 0) {
        i -= 1;
        assert(parent[i] == NO_NODE or parent[i] < i);
        if (parent[i] != NO_NODE) end[parent[i]] = @max(end[parent[i]], end[i]);
    }
}

/// Pushes the children of row `parent` (sorted edges) in reverse, to pop in order.
fn pushGroup(stack: anytype, edges: []const Edge, parent: u32, ix: NodeIx) void {
    const lo = std.sort.lowerBound(Edge, edges, parent, byParent);
    const hi = std.sort.upperBound(Edge, edges, parent, byParent);
    assert(lo <= hi);
    var k = hi;
    while (k > lo) {
        k -= 1;
        stack.appendAssumeCapacity(.{ .row = @truncate(edges[k]), .parent = ix });
    }
}

fn byParent(parent: u32, e: Edge) std.math.Order {
    assert(@as(u32, @truncate(e)) != ROOT); // a row index is never the root marker
    return std.math.order(parent, edgeParent(e));
}

fn styleRow(selector_row: *const std.AutoHashMapUnmanaged(Sym, u32), class: Sym) u16 {
    assert(class != .none);
    const r = selector_row.get(class) orelse return NO_STYLE;
    assert(r < NO_STYLE);
    return @intCast(r);
}

/// True when some ancestor of `row` (by parent id) was removed. Bounded by the row count.
fn removedAncestor(
    rows: []const Row,
    by_id: *const std.AutoHashMapUnmanaged(Sym, u32),
    row: Row,
) bool {
    assert(row.live);
    assert(by_id.count() == rows.len);
    var p = row.parent;
    for (0..rows.len) |_| {
        const q = by_id.get(p) orelse return false;
        if (!rows[q].live) return true;
        p = rows[q].parent;
    }
    return false;
}
