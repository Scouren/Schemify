//! Topological orders over compiled expressions and random graphs; cycles found, real and named
//! (proptests as seeded loops, 512 cases each).
// tidy: allow-file(allocation-in-loop) test data generation, sized per case
// tidy: allow-file(missing-reserve) test data generation, sized per case

const std = @import("std");
const assert = std.debug.assert;
const expr = @import("../expr.zig");
const u = @import("util.zig");

const Deps = expr.Deps;
const gpa = std.testing.allocator;

const Rng = struct {
    s: u64,
    fn next(r: *Rng) u64 {
        r.s ^= r.s << 13;
        r.s ^= r.s >> 7;
        r.s ^= r.s << 17;
        return r.s;
    }
    fn below(r: *Rng, n: u64) u64 {
        return r.next() % n;
    }
};

/// A random acyclic design compiled to programs; the CSR table comes from their idents.
fn designDeps(
    c: *u.Ctx,
    n: usize,
    seed: u64,
    offsets: *std.ArrayList(u32),
    targets: *std.ArrayList(u32),
) !void {
    assert(n >= 2);
    assert(offsets.items.len == 0);
    const a = c.a();
    var rng: Rng = .{ .s = seed | 1 };
    const perm = try a.alloc(usize, n);
    for (perm, 0..) |*p, i| p.* = i;
    var i = n;
    while (i > 1) {
        i -= 1;
        std.mem.swap(usize, &perm[i], &perm[rng.below(i + 1)]);
    }
    const texts = try a.alloc(std.ArrayList(u8), n);
    for (texts) |*t| t.* = .empty;
    const nterms = try a.alloc(usize, n);
    @memset(nterms, 0);
    for (0..n) |g| {
        try texts[perm[g]].print(a, "{d}", .{@as(i64, @intCast(rng.below(21))) - 10});
        for (0..g) |h| if (rng.below(4) == 0 and nterms[perm[g]] < 4) {
            try texts[perm[g]].print(
                a,
                " + {d}*p{d}",
                .{ @as(i64, @intCast(rng.below(5))) - 2, perm[h] },
            );
            nterms[perm[g]] += 1;
        };
    }
    try offsets.append(gpa, 0);
    for (texts) |t| {
        const p = try c.compile(t.items, .scalar);
        for (0..p.identCount()) |k| try targets.append(
            gpa,
            try std.fmt.parseInt(u32, p.identName(k)[1..], 10),
        );
        try offsets.append(gpa, @intCast(targets.items.len));
    }
}

fn insertEdge(
    offsets: *std.ArrayList(u32),
    targets: *std.ArrayList(u32),
    from: usize,
    to: u32,
) !void {
    try targets.insert(gpa, offsets.items[from + 1], to);
    for (offsets.items[from + 1 ..]) |*o| o.* += 1;
}

const Names = struct {
    a: std.mem.Allocator,
    pub fn name(nm: Names, k: u32) []const u8 {
        // tidy: allow(swallowed-error) test arena
        return std.fmt.allocPrint(nm.a, "p{d}", .{k}) catch unreachable;
    }
};

test "cycles are found and real" {
    var rng = std.Random.DefaultPrng.init(0x5eed_0006);
    const r = rng.random();
    for (0..512) |_| {
        const c = try u.Ctx.init();
        defer c.deinit();
        const n = r.intRangeLessThan(usize, 2, 30);
        var offsets: std.ArrayList(u32) = .empty;
        defer offsets.deinit(gpa);
        var targets: std.ArrayList(u32) = .empty;
        defer targets.deinit(gpa);
        try designDeps(c, n, r.int(u64), &offsets, &targets);
        const pa = r.uintLessThan(usize, n);
        const pb = r.uintLessThan(usize, n);
        var order: std.ArrayList(u32) = .empty;
        defer order.deinit(gpa);
        var cycle: std.ArrayList(u32) = .empty;
        defer cycle.deinit(gpa);
        try std.testing.expect(try expr.topoOrder(
            gpa,
            .{ .offsets = offsets.items, .targets = targets.items },
            &order,
            &cycle,
        ));
        const ia = std.mem.indexOfScalar(u32, order.items, @intCast(pa)).?;
        const ib = std.mem.indexOfScalar(u32, order.items, @intCast(pb)).?;
        const early = if (ia <= ib) pa else pb;
        const late = if (ia <= ib) pb else pa;
        try insertEdge(&offsets, &targets, early, @intCast(late));
        try insertEdge(&offsets, &targets, late, @intCast(early));
        const deps: Deps = .{ .offsets = offsets.items, .targets = targets.items };
        try std.testing.expect(!try expr.topoOrder(gpa, deps, &order, &cycle));
        const cy = cycle.items;
        for (cy, 0..) |from, i| {
            const to = cy[(i + 1) % cy.len];
            try std.testing.expect(std.mem.indexOfScalar(u32, deps.edges(from), to) != null);
        }
        try std.testing.expectEqual(error.Expr, expr.cycleDiag(cy, Names{ .a = c.a() }, &c.d));
        try std.testing.expectEqual(expr.Code.X005, c.d.code);
        const first = try std.fmt.allocPrint(c.a(), "p{d}", .{cy[0]});
        try std.testing.expect(std.mem.indexOf(u8, c.d.msg, first) != null);
    }
}

const W = struct {
    pub fn name(_: W, _: u32) []const u8 {
        return "w";
    }
};

test "self loop and empty" {
    const c = try u.Ctx.init();
    defer c.deinit();
    var order: std.ArrayList(u32) = .empty;
    defer order.deinit(gpa);
    var cycle: std.ArrayList(u32) = .empty;
    defer cycle.deinit(gpa);
    try std.testing.expect(!try expr.topoOrder(
        gpa,
        .{ .offsets = &.{ 0, 1 }, .targets = &.{0} },
        &order,
        &cycle,
    ));
    try std.testing.expectEqualSlices(u32, &.{0}, cycle.items);
    try std.testing.expectEqual(error.Expr, expr.cycleDiag(cycle.items, W{}, &c.d));
    try std.testing.expectEqualStrings("dependency cycle: w -> w", c.d.msg);
    try order.append(gpa, 9);
    try std.testing.expect(try expr.topoOrder(
        gpa,
        .{ .offsets = &.{0}, .targets = &.{} },
        &order,
        &cycle,
    ));
    try std.testing.expectEqual(@as(usize, 0), order.items.len);
}

fn randomGraph(
    n: usize,
    sparsity: u64,
    seed: u64,
    offsets: *std.ArrayList(u32),
    targets: *std.ArrayList(u32),
) !void {
    var rng: Rng = .{ .s = seed | 1 };
    try offsets.append(gpa, 0);
    for (0..n) |_| {
        for (0..n) |j| if (rng.below(sparsity) == 0) try targets.append(gpa, @intCast(j));
        try offsets.append(gpa, @intCast(targets.items.len));
    }
}

/// reach[a·n + b]: a path of at least one edge from a to b.
fn reachability(a: std.mem.Allocator, deps: Deps) ![]bool {
    const n = deps.len();
    const reach = try a.alloc(bool, n * n);
    @memset(reach, false);
    var todo: std.ArrayList(u32) = .empty;
    for (0..n) |s| {
        todo.clearRetainingCapacity();
        try todo.appendSlice(a, deps.edges(@intCast(s)));
        while (todo.pop()) |v| {
            if (reach[s * n + v]) continue;
            reach[s * n + v] = true;
            try todo.appendSlice(a, deps.edges(v));
        }
    }
    return reach;
}

test "topoOrderAll against naive reachability" {
    var rng = std.Random.DefaultPrng.init(0x5eed_0007);
    const r = rng.random();
    for (0..512) |_| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const n = r.intRangeLessThan(usize, 1, 30);
        var offsets: std.ArrayList(u32) = .empty;
        defer offsets.deinit(gpa);
        var targets: std.ArrayList(u32) = .empty;
        defer targets.deinit(gpa);
        try randomGraph(n, r.intRangeLessThan(u64, 2, 12), r.int(u64), &offsets, &targets);
        const deps: Deps = .{ .offsets = offsets.items, .targets = targets.items };
        var order: std.ArrayList(u32) = .empty;
        defer order.deinit(gpa);
        var cycles: expr.Cycles = .{};
        defer cycles.deinit(gpa);
        try expr.topoOrderAll(gpa, deps, &order, &cycles);
        try checkAll(a, deps, order.items, &cycles);
    }
}

fn checkAll(
    a: std.mem.Allocator,
    deps: Deps,
    order: []const u32,
    cycles: *const expr.Cycles,
) !void {
    const n = deps.len();
    const reach = try reachability(a, deps);
    const same = struct {
        fn f(rc: []const bool, nn: usize, x: usize, y: usize) bool {
            return x == y or (rc[x * nn + y] and rc[y * nn + x]);
        }
    }.f;
    const pos = try a.alloc(usize, n);
    @memset(pos, std.math.maxInt(usize));
    for (order, 0..) |k, p| {
        try std.testing.expectEqual(std.math.maxInt(usize), pos[k]);
        pos[k] = p;
    }
    for (pos) |p| try std.testing.expect(p < n);
    for (0..n) |x| for (deps.edges(@intCast(x))) |y| {
        if (!same(reach, n, x, y)) try std.testing.expect(pos[y] < pos[x]);
    };
    for (order, 0..) |x, i| for (order[i + 1 ..], i + 1..) |y, j| if (same(reach, n, x, y)) {
        for (order[i..j]) |z| try std.testing.expect(same(reach, n, z, x));
    };
    const covered = try a.alloc(bool, n);
    @memset(covered, false);
    for (0..cycles.count()) |k| {
        const cy = cycles.get(k);
        for (cy, 0..) |from, i| {
            const to = cy[(i + 1) % cy.len];
            try std.testing.expect(std.mem.indexOfScalar(u32, deps.edges(from), to) != null);
            covered[from] = true;
        }
    }
    for (0..n) |v| try std.testing.expectEqual(reach[v * n + v], covered[v]);
    var plain: std.ArrayList(u32) = .empty;
    var cy: std.ArrayList(u32) = .empty;
    if (try expr.topoOrder(a, deps, &plain, &cy)) {
        try std.testing.expectEqual(@as(usize, 0), cycles.count());
        try std.testing.expectEqualSlices(u32, plain.items, order);
    } else try std.testing.expect(cycles.count() > 0);
}

const Letters = struct {
    pub fn name(_: Letters, k: u32) []const u8 {
        return ([_][]const u8{ "a", "b", "c", "d", "e", "f", "g" })[k];
    }
};

test "every cycle of two disjoint loops and a self loop" {
    const c = try u.Ctx.init();
    defer c.deinit();
    var order: std.ArrayList(u32) = .empty;
    defer order.deinit(gpa);
    var cycles: expr.Cycles = .{};
    defer cycles.deinit(gpa);
    try order.append(gpa, 9);
    const deps: Deps = .{
        .offsets = &.{ 0, 1, 2, 3, 4, 5, 6, 7 },
        .targets = &.{ 1, 0, 2, 4, 5, 3, 0 },
    };
    try expr.topoOrderAll(gpa, deps, &order, &cycles);
    try std.testing.expectEqual(@as(usize, 3), cycles.count());
    try std.testing.expectEqualSlices(u32, &.{ 0, 1 }, cycles.get(0));
    try std.testing.expectEqualSlices(u32, &.{2}, cycles.get(1));
    try std.testing.expectEqualSlices(u32, &.{ 3, 4, 5 }, cycles.get(2));
    try std.testing.expectEqualSlices(u32, &.{ 1, 0, 2, 5, 4, 3, 6 }, order.items);
    try std.testing.expectEqual(error.Expr, expr.cycleDiag(cycles.get(2), Letters{}, &c.d));
    try std.testing.expectEqualStrings("dependency cycle: d -> e -> f -> d", c.d.msg);
    const two: Deps = .{ .offsets = &.{ 0, 1, 3, 4 }, .targets = &.{ 1, 0, 2, 1 } };
    try expr.topoOrderAll(gpa, two, &order, &cycles);
    try std.testing.expectEqual(@as(usize, 2), cycles.count());
    try std.testing.expectEqualSlices(u32, &.{ 0, 1 }, cycles.get(0));
    try std.testing.expectEqualSlices(u32, &.{ 2, 1 }, cycles.get(1));
    try expr.topoOrderAll(gpa, .{ .offsets = &.{0}, .targets = &.{} }, &order, &cycles);
    try std.testing.expectEqual(@as(usize, 0), order.items.len);
    try std.testing.expectEqual(@as(usize, 0), cycles.count());
}
