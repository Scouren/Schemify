//! The preview's flattening (`shapes.zig`) and the label markers
//! (`runs.mark`) on hierarchical and hostile streams. Oracles: the previous algorithm (a linear
//! name search and a recursive walk, `naive` below) on random small hierarchies; fan-outs and a
//! cycle finishing under a time bound with bounded output; `mark`'s file equal to the hand-built
//! list `lyrdb.write` writes.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const gds = @import("../gds/gds.zig");
const shapes = @import("shapes.zig");
const gds_info = @import("gds_info.zig");
const lyrdb = @import("lyrdb.zig");
const runs = @import("runs.zig");

const io = testing.io;

const E = union(enum) {
    square: [2]i32,
    text: struct { s: []const u8, x: i32, y: i32 },
    sref: struct { name: []const u8, x: i32, y: i32 },
};
const Cell = struct { name: []const u8, elems: []const E };

/// The stream of `cells`: squares on 68/20, labels on 68/5.
fn stream(a: Allocator, cells: []const Cell) ![]const u8 {
    var lib: gds.Library = .{};
    lib.name = try lib.addStr(a, "t");
    for (cells) |c| {
        try lib.addStruct(a, try lib.addStr(a, c.name), @splat(0));
        for (c.elems) |e| switch (e) {
            .square => |p| {
                const x, const y = p;
                const s = try lib.addPoints(a, &.{
                    .{ .x = x, .y = y },           .{ .x = x + 10, .y = y },
                    .{ .x = x + 10, .y = y + 10 }, .{ .x = x, .y = y + 10 },
                    .{ .x = x, .y = y },
                });
                try lib.addElem(
                    a,
                    .{ .kind = .boundary, .layer = 68, .dtype = 20, .xy_start = s, .xy_len = 5 },
                );
            },
            .text => |t| {
                const s = try lib.addPoints(a, &.{.{ .x = t.x, .y = t.y }});
                const name = try lib.addStr(a, t.s);
                try lib.addElem(
                    a,
                    .{
                        .kind = .text,
                        .layer = 68,
                        .dtype = 5,
                        .xy_start = s,
                        .xy_len = 1,
                        .name = name,
                    },
                );
            },
            .sref => |r| {
                const s = try lib.addPoints(a, &.{.{ .x = r.x, .y = r.y }});
                const name = try lib.addStr(a, r.name);
                try lib.addElem(a, .{ .kind = .sref, .xy_start = s, .xy_len = 1, .name = name });
            },
        };
    }
    var out: std.Io.Writer.Allocating = .init(a);
    var diag: gds.Diag = .none;
    try gds.write(&lib, &out.writer, &diag);
    return out.written();
}

const Naive = struct {
    a: Allocator,
    cells: []const Cell,
    shapes: std.ArrayList([]const [2]i32) = .empty,
    labels: std.ArrayList(shapes.FLabel) = .empty,

    fn walk(n: *Naive, name: []const u8, at: [2]i32, depth: u8) !void {
        const c = for (n.cells) |c| {
            if (std.mem.eql(u8, c.name, name)) break c;
        } else return;
        for (c.elems) |e| switch (e) {
            .square => |p| {
                const x = p[0] + at[0];
                const y = p[1] + at[1];
                try n.shapes.append(
                    n.a,
                    try n.a.dupe(
                        [2]i32,
                        &.{ .{ x, y }, .{ x + 10, y }, .{ x + 10, y + 10 }, .{ x, y + 10 } },
                    ),
                );
            },
            .text => |t| try n.labels.append(
                n.a,
                .{ .text = t.s, .layer = .{ .l = 68, .d = 5 }, .x = t.x + at[0], .y = t.y + at[1] },
            ),
            .sref => |r| if (depth < shapes.DEPTH_MAX) try n.walk(
                r.name,
                .{ r.x + at[0], r.y + at[1] },
                depth + 1,
            ),
        };
    }

    fn run(n: *Naive) !void {
        for (n.cells) |c| {
            var placed = false;
            for (n.cells) |o| for (o.elems) |e| switch (e) {
                .sref => |r| placed = placed or std.mem.eql(u8, r.name, c.name),
                else => {},
            };
            if (!placed) try n.walk(c.name, .{ 0, 0 }, 0);
        }
    }
};

const Rand = struct {
    state: u64 = 0x2545_f491_4f6c_dd1d,
    fn next(r: *Rand, n: u64) u64 {
        r.state ^= r.state << 13;
        r.state ^= r.state >> 7;
        r.state ^= r.state << 17;
        return r.state % n;
    }
};

test "random hierarchies flatten as the naive walk does" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rand: Rand = .{};
    for (0..300) |_| {
        const n_cells = 1 + rand.next(8);
        var cells: std.ArrayList(Cell) = .empty;
        for (0..n_cells) |c| {
            var elems: std.ArrayList(E) = .empty;
            for (0..rand.next(4)) |_| {
                const x: i32 = @intCast(rand.next(100));
                try elems.append(a, .{ .square = .{ x, @intCast(rand.next(100)) } });
            }
            for (0..rand.next(3)) |k| {
                const s = try std.fmt.allocPrint(a, "n{d}_{d}", .{ c, k });
                const x: i32 = @intCast(rand.next(50));
                try elems.append(a, .{ .text = .{ .s = s, .x = x, .y = @intCast(rand.next(50)) } });
            }
            for (0..rand.next(4)) |_| {
                // Index `n_cells` names a structure that does not exist.
                const to = c + 1 + rand.next(n_cells - c); // no cycles: a test of their own has one
                const name = try std.fmt.allocPrint(a, "c{d}", .{to});
                const x: i32 = @intCast(rand.next(30));
                try elems.append(
                    a,
                    .{ .sref = .{ .name = name, .x = x, .y = @intCast(rand.next(30)) } },
                );
            }
            try cells.append(
                a,
                .{ .name = try std.fmt.allocPrint(a, "c{d}", .{c}), .elems = elems.items },
            );
        }
        const bytes = try stream(a, cells.items);
        var want: Naive = .{ .a = a, .cells = cells.items };
        try want.run();
        var got: shapes.Flat = .{};
        try testing.expectEqual(null, try shapes.shapes(a, bytes, &got));
        try testing.expectEqual(want.labels.items.len, got.labels.items.len);
        for (want.labels.items, got.labels.items) |x, y| {
            try testing.expectEqualStrings(x.text, y.text);
            try testing.expectEqual(
                [4]i32{ x.layer.l, x.layer.d, x.x, x.y },
                [4]i32{ y.layer.l, y.layer.d, y.x, y.y },
            );
        }
        // One role for every square, so the stable sort keeps the walk's order.
        try testing.expectEqual(want.shapes.items.len, got.shapes.items.len);
        for (
            want.shapes.items,
            got.shapes.items,
        ) |x, s| try testing.expectEqualSlices([2]i32, x, got.pts(s));
    }
}

fn fanOut(a: Allocator, leaf: []const E, at: fn (usize) [2]i32) ![]const u8 {
    var cells: std.ArrayList(Cell) = .empty;
    try cells.append(a, .{ .name = "leaf", .elems = leaf });
    for ([_][2][]const u8{
        .{ "l1", "leaf" },
        .{ "l2", "l1" },
        .{ "l3", "l2" },
        .{ "top", "l3" },
    }) |lc| {
        const refs = try a.alloc(E, 64);
        for (refs, 0..) |*r, i| r.* = .{ .sref = .{ .name = lc[1], .x = at(i)[0], .y = at(i)[1] } };
        try cells.append(a, .{ .name = lc[0], .elems = refs });
    }
    return stream(a, cells.items);
}

test "a fanned-out hierarchy is cut at the budget" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try fanOut(a, &.{
        .{ .square = .{ 0, 0 } },
        .{ .text = .{ .s = "x", .x = 1, .y = 1 } },
    }, struct {
        fn f(i: usize) [2]i32 {
            return .{ @intCast(i * 20), 0 };
        }
    }.f);
    const t0 = Io.Timestamp.now(io, .awake);
    var got: shapes.Flat = .{};
    try testing.expectEqual(null, try shapes.shapes(a, bytes, &got));
    const ms = t0.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
    try testing.expect(got.shapes.items.len <= 1 << 16);
    try testing.expect(got.labels.items.len <= (16 << 20) / 48);
    try testing.expect(got.shapes.items.len > 0);
    try testing.expect(ms < 5000);
}

test "a label-only fan-out is cut at the budget" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const leaf = try a.alloc(E, 64);
    for (leaf, 0..) |*e, i| e.* = .{ .text = .{ .s = "lbl", .x = @intCast(i), .y = 0 } };
    const bytes = try fanOut(a, leaf, struct {
        fn f(_: usize) [2]i32 {
            return .{ 0, 0 };
        }
    }.f);
    const t0 = Io.Timestamp.now(io, .awake);
    var got: shapes.Flat = .{};
    try testing.expectEqual(null, try shapes.shapes(a, bytes, &got));
    try testing.expectEqual(0, got.shapes.items.len);
    try testing.expect(got.labels.items.len <= (16 << 20) / 48);
    try testing.expect(t0.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds() < 5000);
}

test "a reference cycle terminates" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const self: []const E = &.{
        .{ .square = .{ 0, 0 } },
        .{ .sref = .{ .name = "a", .x = 100, .y = 0 } },
    };
    var none: shapes.Flat = .{};
    _ = try shapes.shapes(a, try stream(a, &.{.{ .name = "a", .elems = self }}), &none);
    try testing.expectEqual(0, none.shapes.items.len); // a self-placed cell is no top
    const top: []const E = &.{.{ .sref = .{ .name = "a", .x = 0, .y = 0 } }};
    var got: shapes.Flat = .{};
    _ = try shapes.shapes(
        a,
        try stream(a, &.{ .{ .name = "top", .elems = top }, .{ .name = "a", .elems = self } }),
        &got,
    );
    try testing.expectEqual(shapes.DEPTH_MAX, got.shapes.items.len); // a at depths 1 to 16
    try testing.expectEqual([2]i32{ 300, 0 }, got.pts(got.shapes.items[3])[0]);
}

test "mark boxes the labels of each net" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try stream(a, &.{
        .{ .name = "leaf", .elems = &.{.{ .text = .{ .s = "OUT", .x = 7, .y = 7 } }} },
        .{ .name = "top", .elems = &.{
            .{ .text = .{ .s = "out", .x = 1000, .y = 2000 } },
            .{ .text = .{ .s = "tail", .x = 0, .y = 0 } },
            .{ .text = .{ .s = "Out", .x = -500, .y = 0 } },
            .{ .sref = .{ .name = "leaf", .x = 0, .y = 0 } },
        } },
    });
    const cwd = try std.process.currentPathAlloc(io, a);
    const path = try std.fmt.allocPrint(
        a,
        "{s}/.zig-cache/tmp/{s}/m/m.lyrdb",
        .{ cwd, tmp.sub_path },
    );
    const n = try runs.mark(io, a, .{ bytes, "top" }, &.{ "tail", "out" }, path);
    try testing.expectEqual(3, n.ok);
    var want: [3]lyrdb.Marker = undefined;
    for (
        &want,
        [_]struct { []const u8, i32, i32 }{
            .{ "tail", 0, 0 },
            .{ "out", 1000, 2000 },
            .{ "out", -500, 0 },
        },
    ) |*m, c| {
        m.* = .{
            .category = try std.fmt.allocPrint(a, "net {s}", .{c[0]}),
            .area_nm = .{ c[1] - 250, c[2] - 250, c[1] + 250, c[2] + 250 },
        };
    }
    var db: std.ArrayList(u8) = .empty;
    try lyrdb.write(a, "top", &want, &db);
    try testing.expectEqualStrings(
        db.items,
        try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)),
    );
    try testing.expectEqual(0, (try runs.mark(io, a, .{ "not gds", "top" }, &.{"out"}, path)).ok);
}

test "info summarises a hierarchy and refuses a malformed stream" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try stream(a, &.{
        .{ .name = "leaf", .elems = &.{
            .{ .square = .{ 0, 0 } },
            .{ .text = .{ .s = "OUT", .x = 7, .y = 7 } },
        } },
        .{ .name = "top", .elems = &.{
            .{ .square = .{ 50, 50 } },
            .{ .sref = .{ .name = "leaf", .x = 100, .y = 0 } },
        } },
    });
    const got = (try gds_info.info(a, bytes)).ok;
    try testing.expectEqual(2, got.cells);
    try testing.expectEqual(1, got.tops.len);
    try testing.expectEqualStrings("top", got.tops[0]);
    try testing.expectEqual(2, got.shapes);
    try testing.expect(!got.cut);
    try testing.expectEqual(1, got.layers.len);
    try testing.expectEqual([3]u32{ 68, 20, 2 }, [3]u32{
        @intCast(got.layers[0].layer.l),
        @intCast(got.layers[0].layer.d),
        got.layers[0].shapes,
    });
    try testing.expectEqual(1, got.labels.len);
    try testing.expectEqualStrings("OUT", got.labels[0].text);
    try testing.expectEqual([2]i32{ 107, 7 }, [2]i32{ got.labels[0].x, got.labels[0].y });
    // The tops' shapes span x 50..110, y 0..60 database units.
    const k = got.dbu_nm;
    try testing.expectEqual([4]i64{
        @intFromFloat(@round(50.0 * k)),
        0,
        @intFromFloat(@round(110.0 * k)),
        @intFromFloat(@round(60.0 * k)),
    }, got.bbox_nm.?);
    const bad = (try gds_info.info(a, "not gds")).err;
    try testing.expect(std.mem.startsWith(u8, bad, "GDS: "));
}

/// `file`'s flat shapes and labels as KLayout 0.30.13 flattens them (`file`.txt, PROVENANCE): a
/// shape by its layer, bounding box and area. `off`: how far a side may be, for a 45 degree one.
fn expectAsKLayout(gds_bytes: []const u8, want: []const u8, off: i64) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var got: shapes.Flat = .{};
    try testing.expectEqual(null, try shapes.shapes(a, gds_bytes, &got));
    const taken = try a.alloc(bool, got.shapes.items.len);
    @memset(taken, false);
    var polys: usize = 0;
    var texts: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, want, '\n');
    while (lines.next()) |line| {
        var f = std.mem.tokenizeAny(u8, line, " /");
        const kind = f.next().?;
        const l = try std.fmt.parseInt(i16, f.next().?, 10);
        const d = try std.fmt.parseInt(i16, f.next().?, 10);
        if (std.mem.eql(u8, kind, "text")) {
            texts += 1;
            const said = f.next().?;
            const x = try std.fmt.parseInt(i64, f.next().?, 10);
            const y = try std.fmt.parseInt(i64, f.next().?, 10);
            for (got.labels.items) |g| {
                const same = std.mem.eql(u8, g.text, said) and g.layer.l == l and g.layer.d == d;
                if (same and @abs(g.x - x) <= off and @abs(g.y - y) <= off) break;
            } else return error.LabelMissing;
            continue;
        }
        polys += 1;
        var b: [4]i64 = undefined;
        for (&b) |*v| v.* = try std.fmt.parseInt(i64, f.next().?, 10);
        _ = f.next(); // area
        const area = try std.fmt.parseInt(i64, f.next().?, 10);
        for (got.shapes.items, taken) |s, *t| {
            if (t.* or s.layer.l != l or s.layer.d != d) continue;
            const p = got.pts(s);
            var r = [4]i64{ p[0][0], p[0][1], p[0][0], p[0][1] };
            var twice: i64 = 0;
            for (p, 0..) |u, i| {
                const v = p[(i + 1) % p.len];
                twice += @as(i64, u[0]) * v[1] - @as(i64, v[0]) * u[1];
                r = .{ @min(r[0], u[0]), @min(r[1], u[1]), @max(r[2], u[0]), @max(r[3], u[1]) };
            }
            const near = for (r, b) |x, y| {
                if (@abs(x - y) > off) break false;
            } else true;
            const rounding = @as(u64, @intCast(off)) * 2000;
            if (!near or @abs(@as(i64, @intCast(@abs(twice) / 2)) - area) > rounding) continue;
            t.* = true;
            break;
        } else {
            std.debug.print("not in the picture: {s}\n", .{line});
            return error.ShapeMissing;
        }
    }
    try testing.expectEqual(polys, got.shapes.items.len);
    try testing.expectEqual(texts, got.labels.items.len);
    try testing.expect(!got.cut);
}

test "mirrored, turned, magnified and repeated cells and bent paths lie where KLayout puts them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const read = @import("test_util.zig").fixture;
    const over = try read(a, "foundry_over.gds");
    try expectAsKLayout(over, try read(a, "foundry_over.txt"), 0);
    try expectAsKLayout(try read(a, "placed.gds"), try read(a, "placed.txt"), 1);
}

test "an array of a million empty cells is cut at the budget" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lib: gds.Library = .{};
    for ([_][]const u8{ "empty", "top" }) |n| {
        try lib.addStruct(a, try lib.addStr(a, n), @splat(0));
    }
    const at = try lib.addPoints(a, &.{ .{ .x = 0, .y = 0 }, .{ .x = 9, .y = 0 }, .{ .x = 0, .y = 9 } });
    const opt: u32 = @intCast(lib.opts.items.len);
    try lib.opts.append(a, .{ .cols = 32767, .rows = 32767 });
    const name = try lib.addStr(a, "empty");
    try lib.addElem(a, .{ .kind = .aref, .xy_start = at, .xy_len = 3, .name = name, .opt = opt });
    var got: shapes.Flat = .{};
    const t0 = Io.Timestamp.now(io, .awake);
    try shapes.flatten(a, &lib, &got);
    try testing.expect(got.cut);
    try testing.expect(t0.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds() < 5000);
}
