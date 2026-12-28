//! Budgets: open a 100k-object `.shcomp` in ≤ 200 ms and save it in ≤ 200 ms; a stage's preview
//! + diff (1% of the objects moved) in one 60 Hz frame, ≤ 16.7 ms. Best of 5, timed only in
//! ReleaseFast (skipped otherwise): `zig build test -- entity.doc. -Doptimize=ReleaseFast`. Prints
//! `PERF doc.<key>_100k_ms <ms>`; a missed budget fails the test.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../../format/format.zig");
const doc = @import("../doc.zig");
const common = @import("common.zig");
const Project = doc.project.Project;
const Op = doc.Op;
const gpa = common.gpa;

/// The synthetic mix: 35% instances (name + 5 params), 45% wires, 12% labels, 8% texts.
fn design(a: Allocator, n: usize, seed: u64) ![]u8 {
    var rng: common.Mix = .{ .s = seed };
    const side: u64 = @as(u64, @intFromFloat(@sqrt(@as(f64, @floatFromInt(n))) * 15.0)) + 1;
    var d = try format.Document.init(a, .shcomp);
    _ = try d.beginRecord(a, .impl);
    try d.pushField(a, "sch");
    try d.pushField(a, "schematic");
    var buf: [64]u8 = undefined;
    for (0..n) |i| {
        // An odd multiplier is a bijection mod 2^30: unique, scattered ids.
        const alphabet = "0123456789abcdefghjkmnpqrstvwxyz";
        const v = (@as(u64, i) *% 0x9e37_79b1) & ((1 << 30) - 1);
        var id: [6]u8 = undefined;
        for (&id, 0..) |*c, k| c.* = alphabet[@intCast((v >> @intCast(5 * (5 - k))) & 31)];
        switch (i * 100 / n) {
            0...34 => {
                _ = try d.beginRecord(a, .inst);
                try d.pushField(a, &id);
                try d.pushField(a, "sky130:nfet_01v8");
                _ = try d.pushAttr(a, "at");
                try d.pushValueCoord(a, milli(&rng, side));
                try d.pushValueCoord(a, milli(&rng, side));
                try d.pushValue(a, "R90");
                _ = try d.pushAttr(a, "name");
                try d.pushValue(a, try std.fmt.bufPrint(&buf, "M{d}", .{i}));
                const params = [_][2][]const u8{
                    .{ "W", "1u" }, .{ "L", "0.18u" },         .{ "nf", "2" },
                    .{ "m", "1" },  .{ "model", "nfet_01v8" },
                };
                for (params) |kv| {
                    _ = try d.pushAttr(a, kv[0]);
                    try d.pushValue(a, kv[1]);
                }
            },
            35...79 => {
                _ = try d.beginRecord(a, .wire);
                try d.pushField(a, &id);
                const x = milli(&rng, side);
                const y = milli(&rng, side);
                try d.pushFieldCoord(a, x);
                try d.pushFieldCoord(a, y);
                try d.pushFieldCoord(a, x + 100_000);
                try d.pushFieldCoord(a, y);
            },
            80...91 => {
                _ = try d.beginRecord(a, .label);
                try d.pushField(a, &id);
                try d.pushFieldCoord(a, milli(&rng, side));
                try d.pushFieldCoord(a, milli(&rng, side));
                try d.pushField(a, "R0");
                try d.pushField(a, try std.fmt.bufPrint(&buf, "net{d}", .{i % 997}));
            },
            else => {
                _ = try d.beginRecord(a, .text);
                try d.pushField(a, &id);
                try d.pushFieldCoord(a, milli(&rng, side));
                try d.pushFieldCoord(a, milli(&rng, side));
                try d.pushField(a, "R0");
                try d.pushField(a, "bias for stage");
            },
        }
    }
    assert(d.recordCount() == n + 2); // the header, the impl, n objects
    return format.write(a, &d);
}

/// A grid coordinate in milli-units, centred on 0.
fn milli(rng: *common.Mix, side: u64) i32 {
    const k: i32 = @intCast(rng.below(side));
    return (k - @as(i32, @intCast(side / 2))) * 10_000;
}

fn now() std.Io.Timestamp {
    return std.Io.Timestamp.now(std.testing.io, .awake);
}

fn ms(t0: std.Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(t0.durationTo(now()).toNanoseconds())) / 1e6;
}

test "100k objects open and save within 200 ms (ReleaseFast)" {
    if (builtin.mode != .fast) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const text = try design(arena.allocator(), 100_000, 1);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try Project.init(gpa, null, null, 1, &diags);
    defer p.deinit(gpa);
    var load: f64 = std.math.inf(f64);
    var save: f64 = std.math.inf(f64);
    for (0..5) |_| {
        std.mem.doNotOptimizeAway(text.ptr); // the optimizer cannot see the bytes
        const t0 = now();
        const o = try p.open(gpa, "", "big.shcomp", text, null, &diags);
        load = @min(load, ms(t0));
        gpa.free(o.diags);
        const t1 = now();
        const canon = try p.doc(o.handle).?.canonical(gpa);
        save = @min(save, ms(t1));
        std.mem.doNotOptimizeAway(canon.len);
        try std.testing.expectEqualStrings(text, canon); // the design round-trips
        gpa.free(canon);
        _ = try p.close(gpa, o.handle);
    }
    std.debug.print("PERF doc.open_100k_ms {d:.3}\n", .{load});
    std.debug.print("PERF doc.save_100k_ms {d:.3}\n", .{save});
    try std.testing.expect(load < 200.0);
    try std.testing.expect(save < 200.0);
}

test "a 100k-object stage preview and diff fit one frame (ReleaseFast)" {
    if (builtin.mode != .fast) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const text = try design(ar, 100_000, 1);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try Project.init(gpa, null, null, 1, &diags);
    defer p.deinit(gpa);
    const o = try p.open(gpa, "", "big.shcomp", text, null, &diags);
    gpa.free(o.diags);
    const h = o.handle;
    const d = p.doc(h).?;
    var ops: std.ArrayList(Op) = .empty;
    const ids = d.instances.items(.id);
    var i: usize = 0;
    while (i < ids.len) : (i += 35) {
        const values = try ar.alloc([]const u8, 3);
        values[0] = "10";
        values[1] = "20";
        values[2] = "R0";
        try ops.append(ar, .{ .set_attr = .{
            .target = .{ .kind = .inst, .key = try ids[i].dupe(ar, &d.strings) },
            .key = "at",
            .values = values,
        } });
    }
    const moved = ops.items.len;
    const out = try common.runOn(&p, ar, h, .{ .tx = .{
        .label = "move",
        .mode = .stage,
        .ops = ops.items,
    } });
    const id = out.staged;
    var best: f64 = std.math.inf(f64);
    for (0..5) |_| {
        const t0 = now();
        var pd = (try p.previewDiff(gpa, ar, h, id)).ok;
        const t = ms(t0);
        best = @min(best, t);
        try std.testing.expectEqual(moved, pd.diff.len()); // one row per moved instance
        pd.diff.deinit(gpa);
        pd.doc.deinit(gpa);
    }
    std.debug.print("PERF doc.stage_diff_100k_ms {d:.3}\n", .{best});
    try std.testing.expect(best < 16.7);
}
