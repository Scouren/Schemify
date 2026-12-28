//! Goldens for the camera (tests/fixtures/canvas/PROVENANCE, `camera.bin`): every method over edge
//! cameras, views (empty, inverted, fractional), `i32` extremes, far zooms, and the saturating
//! casts over NaN, infinities, the type bounds and fractions. Each record is compared bit for bit.

const std = @import("std");
const assert = std.debug.assert;

const cam = @import("camera.zig");
const Camera = cam.Camera;

const RECORD = 4 + 14 * 8;

fn f64At(b: []const u8, at: usize) f64 {
    assert(at + 8 <= b.len);
    return @bitCast(std.mem.readInt(u64, b[at..][0..8], .little));
}

fn int(x: f64) i32 {
    assert(@trunc(x) == x);
    return @intFromFloat(x);
}

fn run(op: u32, c0: Camera, v: cam.Rect, a: [4]f64) [3]f64 {
    var c = c0;
    switch (op) {
        0 => {
            const s = c.toScreen(v, int(a[0]), int(a[1]));
            return .{ s[0], s[1], 0 };
        },
        1 => {
            const o = c.origin(v);
            return .{ o[0], o[1], 0 };
        },
        2 => {
            const w = c.toWorld(v, a[0], a[1]);
            return .{ w[0], w[1], 0 };
        },
        3 => c.zoomAt(v, a[0], a[1], a[2]),
        4 => c.pan(a[0], a[1]),
        5 => c.fit(v, .{ int(a[0]), int(a[1]), int(a[2]), int(a[3]) }),
        6 => {
            const x = a[0];
            const r = .{ cam.satI32(x), cam.satU32(x), cam.satI64(x) };
            return .{ @floatFromInt(r[0]), @floatFromInt(r[1]), @floatFromInt(r[2]) };
        },
        else => unreachable,
    }
    return .{ c.cx, c.cy, c.scale };
}

test "camera and saturating casts equal the goldens" {
    const gpa = std.testing.allocator;
    const cwd = std.Io.Dir.cwd();
    const path = "tests/fixtures/canvas/camera.bin";
    const b = try cwd.readFileAlloc(std.testing.io, path, gpa, .limited(1 << 22));
    defer gpa.free(b);
    const n = std.mem.readInt(u32, b[0..4], .little);
    try std.testing.expectEqual(4 + n * RECORD, b.len);
    var ops: [7]u32 = @splat(0);
    for (0..n) |i| {
        const at = 4 + i * RECORD;
        const op = std.mem.readInt(u32, b[at..][0..4], .little);
        var f: [14]f64 = undefined;
        for (&f, 0..) |*x, j| x.* = f64At(b, at + 4 + j * 8);
        const c: Camera = .{ .cx = f[0], .cy = f[1], .scale = f[2] };
        const v: cam.Rect = .{ .x0 = f[3], .y0 = f[4], .x1 = f[5], .y1 = f[6] };
        const got = run(op, c, v, f[7..11].*);
        for (got, f[11..14]) |g, want| {
            const same = @as(u64, @bitCast(g)) == @as(u64, @bitCast(want));
            if (!same) std.debug.print("record {d} op {d}: {e} != {e}\n", .{ i, op, g, want });
            try std.testing.expect(same);
        }
        ops[op] += 1;
    }
    for (ops) |k| try std.testing.expect(k > 0);
}
