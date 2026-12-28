//! Budgets: run only in ReleaseFast (`zig build test -- entity.elab. -Doptimize=ReleaseFast`),
//! skipped otherwise. Each prints a `PERF elab.<name> <ms>` line (best of several runs, or
//! p50/p95/p99 of local edits).
// tidy: allow-file(missing-assertion) test generators and dumps: expect* are the checks
// tidy: allow-file(function-too-long) generators mirror the test helpers draw for draw
// tidy: allow-file(print-in-loop) a failing case prints its inputs once, then fails
// tidy: allow-file(large-generic-function) test-only helpers, one instantiation each

// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures and oracles: built once per
// test, their sizes depend on the fixture
// tidy: allow-file(global-allocator-in-library) the timings use smp_allocator on purpose: the
// production allocator, not the leak-checking test one

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const doc = @import("../../doc/doc.zig");
const common = @import("common.zig");
const inc = @import("incremental.zig");
const el = @import("elaborate.zig");
const elab = @import("../elaborate.zig");
const state = @import("../state.zig");
const values = @import("../values.zig");
const names_mod = @import("../names.zig");
const iface_mod = @import("../iface.zig");
const connect = @import("../connect.zig");
const violations = @import("../violations.zig");
const gpa = std.heap.smp_allocator;
const c = common.c;

pub fn skip() !void {
    if (builtin.mode != .fast) return error.SkipZigTest;
}

pub fn now() std.Io.Timestamp {
    return std.Io.Timestamp.now(testing.io, .awake);
}

pub fn ms(t0: std.Io.Timestamp) f64 {
    const ns: f64 = @floatFromInt(t0.durationTo(now()).toNanoseconds());
    return ns / 1e6;
}

fn bigCell(a: Allocator, n: usize) ![]const u8 {
    var rng: common.Mix = .{ .s = 42 };
    const side: i64 = @intFromFloat(@sqrt(@as(f64, @floatFromInt(n))) * 15.0);
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, "schemify 1 shbench\n\n");
    for (0..n) |i| {
        const k = common.id(i + 1);
        const g = struct {
            fn f(r: *common.Mix, sd: i64) i64 {
                return (@as(i64, @intCast(r.below(@intCast(sd)))) - @divTrunc(sd, 2)) * 10_000;
            }
        }.f;
        switch (i * 100 / n) {
            0...34 => {
                const x = g(&rng, side);
                const y = g(&rng, side);
                try s.print(
                    a,
                    "inst {s} ./dev\n  at {s} {s} R90\n  name X{d}\n",
                    .{ &k, try c(a, x), try c(a, y), i },
                );
            },
            35...79 => {
                const x = g(&rng, side);
                const y = g(&rng, side);
                const len: i64 = (@as(i64, @intCast(rng.below(8))) + 1) * 10_000;
                const h = rng.chance(50);
                try s.print(
                    a,
                    "wire {s} {s} {s} {s} {s}\n",
                    .{
                        &k,
                        try c(a, x),
                        try c(a, y),
                        try c(a, if (h) x + len else x),
                        try c(a, if (h) y else y + len),
                    },
                );
            },
            80...91 => {
                const x = g(&rng, side);
                const y = g(&rng, side);
                try s.print(
                    a,
                    "label {s} {s} {s} R0 n{d}\n",
                    .{ &k, try c(a, x), try c(a, y), rng.below(5000) },
                );
            },
            else => {
                const x = g(&rng, side);
                const y = g(&rng, side);
                try s.print(a, "noconn {s} {s} {s}\n", .{ &k, try c(a, x), try c(a, y) });
            },
        }
    }
    return s.items;
}

test "perf: connectivity of a 100k-object cell" {
    try skip();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var pr = try common.Proj.init(
        &.{
            .{ "dev.shprim", common.DEV },
            .{ "big.shbench", try bigCell(arena.allocator(), 100_000) },
        },
    );
    defer pr.deinit();
    const d = pr.docAt(1);
    var best: f64 = std.math.inf(f64);
    var nets: usize = 0;
    for (0..5) |_| {
        var names: names_mod.Names = .{};
        defer names.deinit(gpa);
        var ev: values.Ev = .init(gpa);
        defer ev.deinit(gpa);
        var ifaces = [_]iface_mod.Iface{
            try .fromDoc(
                gpa,
                &ev,
                d,
                .{ .cell = "big", .stem = "big", .row = values.NONE, .held = .open },
                &names,
            ),
            try .fromDoc(
                gpa,
                &ev,
                pr.docAt(0),
                .{ .cell = "dev", .stem = "dev", .row = values.NONE, .held = .open },
                &names,
            ),
        };
        defer for (&ifaces) |*f| f.deinit(gpa);
        const inst_iface = try gpa.alloc(u32, d.instances.len);
        defer gpa.free(inst_iface);
        @memset(inst_iface, 1);
        var found: std.ArrayList(violations.Violation) = .empty;
        defer found.deinit(gpa);
        const t = now();
        var cn = try connect.connect(
            gpa,
            .{
                .doc = d,
                .own = &ifaces[0],
                .ifaces = &ifaces,
                .inst_iface = inst_iface,
                .globals = &.{},
            },
            &names,
            &found,
        );
        best = @min(best, ms(t));
        nets = cn.net_name.items.len;
        cn.deinit(gpa);
    }
    std.debug.print("PERF elab.connect_100k_ms {d:.3} ({d} nets)\n", .{ best, nets });
    try testing.expect(best < 200);
}

test "perf: diagonals over a dense column" {
    try skip();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const labels = 40_000;
    const wires = 2_000;
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, "schemify 1 shbench\n\n");
    for (0..labels) |i| try s.print(
        a,
        "label {s} 0.00{d} {s} R0 n{d}\n",
        .{ &common.id(i + 1), i % 3, try c(a, @as(i64, @intCast(i)) * 10_000), i },
    );
    for (0..wires) |w| {
        const y = @as(i64, @intCast(w)) * 200_000 + 5;
        try s.print(
            a,
            "wire {s} 0 {s} 0.002 {s}\n",
            .{ &common.id(labels + w + 1), try c(a, y), try c(a, y + 2) },
        );
    }
    var pr = try common.Proj.init(
        &.{ .{ "dev.shprim", common.DEV }, .{ "diag.shbench", s.items } },
    );
    defer pr.deinit();
    const d = pr.docAt(1);
    var names: names_mod.Names = .{};
    defer names.deinit(gpa);
    var ev: values.Ev = .init(gpa);
    defer ev.deinit(gpa);
    var ifaces = [_]iface_mod.Iface{try .fromDoc(
        gpa,
        &ev,
        d,
        .{ .cell = "diag", .stem = "diag", .row = values.NONE, .held = .open },
        &names,
    )};
    defer ifaces[0].deinit(gpa);
    var found: std.ArrayList(violations.Violation) = .empty;
    defer found.deinit(gpa);
    const t = now();
    var cn = try connect.connect(
        gpa,
        .{ .doc = d, .own = &ifaces[0], .ifaces = &ifaces, .inst_iface = &.{}, .globals = &.{} },
        &names,
        &found,
    );
    defer cn.deinit(gpa);
    const dt = ms(t);
    try testing.expectEqual(@as(usize, labels + wires), cn.net_name.items.len);
    std.debug.print("PERF elab.connect_diagonals_ms {d:.3}\n", .{dt});
    try testing.expect(dt < 2000);
}

fn tiles(a: Allocator, n: u64) ![]const u8 {
    const side: u64 = @intFromFloat(@ceil(@sqrt(@as(f64, @floatFromInt(n)))));
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, "schemify 1 shcomp\n\npin P inout 0 0\n\nimpl sch schematic\n\n");
    for (0..n) |t| {
        const x: i64 = @as(i64, @intCast(t % side)) * 200_000;
        const y: i64 = @as(i64, @intCast(t / side)) * 200_000;
        try s.print(
            a,
            "inst {s} ./dev\n  at {s} {s} R0\n  name X{d}\n",
            .{ &common.id(t * 16), try c(a, x), try c(a, y), t },
        );
        const ws = [_][4]i64{
            .{ x - 40_000, y, x, y },                            .{ x + 20_000, y, x + 60_000, y },
            .{ x + 60_000, y, x + 60_000, y + 40_000 },          .{ x, y + 30_000, x, y + 60_000 },
            .{
                x - 40_000,
                y + 60_000,
                x + 60_000,
                y + 60_000,
            },
            .{ x - 40_000, y + 90_000, x + 20_000, y + 90_000 },
        };
        for (ws, 0..) |w, k| try s.print(
            a,
            "wire {s} {s} {s} {s} {s}\n",
            .{
                &common.id(t * 16 + 1 + k),
                try c(a, w[0]),
                try c(a, w[1]),
                try c(a, w[2]),
                try c(a, w[3]),
            },
        );
        try s.print(a, "label {s} {s} {s} R0 in{d}\nlabel {s} {s} {s} R0 gnd\n" ++
            "label {s} {s} {s} R0 vdd!\nnoconn {s} {s} {s}\n", .{
            &common.id(t * 16 + 7), try c(a, x - 40_000),    try c(a, y),            t,
            &common.id(
                t * 16 + 8,
            ),
            try c(a, x - 40_000),   try c(a, y + 60_000),    &common.id(t * 16 + 9),
            try c(
                a,
                x - 40_000,
            ),
            try c(a, y + 90_000),   &common.id(t * 16 + 10), try c(a, x + 100_000),  try c(a, y),
        });
    }
    try s.print(a, "port {s} 0 -100 R0 P\n", .{&common.id(1 << 28)});
    return s.items;
}

fn localEdit(a: Allocator, rng: *common.Mix, t: u64, side: u64) !doc.Op {
    const x: i64 = @as(i64, @intCast(t % side)) * 200_000;
    const y: i64 = @as(i64, @intCast(t / side)) * 200_000;
    switch (rng.below(5)) {
        0 => return .{
            .delete = .{
                .kind = .wire,
                .key = try a.dupe(u8, &common.id(t * 16 + 1 + rng.below(6))),
            },
        },
        1 => {
            var r = doc.RecordBuf.init(.wire);
            for ([_][]const u8{ "-", try c(
                a,
                x + 60_000,
            ), try c(a, y), try c(a, x + 160_000), try c(a, y) }) |f| r = try r.field(a, f);
            return .{ .insert = .{ .rec = r } };
        },
        2 => return .{
            .set_field = .{
                .target = .{ .kind = .label, .key = try a.dupe(u8, &common.id(t * 16 + 7)) },
                .index = 4,
                .value = try std.fmt.allocPrint(a, "in{d}", .{t + 1}),
            },
        },
        3 => return .{
            .set_attr = .{
                .target = .{ .kind = .inst, .key = try a.dupe(u8, &common.id(t * 16)) },
                .key = "at",
                .values = try a.dupe([]const u8, &.{ try c(a, x + 10_000), try c(a, y), "R0" }),
            },
        },
        else => return .{
            .set_field = .{
                .target = .{ .kind = .wire, .key = try a.dupe(u8, &common.id(t * 16 + 2)) },
                .index = 3,
                .value = try c(a, x + 80_000),
            },
        },
    }
}

fn editCosts(objects: u64) ![3]f64 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const n = objects / 10;
    const side: u64 = @intFromFloat(@ceil(@sqrt(@as(f64, @floatFromInt(n)))));
    var s = try inc.Session.init(
        &.{ .{ "dev.shprim", common.DEV }, .{ "big.shcomp", try tiles(arena.allocator(), n) } },
    );
    defer s.deinit();
    const t0 = now();
    var st = (try state.CellState.build(gpa, s.src())).?;
    defer st.deinit(gpa);
    const build = ms(t0);
    var rng: common.Mix = .{ .s = 7 };
    var samples: std.ArrayList(f64) = .empty;
    defer samples.deinit(gpa);
    var patched: usize = 0;
    for (0..100) |_| {
        _ = s.arena.reset(.retain_capacity);
        const t = rng.below(n);
        const op = try localEdit(s.ar(), &rng, t, side);
        for (0..2) |k| {
            // As the benchmark: the undo is recomputed with the edit's own ops (the records they
            // touch), not the `put` inverses `applied` lends.
            const ops = if (k == 0) try s.commit(&.{op}) orelse continue else blk: {
                const r = try s.edit(.undo);
                if (r[0] != .undone) continue;
                break :blk @as([]const doc.Op, &.{op});
            };
            const tt = now();
            const done = try st.recompute(gpa, s.src(), ops);
            try samples.append(gpa, ms(tt));
            patched += @intFromBool(done.nets == .patched);
        }
    }
    std.mem.sort(f64, samples.items, {}, std.sort.asc(f64));
    var out: [3]f64 = undefined;
    for ([_]f64{ 0.5, 0.95, 0.99 }, &out) |q, *o| o.* = samples.items[
        @intFromFloat(
            @round(@as(f64, @floatFromInt(samples.items.len - 1)) * q),
        )
    ];
    std.debug.print(
        "PERF elab.local_edit_{d}_objects p50 {d:.3} ms p95 {d:.3} ms p99 {d:.3} ms ({d} e" ++
            "dits, {d} patched, build {d:.1} ms)\n",
        .{ objects, out[0], out[1], out[2], samples.items.len, patched, build },
    );
    try testing.expect(patched * 10 >= samples.items.len * 9);
    return out;
}

test "perf: a local edit costs half a millisecond of elab" {
    try skip();
    _ = try editCosts(10_000);
    const r = try editCosts(100_000);
    try testing.expect(r[1] <= 0.5);
}

fn level(a: Allocator, child: []const u8, fan: usize, pc: []const u8) ![]const u8 {
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(
        a,
        "schemify 1 shcomp\n\npin A inout 0 0\npin B inout 0 20\n\nparam r 1k\n\n" ++
            "impl sch schematic\n\n",
    );
    for (0..fan) |i| try s.print(
        a,
        "inst {s} ./{s}\n  at {s} 0 R0\n  name X{d}\n  {s} r*2\n",
        .{ &common.id(i + 1), child, try c(a, @as(i64, @intCast(i)) * 100_000), i, pc },
    );
    for (0..fan) |i| {
        const an = if (i == 0) "A" else try std.fmt.allocPrint(a, "n{d}", .{i});
        const bn = if (i + 1 == fan) "B" else try std.fmt.allocPrint(a, "n{d}", .{i + 1});
        try s.print(
            a,
            "label {s} {s} 0 R0 {s}\n",
            .{ &common.id(1000 + 2 * i), try c(a, @as(i64, @intCast(i)) * 100_000), an },
        );
        try s.print(
            a,
            "label {s} {s} 20 R0 {s}\n",
            .{ &common.id(1001 + 2 * i), try c(a, @as(i64, @intCast(i)) * 100_000), bn },
        );
    }
    try s.print(
        a,
        "port {s} 0 0 R0 A\nport {s} {s} 20 R0 B\n",
        .{ &common.id(5000), &common.id(5001), try c(a, @as(i64, @intCast(fan - 1)) * 100_000) },
    );
    return s.items;
}

test "perf: elaborate a hierarchy of a million leaves" {
    try skip();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const fan = 32;
    const bench = "schemify 1 shbench\n\ninst 0x0001 ./l4\n  at 0 0 R0\n  name X\n\n" ++
        "label 0n0001 0 0 R0 in\nlabel 0n0002 0 20 R0 0\n";
    var pr = try common.Proj.init(
        &.{
            .{ "res.shprim", el.RES },
            .{ "l1.shcomp", try level(a, "res", fan, "R") },
            .{ "l2.shcomp", try level(a, "l1", fan, "r") },
            .{ "l3.shcomp", try level(a, "l2", fan, "r") },
            .{ "l4.shcomp", try level(a, "l3", fan, "r") },
            .{ "tb.shbench", bench },
        },
    );
    defer pr.deinit();
    var best: f64 = std.math.inf(f64);
    for (0..5) |_| {
        const t = now();
        var e = try elab.elaborate(gpa, &pr.p, pr.hs.items[5], .{}, values.no_funcs);
        best = @min(best, ms(t));
        defer e.deinit(gpa);
        try testing.expectEqual(@as(u64, 1 << 20), try e.flatLeaves(gpa, e.top));
        try testing.expect(!e.violations.blocking());
        try testing.expectEqual(@as(usize, 5), e.defs.cell.items.len);
    }
    std.debug.print("PERF elab.hier_1m_leaves_ms {d:.3}\n", .{best});
    try testing.expect(best < 500);
}

test "perf: a flat bench of 100k instances and wide params" {
    try skip();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, "schemify 1 shbench\n\n");
    for (0..100_000) |i| try s.print(
        a,
        "inst {s} ./res\n  at 0 {s} R0\n  name R{d}\n  R {d}\n",
        .{ &common.id(i + 1), try c(a, @as(i64, @intCast(i)) * 20_000), i, i % 7 + 1 },
    );
    var pr = try common.Proj.init(&.{ .{ "res.shprim", el.RES }, .{ "tb.shbench", s.items } });
    defer pr.deinit();
    const t = now();
    var e = try elab.elaborate(gpa, &pr.p, pr.hs.items[1], .{}, values.no_funcs);
    const dt = ms(t);
    defer e.deinit(gpa);
    try testing.expectEqual(@as(u64, 100_000), try e.flatLeaves(gpa, e.top));
    std.debug.print("PERF elab.flat_100k_ms {d:.3}\n", .{dt});
    var wide: std.ArrayList(u8) = .empty;
    try wide.appendSlice(
        a,
        "schemify 1 shprim\n\npin A inout 0 0\npin B inout 0 20\n\nimpl spice spice\n" ++
            "  format spice \"R{name} {A} {B} 1\"\n\n",
    );
    for (0..64) |k| try wide.print(a, "param p{d} 1\n", .{k});
    var w: std.ArrayList(u8) = .empty;
    try w.appendSlice(a, "schemify 1 shbench\n\n");
    for (0..10_000) |i| {
        try w.print(
            a,
            "inst {s} ./wide\n  at 0 {s} R0\n  name R{d}\n",
            .{ &common.id(i + 1), try c(a, @as(i64, @intCast(i)) * 20_000), i },
        );
        for (0..64) |k| try w.print(a, "  p{d} {d}\n", .{ k, (i + k) % 9 + 1 });
    }
    try w.appendSlice(a, "\nconfig c\n");
    for (0..10_000) |i| try w.print(a, "  inst /R{d} spice\n", .{i});
    var pw = try common.Proj.init(&.{ .{ "wide.shprim", wide.items }, .{ "tb.shbench", w.items } });
    defer pw.deinit();
    const t2 = now();
    var ew = try elab.elaborate(gpa, &pw.p, pw.hs.items[1], .{ .config = "c" }, values.no_funcs);
    const dw = ms(t2);
    defer ew.deinit(gpa);
    try testing.expectEqual(@as(u64, 10_000), try ew.flatLeaves(gpa, ew.top));
    try testing.expectEqual(@as(usize, 0), ew.violations.count(.W037));
    std.debug.print("PERF elab.wide_10k_ms {d:.3}\n", .{dw});
    try testing.expect(dw < 5000);
}
