//! Ports of the scene oracles: the branchless box select against the f64 box test, the prefiltered
//! hit against a full scan, the selection set, the connection grid against the linear scan, and the
//! junction-dot index against the naive scans through edits.
// tidy: allow-file(missing-assertion) oracle tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test data, built per case
// tidy: allow-file(function-too-long) ports of the tests, case for case

const std = @import("std");
const testing = std.testing;
const scene = @import("../scene.zig");
const select = @import("../select.zig");
const conns = @import("../conns.zig");
const dots = @import("../dots.zig");
const geometry = @import("../geometry.zig");

const gpa = testing.allocator;
const Objects = scene.Objects;
const Pt = [2]i32;

fn xorshift(s: *u64) u64 {
    s.* ^= s.* << 13;
    s.* ^= s.* >> 7;
    s.* ^= s.* << 17;
    return s.*;
}

/// `n` objects with random boxes and segments in a ±`span` square.
fn randomObjects(n: usize, span: i32, seed: u64) !Objects {
    var x = seed | 1;
    var objs: Objects = .{};
    errdefer objs.rows.deinit(gpa);
    for (0..n) |i| {
        var g: [4]i32 = undefined;
        const m = 2 * @as(u64, @intCast(span)) + 1;
        for (&g) |*v| v.* = @as(i32, @intCast(xorshift(&x) % m)) - span;
        _ = try objs.push(gpa, .init(.wires, @intCast(i)), g, if (i % 3 == 0) .segment else .box);
    }
    return objs;
}

fn boxScalar(objs: *const Objects, r: [4]f64, touch: bool, out: *std.ArrayList(u32)) !void {
    const x0 = @min(r[0], r[2]);
    const y0 = @min(r[1], r[3]);
    const x1 = @max(r[0], r[2]);
    const y1 = @max(r[1], r[3]);
    out.clearRetainingCapacity();
    for (0..objs.len()) |i| {
        const bi = objs.bbox(i);
        var b: [4]f64 = undefined;
        for (&b, bi) |*f, v| f.* = @floatFromInt(v);
        const meets = b[0] <= x1 and b[2] >= x0 and b[1] <= y1 and b[3] >= y0;
        const inside = b[0] >= x0 and b[2] <= x1 and b[1] >= y0 and b[3] <= y1;
        const ok = if (touch) meets else inside;
        if (ok) try out.append(gpa, @intCast(i));
    }
}

test "box select equals the scalar box test" {
    const boxes = [_][4]f64{
        .{ -10, -10, 10, 10 },         .{ 10.5, 10.5, -10.5, -10.5 }, .{ -0.5, -60, 0.5, 60 },
        .{ -60, -60, 60, 60 },         .{ 3, 3, 3, 3 },               .{ 1e12, 1e12, 2e12, 2e12 },
        .{ -1e12, -1e12, 1e12, 1e12 },
    };
    var a: std.ArrayList(u32) = .empty;
    defer a.deinit(gpa);
    var b: std.ArrayList(u32) = .empty;
    defer b.deinit(gpa);
    for ([_]usize{ 0, 1, 2, 7, 8, 9, 63, 64, 65, 1000 }) |n| {
        var objs = try randomObjects(n, 50, n + 3);
        defer objs.rows.deinit(gpa);
        for (boxes) |r| for ([_]bool{ false, true }) |touch| {
            try select.boxSelect(gpa, &objs, r, touch, &a);
            try boxScalar(&objs, r, touch, &b);
            try testing.expectEqualSlices(u32, b.items, a.items);
        };
    }
}

test "hit equals a full scan" {
    var seed: u64 = 0x2545_f491_4f6c_dd1d;
    const Next = struct {
        fn f(s: *u64, m: i64) i64 {
            return @as(i64, @intCast(xorshift(s) % @as(u64, @intCast(m)))) - @divTrunc(m, 2);
        }
    };
    var objs: Objects = .{};
    defer objs.rows.deinit(gpa);
    for (0..4000) |k| {
        const x: i32 = @intCast(Next.f(&seed, 2_000_000));
        const y: i32 = @intCast(Next.f(&seed, 2_000_000));
        var w: i32 = 0;
        var h: i32 = 0;
        if (k % 401 == 0) {
            w = @intCast(Next.f(&seed, 400_000));
            h = @intCast(Next.f(&seed, 400_000));
        } else if ((k % 401) % 7 != 0) {
            w = @intCast(Next.f(&seed, 20_000));
            h = @intCast(Next.f(&seed, 20_000));
        }
        _ = try objs.push(gpa, .init(.wires, @intCast(k)), .{
            x,
            y,
            x + w,
            y + h,
        }, if (k % 3 == 0) .segment else .box);
    }
    var hits: usize = 0;
    for (0..3000) |k| {
        const tols = [_]f64{ 0, 0.5, 250, 3000 };
        const tol = tols[k % 4];
        var p: [2]f64 = undefined;
        if (k % 2 == 0) {
            const g = objs.geoms()[@intCast(@mod(Next.f(&seed, 8000) + 4000, objs.len()))];
            const ds = [_]f64{ 0, tol, tol + 0.5, -tol };
            const d = ds[(k / 2) % 4] + @as(f64, @floatFromInt(Next.f(&seed, 3)));
            p = .{
                @as(f64, @floatFromInt(g[0])) + d,
                @as(f64, @floatFromInt(@as(i64, g[1]) + g[3])) / 2.0,
            };
        } else {
            p = .{
                @as(f64, @floatFromInt(Next.f(&seed, 2_000_000))) + 0.37,
                @as(f64, @floatFromInt(Next.f(&seed, 2_000_000))) - 0.61,
            };
        }
        var best: select.Best = .{};
        for (0..objs.len()) |i| select.hitOne(&objs, @intCast(i), p, tol, &best);
        const got = select.hit(&objs, p, tol);
        try testing.expectEqual(best.answer(), got);
        hits += @intFromBool(got != null);
    }
    try testing.expect(hits > 300 and hits < 2900);
}

test "selection set follows reselects and scene size" {
    var s: select.Selected = .{};
    defer s.deinit(gpa);
    try testing.expect(s.len() == 0 and !s.contains(0) and !s.contains(scene.NONE));
    try s.set(gpa, 200, &.{ 5, 64, 5, 199 });
    try testing.expectEqual(@as(usize, 3), s.len());
    for (0..200) |o| {
        const want = o == 5 or o == 64 or o == 199;
        try testing.expectEqual(want, s.contains(@intCast(o)));
    }
    try testing.expect(!s.contains(200) and !s.contains(scene.NONE));
    try s.set(gpa, 70, &.{65});
    try testing.expect(!s.contains(5) and !s.contains(64) and !s.contains(199));
    try testing.expect(s.contains(65) and s.len() == 1);
    try s.set(gpa, 1 << 22, &.{ 3, (1 << 22) - 1 });
    try testing.expect(!s.contains(65) and s.contains(3) and s.contains((1 << 22) - 1));
    try s.set(gpa, 1 << 22, &.{});
    try testing.expect(s.len() == 0 and !s.contains(3));
}

const Conns = std.MultiArrayList(scene.Conn);

fn scan(c: Conns.Slice, p: Pt) ?Pt {
    var best: ?struct { u64, Pt } = null;
    for (c.items(.p), c.items(.owner)) |q, o| {
        if (o == scene.NONE) continue;
        const d = geometry.dist2(p, q);
        if (best == null or d < best.?[0]) best = .{ d, q };
    }
    return if (best) |b| b[1] else null;
}

fn checkNearest(c: *Conns, probes: []const Pt) !void {
    var g: conns.ConnGrid = .{};
    defer g.deinit(gpa);
    try g.build(gpa, c.slice());
    for (probes) |p| try testing.expectEqual(scan(c.slice(), p), g.nearest(c.slice(), p));
}

test "nearest equals the linear scan on random and pathological drawings" {
    var r: u64 = 7;
    const sizes = [_]usize{ 0, 1, 2, 3, 17, 300, 5000 };
    for (sizes) |n| for ([_]i32{ 1, 10, 10_000, 1_000_000 }) |spread| {
        var c: Conns = .empty;
        defer c.deinit(gpa);
        const m = 2 * @as(u64, @intCast(spread)) + 1;
        for (0..n) |i| {
            const px = @as(i32, @intCast(xorshift(&r) % m)) - spread;
            const p = Pt{ px, @as(i32, @intCast(xorshift(&r) % m)) - spread };
            try c.append(gpa, .{ .p = p, .owner = if (i % 7 == 3) scene.NONE else 0, .stamp = 0 });
        }
        var probes: std.ArrayList(Pt) = .empty;
        defer probes.deinit(gpa);
        for (0..64) |_| try probes.append(gpa, .{
            (@as(i32, @intCast(xorshift(&r) % m)) - spread) * 3,
            (@as(i32, @intCast(xorshift(&r) % m)) - spread) * 3,
        });
        for (c.items(.p)[0..@min(16, n)]) |p| try probes.append(gpa, p);
        try checkNearest(&c, probes.items);
    };
    var line: Conns = .empty;
    defer line.deinit(gpa);
    for (0..2000) |i| try line.append(gpa, .{
        .p = .{ @intCast(i * 10_000), 5 },
        .owner = 0,
        .stamp = 0,
    });
    try checkNearest(&line, &.{ .{ -50_000, 0 }, .{ 7_777_777, -3 }, .{ 12_345, 99_999_999 } });
    var far: Conns = .empty;
    defer far.deinit(gpa);
    for (0..500) |i| try far.append(gpa, .{
        .p = .{ @intCast(i), @intCast(i) },
        .owner = 0,
        .stamp = 0,
    });
    for (0..500) |i| {
        const k: i32 = @intCast(i);
        try far.append(gpa, .{
            .p = .{ 2_000_000_000 - k, -2_000_000_000 + k },
            .owner = 0,
            .stamp = 0,
        });
    }
    try checkNearest(&far, &.{
        .{ 1_000_000_000, 0 },
        .{ -2_000_000_000, 2_000_000_000 },
        .{ 0, 0 },
    });
}

test "a followed tail and dead points answer as the scan" {
    var r: u64 = 11;
    var c: Conns = .empty;
    defer c.deinit(gpa);
    for (0..3000) |_| try c.append(gpa, .{
        .p = .{ @intCast(xorshift(&r) % 50_000), @intCast(xorshift(&r) % 50_000) },
        .owner = 0,
        .stamp = 0,
    });
    var g: conns.ConnGrid = .{};
    defer g.deinit(gpa);
    try g.build(gpa, c.slice());
    for (0..6) |round| {
        for (0..700) |_| try c.append(gpa, .{
            .p = .{ @intCast(xorshift(&r) % 80_000), @intCast(xorshift(&r) % 80_000) },
            .owner = @intCast(round),
            .stamp = 0,
        });
        var k: usize = 0;
        while (k < c.len) : (k += 13 + round) c.items(.owner)[k] = scene.NONE;
        try g.follow(gpa, c.slice());
        for (0..64) |q| {
            const p = Pt{ @intCast((q * 1337) % 90_000), @intCast((q * 7331) % 90_000) };
            try testing.expectEqual(scan(c.slice(), p), g.nearest(c.slice(), p));
        }
    }
}

const Naive = struct {
    ws: []const [4]i32,

    fn inside(w: [4]i32, p: Pt) bool {
        const ax: i64 = w[0];
        const ay: i64 = w[1];
        const bx: i64 = w[2];
        const by: i64 = w[3];
        const cross = (bx - ax) * (p[1] - ay) - (by - ay) * (p[0] - ax);
        const dot = (p[0] - ax) * (bx - ax) + (p[1] - ay) * (by - ay);
        const len2 = (bx - ax) * (bx - ax) + (by - ay) * (by - ay);
        return cross == 0 and dot > 0 and dot < len2;
    }

    fn dotAt(n: Naive, p: Pt) bool {
        var ends: usize = 0;
        var in = false;
        for (n.ws) |w| {
            ends += @intFromBool(std.meta.eql(Pt{ w[0], w[1] }, p));
            ends += @intFromBool(std.meta.eql(Pt{ w[2], w[3] }, p));
            in = in or inside(w, p);
        }
        return ends >= 3 or (ends >= 1 and in);
    }
};

fn wireOf(s: *u64, span: u64) [4]i32 {
    const x: i32 = @intCast(xorshift(s) % span);
    const y: i32 = @intCast(xorshift(s) % span);
    const l: i32 = 1 + @as(i32, @intCast(xorshift(s) % (span / 2)));
    const e: Pt = switch (xorshift(s) % 4) {
        0 => .{ x + l, y },
        1 => .{ x, y + l },
        2 => .{ x + l, if (xorshift(s) % 2 == 0) y + l else y - l },
        else => .{ x + 2 * l, y - 3 * l },
    };
    const a = Pt{ x, y };
    const first = a[0] < e[0] or (a[0] == e[0] and a[1] < e[1]);
    return if (first) .{ a[0], a[1], e[0], e[1] } else .{ e[0], e[1], a[0], a[1] };
}

test "dots and touched ends equal the scans through edits" {
    const doc = @import("../../doc/doc.zig");
    for (1..40) |seed| {
        var s: u64 = seed | 1;
        const spans = [_]u64{ 8, 20, 60 };
        const span = spans[seed % 3];
        var ws: std.ArrayList([4]i32) = .empty;
        defer ws.deinit(gpa);
        for (0..40) |_| try ws.append(gpa, wireOf(&s, span));
        var t: doc.schematic.Wires = .empty;
        defer t.deinit(gpa);
        for (ws.items, 0..) |w, i| try t.append(gpa, .{
            .id = @fromBackingInt(@intCast(i + 1)),
            .x1 = w[0],
            .y1 = w[1],
            .x2 = w[2],
            .y2 = w[3],
            .attrs = .{},
            .comments = .{},
        });
        var w: dots.Wiring = .{};
        defer w.deinit(gpa);
        try w.of(gpa, t.slice());
        for (0..60) |step| {
            if (step % 2 == 0 and ws.items.len > 0) {
                const k = xorshift(&s) % ws.items.len;
                try w.remove(gpa, ws.swapRemove(k));
            } else {
                const n = wireOf(&s, span);
                try ws.append(gpa, n);
                try w.add(gpa, n);
            }
            const naive: Naive = .{ .ws = ws.items };
            var x: i32 = -1;
            while (x <= @as(i32, @intCast(span)) * 3) : (x += 1) {
                for ([_]i32{ @intCast(xorshift(&s) % (span * 3)), -2, x }) |y| {
                    try testing.expectEqual(naive.dotAt(.{ x, y }), w.dotAt(.{ x, y }));
                }
            }
            for (ws.items[0..@min(8, ws.items.len)]) |tw| {
                var got: std.ArrayList(Pt) = .empty;
                defer got.deinit(gpa);
                try w.touched(gpa, tw, &got);
                var want: std.ArrayList(Pt) = .empty;
                defer want.deinit(gpa);
                try want.appendSlice(gpa, &.{ .{ tw[0], tw[1] }, .{ tw[2], tw[3] } });
                for (ws.items) |o| for ([2]Pt{ .{ o[0], o[1] }, .{ o[2], o[3] } }) |q| {
                    if (Naive.inside(tw, q)) try want.append(gpa, q);
                };
                std.mem.sort(Pt, got.items, {}, ptLess);
                std.mem.sort(Pt, want.items, {}, ptLess);
                try testing.expectEqualSlices(Pt, want.items, got.items);
            }
        }
    }
}

fn ptLess(_: void, a: Pt, b: Pt) bool {
    return a[0] < b[0] or (a[0] == b[0] and a[1] < b[1]);
}
