//! Hot-path budget: a ~25-node scalar expression evaluated 1M times in < 200 ms. Timed only in
//! ReleaseFast (skipped in other modes): `zig build test -- entity.expr. -Doptimize=ReleaseFast`.
//! Prints `PERF expr.scalar_eval_1m_ms <ms>`; a missed budget fails the test.

const std = @import("std");
const builtin = @import("builtin");
const expr = @import("../expr.zig");
const util = @import("util.zig");

const budget_ms = 200.0;

test "1M scalar evaluations stay under 200 ms (ReleaseFast)" {
    if (builtin.mode != .fast) return error.SkipZigTest;
    const io = std.testing.io;
    const c = try util.Ctx.init();
    defer c.deinit();
    const src = "w * l * 2 + (a - b) / c + sqrt(x * x + y * y) - min(a, b) * 1.5k";
    const p = try c.compile(src, .scalar);
    try std.testing.expectEqual(@as(usize, 7), p.identCount());
    var inputs = [_]expr.Value{
        .{ .num = 1e-6 }, .{ .num = 0.15e-6 }, .{ .num = 3.0 }, .{ .num = 1.0 },
        .{ .num = 2.0 },  .{ .num = 0.3 },     .{ .num = 0.4 },
    };
    var acc: f64 = 0;
    const t0 = std.Io.Timestamp.now(io, .awake);
    for (0..1_000_000) |i| {
        inputs[0] = .{ .num = 1e-6 + @as(f64, @floatFromInt(i)) * 1e-12 };
        std.mem.doNotOptimizeAway(&inputs); // the optimizer cannot see the inputs
        const v = try p.eval(&inputs, &c.s, &c.d);
        acc += v.num;
    }
    const ns = t0.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds();
    std.mem.doNotOptimizeAway(acc);
    const ms = @as(f64, @floatFromInt(ns)) / 1e6;
    std.debug.print("PERF expr.scalar_eval_1m_ms {d:.3}\n", .{ms});
    try std.testing.expect(ms < budget_ms);
}
