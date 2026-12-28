//! Budgets: parse 100k objects < 100 ms, plus write, merge3 and the pathological 20k colliding
//! adds. Timed only in ReleaseFast; prints `PERF format.*_ms` lines. Run:
//! `zig build test -- entity.format. -Doptimize=ReleaseFast`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const format = @import("../format.zig");
const common = @import("common.zig");

/// The allocator a release build would use (testing.allocator adds leak tracking).
const gpa = std.heap.smp_allocator;
const Rng = common.Rng;
/// fnv1a64 of the `design(100_000, 1)` text (6 312 923 bytes).
const HASH_100K: u64 = 0xf37b0f4a6f2bf427;

/// The synthetic mix: 35% instances (name + 5 params), 45% wires, 12% labels, 8% texts.
fn design(ar: Allocator, n: usize, seed: u64) ![]const u8 {
    var rng: Rng = .init(seed);
    var ids: common.Set = .empty;
    const side: u64 = @as(u64, @intFromFloat(@sqrt(@as(f64, @floatFromInt(n))) * 15.0)) + 1;
    const half: i32 = @intCast(side / 2);
    var d = try format.Document.init(ar, .shbench);
    for (0..n) |i| {
        const id = try common.newId(ar, &rng, &ids);
        const grid = struct {
            fn f(r: *Rng, s: u64, h: i32) i32 {
                return (@as(i32, @intCast(r.below(s))) - h) * 10_000;
            }
        }.f;
        switch (i * 100 / n) {
            0...34 => {
                _ = try d.beginRecord(ar, .inst);
                try d.pushField(ar, id);
                try d.pushField(ar, "sky130:nfet_01v8");
                _ = try d.pushAttr(ar, "at");
                try d.pushValueCoord(ar, grid(&rng, side, half));
                try d.pushValueCoord(ar, grid(&rng, side, half));
                try d.pushValue(ar, "R90");
                _ = try d.pushAttr(ar, "name");
                try d.pushValue(ar, try std.fmt.allocPrint(ar, "M{d}", .{i}));
                const params = [_][2][]const u8{
                    .{ "W", "1u" }, .{ "L", "0.18u" },         .{ "nf", "2" },
                    .{ "m", "1" },  .{ "model", "nfet_01v8" },
                };
                for (params) |kv| {
                    _ = try d.pushAttr(ar, kv[0]);
                    try d.pushValue(ar, kv[1]);
                }
            },
            35...79 => {
                _ = try d.beginRecord(ar, .wire);
                try d.pushField(ar, id);
                const x = grid(&rng, side, half);
                const y = grid(&rng, side, half);
                for ([_]i32{ x, y, x + 100_000, y }) |c| try d.pushFieldCoord(ar, c);
            },
            80...91 => {
                _ = try d.beginRecord(ar, .label);
                try d.pushField(ar, id);
                try d.pushFieldCoord(ar, grid(&rng, side, half));
                try d.pushFieldCoord(ar, grid(&rng, side, half));
                try d.pushField(ar, "R0");
                try d.pushField(ar, try std.fmt.allocPrint(ar, "net{d}", .{i % 997}));
            },
            else => {
                _ = try d.beginRecord(ar, .text);
                try d.pushField(ar, id);
                try d.pushFieldCoord(ar, grid(&rng, side, half));
                try d.pushFieldCoord(ar, grid(&rng, side, half));
                try d.pushField(ar, "R0");
                const long = "see \"spec\" rev\nsecond line";
                const label = if (i % 25 == 0) long else "bias for stage";
                try d.pushField(ar, label);
            },
        }
    }
    return common.written(ar, &d);
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

fn now() std.Io.Timestamp {
    return std.Io.Timestamp.now(std.testing.io, .awake);
}

fn elapsed(t: std.Io.Timestamp) u64 {
    return @intCast(t.durationTo(now()).toNanoseconds());
}

test "parse 100k objects within budget" {
    if (builtin.mode != .fast) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const t = try design(ar, 100_000, 1);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    var best: [3]u64 = @splat(std.math.maxInt(u64));
    var doc = try format.parse(gpa, t, &diags);
    defer doc.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 100_001), doc.recordCount());
    // fnv1a64 of the design(100_000, 1): the generator is the same.
    try std.testing.expectEqual(@as(u64, HASH_100K), format.fnv1a64(format.FNV_OFFSET, t));
    for (0..5) |_| {
        const t0 = now();
        var d = try format.parse(gpa, t, &diags);
        std.mem.doNotOptimizeAway(d.recordCount());
        best[0] = @min(best[0], elapsed(t0));
        d.deinit(gpa);
        const t1 = now();
        const w = try format.write(gpa, &doc);
        std.mem.doNotOptimizeAway(w.len);
        best[1] = @min(best[1], elapsed(t1));
        gpa.free(w);
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    for (0..3) |_| {
        out.clearRetainingCapacity();
        const t2 = now();
        std.mem.doNotOptimizeAway(try format.merge3(gpa, &doc, &doc, &doc, &out));
        best[2] = @min(best[2], elapsed(t2));
    }
    std.debug.print("PERF format.parse_100k_ms {d:.3}\nPERF format.write_100k_ms {d:.3}\n" ++
        "PERF format.merge3_100k_ms {d:.3}\n", .{ ms(best[0]), ms(best[1]), ms(best[2]) });
    try std.testing.expect(best[0] < 100 * std.time.ns_per_ms);
}

test "merge3 of 20k colliding adds" {
    if (builtin.mode != .fast) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    var rng: Rng = .init(9);
    var used: common.Set = .empty;
    const ids = try ar.alloc([]const u8, 20_000);
    for (ids) |*id| id.* = try common.newId(ar, &rng, &used);
    var sides: [2]format.Document = undefined;
    for (&sides, [_]i32{ 0, 20_000 }) |*d, x| {
        d.* = try format.Document.init(ar, .shbench);
        for (ids) |id| {
            _ = try d.beginRecord(ar, .wire);
            try d.pushField(ar, id);
            for ([_]i32{ x, 0, x + 10_000, 0 }) |c| try d.pushFieldCoord(ar, c);
        }
    }
    var o = try format.Document.init(ar, .shbench);
    var best: u64 = std.math.maxInt(u64);
    var out: std.ArrayList(u8) = .empty;
    for (0..3) |_| {
        out.clearRetainingCapacity();
        const t0 = now();
        const conflicts = try format.merge3(ar, &o, &sides[0], &sides[1], &out);
        try std.testing.expectEqual(@as(u32, 0), conflicts);
        best = @min(best, elapsed(t0));
    }
    var back = try common.parsed(ar, out.items);
    try std.testing.expectEqual(@as(u32, 40_001), back.recordCount());
    std.debug.print("PERF format.merge3_colliding_20k_ms {d:.3}\n", .{ms(best)});
    try std.testing.expect(best < 2 * std.time.ns_per_s);
}
