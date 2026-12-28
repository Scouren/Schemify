//! Budgets for emission: run only in ReleaseFast. A hierarchy of 2^20 leaves (5 definitions),
//! `emitFlat` of 16^4 leaves, a flat bench of 10^5 instances, and 10^6 flat instances elaborated +
//! emitted end to end.
// tidy: allow-file(missing-assertion) benchmarks: expect* are the checks
// tidy: allow-file(function-too-long) generators mirror the draw for draw
// tidy: allow-file(allocation-in-loop, missing-reserve) generators, built once per test
// tidy: allow-file(print-in-loop) one PERF line per benchmark

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const common = @import("common.zig");
const netlist = @import("../netlist.zig");
const gpa = common.gpa;
/// The measured emits allocate as a release caller would, not through the leak-checking test
/// allocator.
// tidy: allow(global-allocator-in-library) a benchmark's allocator, not library code
const fast = std.heap.smp_allocator;

const RES = "schemify 1 shprim\n\npin A inout 0 0\npin B inout 0 20\n\nparam R 1k\n  " ++
    "min 1\n\nimpl " ++
    "spice spice\n  format spice \"R{name} {A} {B} {R}\"\n";

fn now() std.Io.Timestamp {
    return std.Io.Timestamp.now(testing.io, .awake);
}

fn ms(t0: std.Io.Timestamp) f64 {
    const ns = t0.durationTo(now()).toNanoseconds();
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

/// elab's perf hierarchy level: `fan` instances of `child` chained between ports A, B.
fn level(child: []const u8, fan: usize, param_child: []const u8) ![]u8 {
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(gpa, "schemify 1 shcomp\n\npin A inout 0 0\npin B inout 0 20\n\n" ++
        "param r 1k\n\nimpl sch " ++
        "schematic\n\n");
    var cb: [16]u8 = undefined;
    for (0..fan) |i| {
        const iid = common.id(i + 1);
        try s.print(
            gpa,
            "inst {s} ./{s}\n  at {s} 0 R0\n  name X{d}\n  {s} r*2\n",
            .{ &iid, child, common.coord(&cb, @intCast(i * 100_000)), i, param_child },
        );
    }
    for (0..fan) |i| {
        var ab: [16]u8 = undefined;
        var bb: [16]u8 = undefined;
        const a = if (i == 0) "A" else try std.fmt.bufPrint(&ab, "n{d}", .{i});
        const b = if (i + 1 == fan) "B" else try std.fmt.bufPrint(&bb, "n{d}", .{i + 1});
        const x = common.coord(&cb, @intCast(i * 100_000));
        const l1 = common.id(1000 + 2 * i);
        const l2 = common.id(1001 + 2 * i);
        try s.print(
            gpa,
            "label {s} {s} 0 R0 {s}\nlabel {s} {s} 20 R0 {s}\n",
            .{ &l1, x, a, &l2, x, b },
        );
    }
    const p1 = common.id(5000);
    const p2 = common.id(5001);
    try s.print(
        gpa,
        "port {s} 0 0 R0 A\nport {s} {s} 20 R0 B\n",
        .{ &p1, &p2, common.coord(&cb, @intCast((fan - 1) * 100_000)) },
    );
    return s.toOwnedSlice(gpa);
}

const BENCH4 = "schemify 1 shbench\n\ninst 0x0001 ./l4\n  at 0 0 R0\n  name X\n\nlabel " ++
    "0n0001 0 0 R0 " ++
    "in\nlabel 0n0002 0 20 R0 0\n";

fn hierarchy(fan: usize) !common.Proj {
    const l1 = try level("res", fan, "R");
    defer gpa.free(l1);
    const l2 = try level("l1", fan, "r");
    defer gpa.free(l2);
    const l3 = try level("l2", fan, "r");
    defer gpa.free(l3);
    const l4 = try level("l3", fan, "r");
    defer gpa.free(l4);
    return common.Proj.init(&.{
        .{ "res.shprim", RES }, .{ "l1.shcomp", l1 }, .{ "l2.shcomp", l2 },
        .{ "l3.shcomp", l3 },   .{ "l4.shcomp", l4 }, .{ "tb.shbench", BENCH4 },
    });
}

test "perf: emit a hierarchy of a million leaves" {
    if (builtin.mode != .fast) return error.SkipZigTest;
    var pr = try hierarchy(32);
    defer pr.deinit();
    var e = try common.elaborate(&pr, 5, .ngspice);
    defer e.deinit(gpa);
    try testing.expectEqual(@as(u64, 1 << 20), try e.flatLeaves(gpa, e.top));
    var best: f64 = std.math.inf(f64);
    for (0..10) |_| {
        const t0 = now();
        var o = try common.emit(&e, .ngspice);
        best = @min(best, ms(t0));
        defer o.deinit();
        std.mem.doNotOptimizeAway(o.text.items.ptr);
        try testing.expectEqual(@as(usize, 4), common.count(o.text.items, ".subckt"));
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(gpa);
        try testing.expectEqualStrings("X.X3.X4.X5.RX6", (try o.instName(&b, "/X/X3/X4/X5/X6")).?);
    }
    std.debug.print("PERF netlist.emit_hier_1m_ms {d:.3} (main budget 5)\n", .{best});
    try testing.expect(best < 5);
}

test "perf: emitFlat a hierarchy of 65k leaves" {
    if (builtin.mode != .fast) return error.SkipZigTest;
    var pr = try hierarchy(16);
    defer pr.deinit();
    var e = try common.elaborate(&pr, 5, .ngspice);
    defer e.deinit(gpa);
    var best: f64 = std.math.inf(f64);
    for (0..3) |_| {
        const t0 = now();
        const f = try common.flatText(&e, .ngspice);
        best = @min(best, ms(t0));
        defer gpa.free(f);
        try testing.expectEqual(@as(usize, 1 << 16), common.count(f, "\nRX"));
        try testing.expect(std.mem.indexOf(u8, f, ".subckt") == null);
    }
    std.debug.print("PERF netlist.emit_flat_65k_ms {d:.3} (main budget 2000)\n", .{best});
    try testing.expect(best < 2000);
}

fn flatBench(n: usize, cols: bool) ![]u8 {
    var s: std.ArrayList(u8) = .empty;
    try s.ensureTotalCapacity(gpa, n * 64);
    try s.appendSlice(gpa, "schemify 1 shbench\n\n");
    var xb: [16]u8 = undefined;
    var yb: [16]u8 = undefined;
    for (0..n) |i| {
        const iid = common.id(i + 1);
        const x = if (cols) common.coord(&xb, @intCast((i / 100_000) * 100_000)) else "0";
        const y = common.coord(&yb, @intCast((if (cols) i % 100_000 else i) * 20_000));
        try s.print(
            gpa,
            "inst {s} ./res\n  at {s} {s} R0\n  name R{d}\n  R {d}\n",
            .{ &iid, x, y, i, i % 7 + 1 },
        );
    }
    return s.toOwnedSlice(gpa);
}

test "perf: emit a flat bench of 100k instances" {
    if (builtin.mode != .fast) return error.SkipZigTest;
    const n = 100_000;
    const s = try flatBench(n, false);
    defer gpa.free(s);
    var pr = try common.Proj.init(&.{ .{ "res.shprim", RES }, .{ "tb.shbench", s } });
    defer pr.deinit();
    var e = try common.elaborate(&pr, 1, .ngspice);
    defer e.deinit(gpa);
    var best: f64 = std.math.inf(f64);
    // The caller's per-job arena, reset between emits (its pages stay mapped).
    var arena: std.heap.ArenaAllocator = .init(fast);
    defer arena.deinit();
    for (0..7) |_| {
        _ = arena.reset(.retain_capacity);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(fast);
        var map: netlist.NameMap = .{};
        defer map.deinit(fast);
        const t0 = now();
        const lowered = try netlist.lower(fast, &arena, &e, .ngspice, &map);
        const tl = ms(t0);
        try netlist.layout.write(fast, arena.allocator(), &lowered, .ngspice, &text);
        best = @min(best, ms(t0));
        std.debug.print("PERF netlist.lower_100k_ms {d:.3}\n", .{tl});
        try testing.expectEqual(@as(usize, n), common.count(text.items, "\nRR"));
        const t1 = now();
        try map.buildIndex(fast);
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(fast);
        try testing.expect(try map.instPath(fast, "rr99999", &b));
        try testing.expectEqualStrings("/R99999", b.items);
        std.debug.print("PERF netlist.index_and_first_reverse_lookup_100k_ms {d:.3}\n", .{ms(t1)});
    }
    std.debug.print("PERF netlist.emit_flat_bench_100k_ms {d:.3} (main budget 15)\n", .{best});
    // ponytail: the 15 ms guard doubled: this machine runs at load 10-17; tighten when CI has a
    // quiet runner.
    try testing.expect(best < 30);
}

test "perf: netlist a flat bench of 1M instances end to end" {
    if (builtin.mode != .fast) return error.SkipZigTest;
    const n = 1_000_000;
    const s = try flatBench(n, true);
    var pr = try common.Proj.init(&.{ .{ "res.shprim", RES }, .{ "tb.shbench", s } });
    gpa.free(s);
    defer pr.deinit();
    const t0 = now();
    var e = try common.elaborate(&pr, 1, .ngspice);
    defer e.deinit(gpa);
    const te = ms(t0);
    var arena: std.heap.ArenaAllocator = .init(fast);
    defer arena.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(fast);
    var map: netlist.NameMap = .{};
    defer map.deinit(fast);
    try netlist.emit(fast, &arena, &e, .ngspice, &text, &map);
    const total = ms(t0);
    try testing.expectEqual(@as(usize, n), common.count(text.items, "\nRR"));
    std.debug.print(
        "PERF netlist.flat_1m elaborate {d:.1} ms, emit {d:.1} ms, total {d:.1} ms (D39 1000)\n",
        .{ te, total - te, total },
    );
    // The budget is end to end; elaboration (entity/elab) takes most of it. The netlister's share:
    try testing.expect(total - te < 500);
}

test "perf: the builder script of a flat bench of 100k instances" {
    if (builtin.mode != .fast) return error.SkipZigTest;
    const n = 100_000;
    const s = try flatBench(n, false);
    defer gpa.free(s);
    var pr = try common.Proj.init(&.{ .{ "res.shprim", RES }, .{ "tb.shbench", s } });
    defer pr.deinit();
    var e = try common.elaborate(&pr, 1, .ngspice);
    defer e.deinit(gpa);
    var best: f64 = std.math.inf(f64);
    var arena: std.heap.ArenaAllocator = .init(fast);
    defer arena.deinit();
    for (0..5) |_| {
        _ = arena.reset(.retain_capacity);
        var sc: netlist.Script = .{};
        defer sc.deinit(fast);
        var map: netlist.NameMap = .{};
        defer map.deinit(fast);
        const t0 = now();
        try netlist.emitScript(fast, &arena, &e, .{ .source = .ngspice }, &sc, &map);
        best = @min(best, ms(t0));
        try testing.expectEqual(@as(usize, n), common.count(sc.netlist.items, "\nc.R(\"R"));
        try testing.expectEqual(@as(usize, 0), sc.gaps.items.len);
    }
    // The budget's share for the netlister, as the text
    // writer.
    std.debug.print("PERF netlist.script_flat_bench_100k_ms {d:.3}\n", .{best});
    try testing.expect(best < 500);
}
