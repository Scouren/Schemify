//! libm against the bits (golden/libm.bin): every function over ~20 000 inputs per function (edges,
//! random bit patterns, moderate and wide magnitudes), every bit equal.

const std = @import("std");
const inputs = @import("inputs.zig");
const libm = @import("../libm.zig");

fn ieeeSqrt(x: f64) f64 {
    return @sqrt(x);
}

const unary = [_]struct { []const u8, *const fn (f64) f64 }{
    .{ "sin", libm.sin },     .{ "cos", libm.cos },     .{ "tan", libm.tan },
    .{ "asin", libm.asin },   .{ "acos", libm.acos },   .{ "atan", libm.atan },
    .{ "exp", libm.exp },     .{ "expm1", libm.expm1 }, .{ "log", libm.log },
    .{ "log10", libm.log10 }, .{ "sinh", libm.sinh },   .{ "cosh", libm.cosh },
    .{ "tanh", libm.tanh },   .{ "sqrt", ieeeSqrt },
};

const binary = [_]struct { []const u8, *const fn (f64, f64) f64 }{
    .{ "atan2", libm.atan2 }, .{ "hypot", libm.hypot }, .{ "pow", libm.pow },
};

fn expectBits(name: []const u8, x: f64, y: f64, want: u64, got: f64) !void {
    const g: u64 = @bitCast(got);
    if (g == want) return;
    std.debug.print(
        "{s}({x}, {x}) = {x}, main {x}\n",
        .{ name, @as(u64, @bitCast(x)), @as(u64, @bitCast(y)), g, want },
    );
    return error.TestExpectedEqual;
}

test "libm is bit-identical to the goldens" {
    const gpa = std.testing.allocator;
    const blob = try inputs.fixture(gpa, "golden/libm.bin");
    defer gpa.free(blob);
    var r: inputs.Reader = .{ .b = blob };
    for (unary, 0..) |u, k| {
        const xs = try inputs.unaryInputs(gpa, k + 1);
        defer gpa.free(xs);
        var h = inputs.fnv0;
        for (xs) |x| h = inputs.fnvF64(h, x);
        try std.testing.expectEqual(@as(u32, @intCast(xs.len)), r.u32_());
        try std.testing.expectEqual(h, r.u64_());
        for (xs) |x| try expectBits(u[0], x, 0, r.u64_(), u[1](x));
    }
    for (binary, 0..) |b, k| {
        const xs = try inputs.binaryInputs(gpa, k + 101);
        defer gpa.free(xs);
        var h = inputs.fnv0;
        for (xs) |p| h = inputs.fnvF64(inputs.fnvF64(h, p[0]), p[1]);
        try std.testing.expectEqual(@as(u32, @intCast(xs.len)), r.u32_());
        try std.testing.expectEqual(h, r.u64_());
        for (xs) |p| try expectBits(b[0], p[0], p[1], r.u64_(), b[1](p[0], p[1]));
    }
    const xs = try inputs.unaryInputs(gpa, 201);
    defer gpa.free(xs);
    var sm: inputs.Sm = .{ .s = 202 };
    var h = inputs.fnv0;
    for (xs) |x| h = inputs.fnvF64(h, x);
    try std.testing.expectEqual(@as(u32, @intCast(xs.len)), r.u32_());
    try std.testing.expectEqual(h, r.u64_());
    for (xs) |x| {
        const n: i32 = @as(i32, @intCast(sm.next() % 2200)) - 1100;
        try expectBits("scalbn", x, @floatFromInt(n), r.u64_(), libm.scalbn(x, n));
    }
    try std.testing.expectEqual(blob.len, r.at);
}
