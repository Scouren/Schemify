//! `steps(x, b0, y0, …, bn)`, the measured step table; oracle: a linear scan over the same table
//! (the proptest as a seeded loop, 256 cases).

const std = @import("std");
const expr = @import("../expr.zig");
const u = @import("util.zig");

const Code = expr.Code;

fn scan(bounds: []const f64, vals: []const f64, x: f64) ?f64 {
    const last = bounds[bounds.len - 1];
    if (x == last) return vals[vals.len - 1];
    for (0..vals.len) |k| if (bounds[k] <= x and x < bounds[k + 1]) return vals[k];
    return null;
}

test "a non-monotonic table reads back per segment" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const t = "steps(l, 10n, 50n, 12n, 40n, 15n, 60n, 30n, 55n, 50n)";
    const cases = [_][2]f64{ .{ 10e-9, 50e-9 }, .{
        11.9e-9,
        50e-9,
    }, .{ 12e-9, 40e-9 }, .{ 15e-9, 60e-9 }, .{ 30e-9, 55e-9 }, .{ 50e-9, 55e-9 } };
    for (cases) |k| try u.expectValue(u.num(k[1]), try c.evalWith(t, &.{.{ "l", u.num(k[0]) }}));
    const l = 30e-9 * (1.0 - 1e-15);
    try u.expectValue(u.num(55e-9), try c.evalWith(t, &.{.{ "l", u.num(l) }}));
    for ([_]f64{ 9e-9, 50.5e-9, 1e-6 }) |x| {
        try std.testing.expectError(error.Expr, c.evalWith(t, &.{.{ "l", u.num(x) }}));
        try std.testing.expectEqual(Code.X010, c.d.code);
    }
}

test "malformed tables are refused" {
    const c = try u.Ctx.init();
    defer c.deinit();
    try std.testing.expectEqual(Code.X008, try c.code("steps(1, 0, 5, 2, 6)"));
    try std.testing.expectEqual(Code.X008, try c.code("steps(1, 0, 5)"));
    try std.testing.expectEqual(Code.X003, try c.code("steps(1, 2, 5, 2)"));
    try std.testing.expectEqual(Code.X003, try c.code("steps(1, 0, \"a\", 2)"));
    try u.expectValue(u.int(5), try c.eval("steps(1, 0, 5, 2)"));
}

test "steps agrees with a scan" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const a = c.a();
    var rng = std.Random.DefaultPrng.init(0x5eed_0005);
    const r = rng.random();
    for (0..256) |_| {
        var set: [1000]bool = @splat(false);
        const want_n = r.intRangeLessThan(usize, 2, 12);
        var n: usize = 0;
        while (n < want_n) {
            const b = r.uintLessThan(usize, 1000);
            if (!set[b]) n += 1;
            set[b] = true;
        }
        var bounds: [12]f64 = undefined;
        var nb: usize = 0;
        for (set, 0..) |on, b| if (on) {
            bounds[nb] = @as(f64, @floatFromInt(b)) * 1e-9;
            nb += 1;
        };
        var vals: [11]f64 = undefined;
        for (vals[0 .. nb - 1]) |*v| v.* = @as(
            f64,
            @floatFromInt(r.intRangeLessThan(i32, -1000, 1000)),
        ) * 1e-9;
        const x = @as(f64, @floatFromInt(r.intRangeLessThan(i32, -10, 1010))) * 1e-9;
        var src: std.ArrayList(u8) = .empty;
        try src.appendSlice(a, "steps(x");
        for (bounds[0 .. nb - 1], vals[0 .. nb - 1]) |b, v| try src.print(
            a,
            ", {e}, {e}",
            .{ b, v },
        );
        try src.print(a, ", {e})", .{bounds[nb - 1]});
        const got = c.evalWith(src.items, &.{.{ "x", u.num(x) }});
        if (scan(bounds[0..nb], vals[0 .. nb - 1], x)) |want| {
            try u.expectValue(u.num(want), try got);
        } else {
            try std.testing.expectError(error.Expr, got);
            try std.testing.expectEqual(Code.X010, c.d.code);
        }
    }
}
