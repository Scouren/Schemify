//! Deterministic golden inputs, mirrored line for line from the throwaway Rust oracle
//! (tests/fixtures/expr/golden/PROVENANCE), plus the fixture reader. Test-only: reads files through
//! `std.testing.io`.
// tidy: allow-file(allocation-in-loop) test data generation, sized per case
// tidy: allow-file(missing-reserve) test data generation, sized per case

const std = @import("std");
const assert = std.debug.assert;

/// splitmix64.
pub const Sm = struct {
    s: u64,

    /// The next 64 random bits.
    pub fn next(r: *Sm) u64 {
        r.s +%= 0x9e3779b97f4a7c15;
        var z = r.s;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    /// Uniform in [-1, 1).
    pub fn unit(r: *Sm) f64 {
        const m: f64 = @floatFromInt(r.next() >> 11);
        return m / 9007199254740992.0 * 2.0 - 1.0;
    }
};

/// 2^e for a normal exponent.
fn pow2(e: i32) f64 {
    assert(e >= -1022);
    assert(e <= 1023);
    return @bitCast(@as(u64, @intCast(1023 + e)) << 52);
}

/// FNV-1a 64 over `bytes`, continuing from `h`.
pub fn fnv(h: u64, bytes: []const u8) u64 {
    var x = h;
    for (bytes) |b| {
        x ^= b;
        x *%= 0x100000001b3;
    }
    return x;
}

/// FNV-1a offset basis.
pub const fnv0: u64 = 0xcbf29ce484222325;

/// FNV-1a of an f64's little-endian bits.
pub fn fnvF64(h: u64, x: f64) u64 {
    const b: u64 = @bitCast(x);
    return fnv(h, std.mem.asBytes(&std.mem.nativeToLittle(u64, b)));
}

fn bitsUp(x: f64, d: i64) f64 {
    const b: u64 = @bitCast(x);
    return @bitCast(@as(u64, @bitCast(@as(i64, @bitCast(b)) + d)));
}

/// Edge values of the libm goldens.
pub fn edges(gpa: std.mem.Allocator) ![]f64 {
    assert(std.math.isNan(std.math.nan(f64)));
    const pi4 = std.math.pi / 4.0;
    const pi2 = std.math.pi / 2.0;
    const base = [_]f64{
        0.0,                    std.math.inf(f64),     std.math.nan(f64),
        std.math.floatMin(f64), @bitCast(@as(u64, 1)), @bitCast(@as(u64, 0x000f_ffff_ffff_ffff)),
        std.math.floatMax(f64), 1.0,                   bitsUp(1.0, 1),
        bitsUp(1.0, -1),        0.5,                   2.0,
        3.0,                    10.0,                  0.1,
        1e22,                   1e100,                 1e200,
        1e300,                  pow2(1000),            pow2(1023),
        5e15,                   1e16,                  709.782712893383973096,
        709.79,                 708.39641853226410622, 745.13321910194110842,
        745.2,                  708.0,                 710.0,
        1000.0,                 0.34657359027997264,   1.0397207708399179,
        pow2(-28),              pow2(-27),             pow2(-26),
        pow2(-54),              pow2(-57),             pow2(-1022),
        38.816242111356935,     20.0,                  0.5493,
        0.2554,                 0.999999,              1.000001,
        1e-310,                 0.7071067811865476,    1.4142135623730951,
        0.975,                  0.98,                  0.9999999999999999,
        0.4375,                 0.6875,                1.1875,
        2.4375,                 pow2(66),              pow2(64),
        1.5,                    0.25,                  4.0,
        100.0,                  2.718281828459045,     3.141592653589793,
        1.5707963267948966,     0.6744,                0.6745,
        22.0,                   7.0,
    };
    var v: std.ArrayList(f64) = .empty;
    errdefer v.deinit(gpa);
    try v.appendSlice(gpa, &base);
    var k: i32 = -64;
    while (k <= 64) : (k += 1) try v.append(gpa, @as(f64, @floatFromInt(k)) * pi4);
    const mults = [_]f64{
        @floatFromInt(@as(u64, 1) << 19), @floatFromInt((@as(u64, 1) << 20) - 1),
        @floatFromInt(@as(u64, 1) << 20), @floatFromInt((@as(u64, 1) << 20) + 1),
        @floatFromInt(@as(u64, 1) << 21), @floatFromInt(@as(u64, 1) << 30),
        @floatFromInt(@as(u64, 1) << 40), 3.0,
        5.0,                              6.0,
        7.0,                              9.0,
    };
    for (mults) |m| try v.append(gpa, m * pi2);
    const n = v.items.len;
    for (0..n) |i| {
        const x = v.items[i];
        if (std.math.isFinite(x) and x != 0) {
            try v.append(gpa, bitsUp(x, 1));
            try v.append(gpa, bitsUp(x, -1));
        }
    }
    const n2 = v.items.len;
    for (0..n2) |i| try v.append(gpa, -v.items[i]);
    return v.toOwnedSlice(gpa);
}

/// The unary libm input set for function seed `seed`.
pub fn unaryInputs(gpa: std.mem.Allocator, seed: u64) ![]f64 {
    assert(seed != 0);
    const e = try edges(gpa);
    defer gpa.free(e);
    var v: std.ArrayList(f64) = .empty;
    errdefer v.deinit(gpa);
    try v.appendSlice(gpa, e);
    var r: Sm = .{ .s = seed };
    for (0..8000) |_| try v.append(gpa, @bitCast(r.next()));
    for (0..8000) |_| {
        const m = r.unit();
        const ex: i32 = @as(i32, @intCast(r.next() % 64)) - 32;
        try v.append(gpa, m * pow2(ex));
    }
    for (0..4000) |_| {
        const m = r.unit();
        const ex: i32 = @as(i32, @intCast(r.next() % 2046)) - 1022;
        try v.append(gpa, m * pow2(ex));
    }
    return v.toOwnedSlice(gpa);
}

/// The binary libm input set.
pub fn binaryInputs(gpa: std.mem.Allocator, seed: u64) ![][2]f64 {
    assert(seed != 0);
    const e = try edges(gpa);
    defer gpa.free(e);
    var v: std.ArrayList([2]f64) = .empty;
    errdefer v.deinit(gpa);
    var i: usize = 0;
    while (i < e.len) : (i += 7) {
        var j: usize = 0;
        while (j < e.len) : (j += 7) try v.append(gpa, .{ e[i], e[j] });
    }
    var r: Sm = .{ .s = seed };
    for (0..6000) |_| {
        const a: f64 = @bitCast(r.next());
        const b: f64 = @bitCast(r.next());
        try v.append(gpa, .{ a, b });
    }
    for (0..6000) |_| {
        const m1 = r.unit();
        const e1: i32 = @as(i32, @intCast(r.next() % 64)) - 32;
        const m2 = r.unit();
        const e2: i32 = @as(i32, @intCast(r.next() % 16)) - 8;
        try v.append(gpa, .{ m1 * pow2(e1), m2 * pow2(e2) });
    }
    for (0..3000) |_| {
        const x = r.unit() * 20.0;
        const y: f64 = @floatFromInt(@as(i64, @intCast(r.next() % 61)) - 30);
        try v.append(gpa, .{ x, y });
    }
    for (0..3000) |_| {
        const u = r.unit();
        const x = 1.0 + u * pow2(-@as(i32, @intCast(r.next() % 40)));
        const un = r.unit();
        const y = un * pow2(@as(i32, @intCast(r.next() % 70)) - 10);
        try v.append(gpa, .{ x, y });
    }
    return v.toOwnedSlice(gpa);
}

/// Float formatting inputs (finite only).
pub fn floatInputs(gpa: std.mem.Allocator) ![]f64 {
    assert(@as(u64, @bitCast(@as(f64, 5e-324))) == 1);
    const base = [_]f64{
        0.0,                    -0.0,                    std.math.floatMin(f64),
        @bitCast(@as(
            u64,
            1,
        )),
        std.math.floatMax(f64), -std.math.floatMax(f64), 1e15,
        1e-4,                   1.0,                     0.5,
        2.5,                    0.125,                   9.995,
        0.30000000000000004,    123456.789,              5e-324,
        1e21,                   1e22,                    1e23,
        999999999999999.0,
    };
    var v: std.ArrayList(f64) = .empty;
    errdefer v.deinit(gpa);
    try v.ensureTotalCapacity(gpa, 1_000_100);
    v.appendSliceAssumeCapacity(&base);
    for (base) |x| {
        if (x != 0 and std.math.isFinite(x)) {
            v.appendAssumeCapacity(bitsUp(x, 1));
            v.appendAssumeCapacity(bitsUp(x, -1));
        }
    }
    var w: usize = 0;
    for (v.items) |x| {
        if (std.math.isFinite(x)) {
            v.items[w] = x;
            w += 1;
        }
    }
    v.shrinkRetainingCapacity(w);
    var r: Sm = .{ .s = 0xf10a7 };
    while (v.items.len < 600_000) {
        const x: f64 = @bitCast(r.next());
        if (std.math.isFinite(x)) v.appendAssumeCapacity(x);
    }
    for (0..200_000) |_| {
        const m = r.unit();
        const ex: i32 = @as(i32, @intCast(r.next() % 120)) - 60;
        v.appendAssumeCapacity(m * pow2(ex));
    }
    const ds = [9]f64{ 1.0, 10.0, 100.0, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8 };
    for (0..100_000) |_| {
        const m: f64 = @floatFromInt(r.next() % 10_000_000);
        const d = ds[@intCast(r.next() % 9)];
        const s: f64 = if (r.next() & 1 == 0) 1.0 else -1.0;
        v.appendAssumeCapacity(s * m / d);
    }
    for (0..100_000) |_| {
        const m = @as(f64, @floatFromInt(r.next() % 100_000)) + 0.5;
        const ex: i32 = @intCast(r.next() % 10);
        v.appendAssumeCapacity(m * pow2(-ex));
    }
    return v.toOwnedSlice(gpa);
}

/// `(x, digits)` pairs for `write_eng`.
pub fn engInputs(gpa: std.mem.Allocator) ![]struct { f64, u32 } {
    const xs = try floatInputs(gpa);
    defer gpa.free(xs);
    var r: Sm = .{ .s = 0xe9 };
    const v = try gpa.alloc(struct { f64, u32 }, 200_000);
    for (v, 0..) |*p, k| {
        const x0 = xs[@intCast(r.next() % xs.len)];
        var x = x0;
        if (k % 2 != 0) {
            const u = r.unit();
            x = u * pow2(@as(i32, @intCast(r.next() % 140)) - 70);
        }
        const d: u32 = @intCast(r.next() % 17 + 1);
        p.* = .{ x, d };
    }
    return v;
}

/// The bytes of fixture `name` under tests/fixtures/expr/ (the tests run from the repo root).
/// Every file of `path` as a `std.testing.Smith` input (u32 little-endian length, then the
/// bytes): fuzz seeds, in the caller's arena.
pub fn seeds(a: std.mem.Allocator, path: []const u8) ![]const []const u8 {
    const io = std.testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var out: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const data = try dir.readFileAlloc(io, entry.name, a, .limited(1 << 24));
        if (data.len > 1 << 12) continue; // longer than the targets' input buffers
        const in = try a.alloc(u8, 4 + data.len);
        std.mem.writeInt(u32, in[0..4], @intCast(data.len), .little);
        @memcpy(in[4..], data);
        try out.append(a, in);
    }
    return out.items;
}

pub fn fixture(gpa: std.mem.Allocator, name: []const u8) ![]u8 {
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "tests/fixtures/expr/{s}", .{name});
    const cwd = std.Io.Dir.cwd();
    return cwd.readFileAlloc(std.testing.io, path, gpa, .limited(64 << 20));
}

/// A little-endian reader over a golden blob.
pub const Reader = struct {
    b: []const u8,
    at: usize = 0,

    /// The next u32.
    pub fn u32_(r: *Reader) u32 {
        const v = std.mem.readInt(u32, r.b[r.at..][0..4], .little);
        r.at += 4;
        return v;
    }

    /// The next u64.
    pub fn u64_(r: *Reader) u64 {
        const v = std.mem.readInt(u64, r.b[r.at..][0..8], .little);
        r.at += 8;
        return v;
    }
};
