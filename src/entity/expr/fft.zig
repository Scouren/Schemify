//! The calculator's discrete Fourier transform: iterative radix-2 for power-of-two lengths,
//! Bluestein's chirp-z for every other length. Twiddles come from `libm`, so a spectrum is
//! bit-identical on every target. Unscaled: X[k] = Σ x[n]·e^(−2πikn/N). Only allocation can fail
//! (Bluestein's two scratch buffers).

const std = @import("std");
const assert = std.debug.assert;
const libm = @import("libm.zig");
const dmath = @import("dmath.zig");

const Cnum = dmath.Cnum;
const pi = dmath.pi;

const Direction = enum { forward, inverse };

/// Transforms `buf` in place. O(N log N); a length that is not a power of two allocates two
/// buffers of the next power of two ≥ 2N − 1 from `gpa`.
pub fn forward(gpa: std.mem.Allocator, buf: []Cnum) !void {
    assert(buf.len <= std.math.maxInt(u32)); // bin indices fit the twiddle arithmetic
    const n = buf.len;
    if (n == 0 or std.math.isPowerOfTwo(n)) {
        try radix2(gpa, buf, .forward);
    } else {
        try bluestein(gpa, buf);
    }
    assert(buf.len == n);
}

fn cis(angle: f64) Cnum {
    assert(std.math.isFinite(angle));
    const z = Cnum.init(libm.cos(angle), libm.sin(angle));
    assert(@abs(z.re * z.re + z.im * z.im - 1.0) < 1e-12);
    return z;
}

fn radix2(gpa: std.mem.Allocator, buf: []Cnum, dir: Direction) !void {
    const n = buf.len;
    assert(n == 0 or std.math.isPowerOfTwo(n));
    if (n <= 1) return;
    const sign: f64 = if (dir == .forward) -1.0 else 1.0;
    const shift: std.math.Log2Int(usize) = @intCast(@bitSizeOf(usize) - @as(usize, @ctz(n)));
    for (0..n) |i| {
        const j = @bitReverse(i) >> shift;
        if (j > i) std.mem.swap(Cnum, &buf[i], &buf[j]);
    }
    const tw = try gpa.alloc(Cnum, n / 2);
    defer gpa.free(tw);
    const nf: f64 = @floatFromInt(n);
    for (tw, 0..) |*w, k| w.* = cis(sign * 2.0 * pi * @as(f64, @floatFromInt(k)) / nf);
    var len: usize = 2;
    while (len <= n) : (len <<= 1) {
        const half = len / 2;
        const stride = n / len;
        var start: usize = 0;
        while (start < n) : (start += len) {
            for (0..half) |k| {
                const t = buf[start + k + half].mul(tw[k * stride]);
                const u = buf[start + k];
                buf[start + k] = u.add(t);
                buf[start + k + half] = u.sub(t);
            }
        }
    }
    assert(len == 2 * n);
}

fn bluestein(gpa: std.mem.Allocator, buf: []Cnum) !void {
    const n = buf.len;
    assert(n >= 3);
    assert(!std.math.isPowerOfTwo(n));
    const m = std.math.ceilPowerOfTwoAssert(usize, 2 * n - 1);
    const chirp = try gpa.alloc(Cnum, n);
    defer gpa.free(chirp);
    const two_n: u128 = 2 * @as(u128, n);
    const nf: f64 = @floatFromInt(n);
    for (chirp, 0..) |*c, k| {
        const k2: f64 = @floatFromInt((@as(u128, k) * @as(u128, k)) % two_n);
        c.* = cis(-pi * k2 / nf);
    }
    const ab = try gpa.alloc(Cnum, 2 * m);
    defer gpa.free(ab);
    @memset(ab, Cnum.init(0.0, 0.0));
    const a = ab[0..m];
    const b = ab[m..];
    for (0..n) |k| {
        a[k] = buf[k].mul(chirp[k]);
        b[k] = chirp[k].conj();
        if (k > 0) b[m - k] = chirp[k].conj();
    }
    try radix2(gpa, a, .forward);
    try radix2(gpa, b, .forward);
    for (a, b) |*x, y| x.* = x.mul(y);
    try radix2(gpa, a, .inverse);
    const scale = 1.0 / @as(f64, @floatFromInt(m));
    for (0..n) |k| buf[k] = a[k].scale(scale).mul(chirp[k]);
}

fn signal(gpa: std.mem.Allocator, n: usize, seed: u64) ![]Cnum {
    var s = seed *% 6364136223846793005 +% 1442695040888963407;
    const x = try gpa.alloc(Cnum, n);
    for (x) |*z| {
        var parts: [2]f64 = undefined;
        for (&parts) |*p| {
            s = s *% 6364136223846793005 +% 1442695040888963407;
            p.* = @as(f64, @floatFromInt(s >> 11)) / @as(
                f64,
                @floatFromInt(@as(u64, 1) << 53),
            ) * 2.0 - 1.0;
        }
        z.* = Cnum.init(parts[0], parts[1]);
    }
    assert(x.len == n);
    return x;
}

fn naive(gpa: std.mem.Allocator, x: []const Cnum) ![]Cnum {
    const n = x.len;
    const out = try gpa.alloc(Cnum, n);
    for (out, 0..) |*o, k| {
        var acc = Cnum.init(0.0, 0.0);
        for (x, 0..) |v, j| {
            const ang = -2.0 * pi * @as(
                f64,
                @floatFromInt((k * j) % n),
            ) / @as(f64, @floatFromInt(n));
            acc = acc.add(v.mul(cis(ang)));
        }
        o.* = acc;
    }
    assert(out.len == x.len);
    return out;
}

fn expectClose(ours: []const Cnum, theirs: []const Cnum, tol: f64) !void {
    try std.testing.expectEqual(ours.len, theirs.len);
    var scale: f64 = 1.0;
    for (theirs) |z| scale = @max(scale, dmath.norm(z));
    for (ours, theirs) |a, b| try std.testing.expect(dmath.norm(a.sub(b)) <= tol * scale);
}

/// The deterministic LCG signal of length `n` the fft tests use (for the golden).
pub const testSignal = signal;

test "matches the naive DFT for every small length" {
    const gpa = std.testing.allocator;
    for (0..97) |n| {
        const x = try signal(gpa, n, n);
        defer gpa.free(x);
        const want = try naive(gpa, x);
        defer gpa.free(want);
        try forward(gpa, x);
        try expectClose(x, want, 1e-12 * @as(f64, @floatFromInt(@max(n, 1))));
    }
}

test "known spectra and linearity" {
    const gpa = std.testing.allocator;
    var imp: [12]Cnum = @splat(Cnum.init(0, 0));
    imp[0] = Cnum.init(1, 0);
    try forward(gpa, &imp);
    for (imp) |z| try std.testing.expect(dmath.norm(z.sub(Cnum.init(1, 0))) < 1e-14);
    var dc: [8]Cnum = @splat(Cnum.init(2, 0));
    try forward(gpa, &dc);
    try std.testing.expectEqual(Cnum.init(16, 0), dc[0]);
    for (dc[1..]) |z| try std.testing.expect(dmath.norm(z) < 1e-14);
    const a = try signal(gpa, 45, 1);
    defer gpa.free(a);
    const b = try signal(gpa, 45, 2);
    defer gpa.free(b);
    var sum: [45]Cnum = undefined;
    for (&sum, a, b) |*s, x, y| s.* = x.add(y);
    try forward(gpa, a);
    try forward(gpa, b);
    try forward(gpa, &sum);
    var both: [45]Cnum = undefined;
    for (&both, a, b) |*s, x, y| s.* = x.add(y);
    try expectClose(&sum, &both, 1e-12);
}
