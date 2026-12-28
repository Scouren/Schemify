//! Argument reduction for sin, cos and tan: x → (n, y0 + y1) with x = n·π/2 + y, |y| ≤ π/4. Pure;
//! no failure.

const std = @import("std");
const assert = std.debug.assert;
const scalbn = @import("pow.zig").scalbn;

const eps: f64 = 2.2204460492503131e-16;
const to_int: f64 = 1.5 / eps;
const inv_pio2: f64 = 6.36619772367581382433e-01;
const pio2_1: f64 = 1.57079632673412561417e+00;
const pio2_1t: f64 = 6.07710050650619224932e-11;
const pio2_2: f64 = 6.07710050630396597660e-11;
const pio2_2t: f64 = 2.02226624879595063154e-21;
const pio2_3: f64 = 2.02226624871116645580e-21;
const pio2_3t: f64 = 8.47842766036889956997e-32;

/// The reduced argument: x = n·π/2 + y0 + y1.
const Reduced = struct { n: i32, y0: f64, y1: f64 };

fn bits(x: f64) u64 {
    return @bitCast(x);
}

fn medium(x: f64, ix: u32) Reduced {
    assert(!std.math.isNan(x));
    const tmp = x * inv_pio2 + to_int;
    const f_n = tmp - to_int;
    const n: i32 = @intFromFloat(f_n);
    var r = x - f_n * pio2_1;
    var w = f_n * pio2_1t;
    var y0 = r - w;
    const ey: i32 = @intCast((bits(y0) >> 52) & 0x7ff);
    const ex: i32 = @intCast(ix >> 20);
    if (ex - ey > 16) {
        var t = r;
        w = f_n * pio2_2;
        r = t - w;
        w = f_n * pio2_2t - ((t - r) - w);
        y0 = r - w;
        const ey2: i32 = @intCast((bits(y0) >> 52) & 0x7ff);
        if (ex - ey2 > 49) {
            t = r;
            w = f_n * pio2_3;
            r = t - w;
            w = f_n * pio2_3t - ((t - r) - w);
            y0 = r - w;
        }
    }
    const y1 = (r - y0) - w;
    assert(@abs(n) <= 1 << 21);
    return .{ .n = n, .y0 = y0, .y1 = y1 };
}

fn near(x: f64, k: f64, n: i32) Reduced {
    assert(k > 0);
    if (x >= 0) {
        const z = x - k * pio2_1;
        const y0 = z - k * pio2_1t;
        assert(@abs(y0) < 0.786); // reduced into [-π/4, π/4]
        return .{ .n = n, .y0 = y0, .y1 = (z - y0) - k * pio2_1t };
    }
    const z = x + k * pio2_1;
    const y0 = z + k * pio2_1t;
    assert(@abs(y0) < 0.786);
    return .{ .n = -n, .y0 = y0, .y1 = (z - y0) + k * pio2_1t };
}

/// x = n·π/2 + y0 + y1 with |y0 + y1| ≤ π/4 (n is only meaningful mod 4 for large x).
pub fn remPio2(x: f64) Reduced {
    const sign = (bits(x) >> 63) != 0;
    const ix: u32 = @as(u32, @truncate(bits(x) >> 32)) & 0x7fffffff;
    assert(ix > 0x3fe921fb);
    if (ix <= 0x400f6a7a) {
        if ((ix & 0xfffff) == 0x921fb) return medium(x, ix);
        if (ix <= 0x4002d97c) return near(x, 1.0, 1);
        return near(x, 2.0, 2);
    }
    if (ix <= 0x401c463b) {
        if (ix <= 0x4015fdbc) {
            if (ix == 0x4012d97c) return medium(x, ix);
            return near(x, 3.0, 3);
        }
        if (ix == 0x401921fb) return medium(x, ix);
        return near(x, 4.0, 4);
    }
    if (ix < 0x413921fb) return medium(x, ix);
    if (ix >= 0x7ff00000) {
        const y0 = x - x;
        return .{ .n = 0, .y0 = y0, .y1 = y0 };
    }
    var ui = bits(x);
    ui &= (~@as(u64, 1)) >> 12;
    ui |= @as(u64, 0x3ff + 23) << 52;
    var z: f64 = @bitCast(ui);
    var tx: [3]f64 = @splat(0);
    for (0..2) |i| {
        tx[i] = @floatFromInt(@as(i32, @intFromFloat(z)));
        z = (z - tx[i]) * x1p24;
    }
    tx[2] = z;
    var i: usize = 2;
    while (i != 0 and tx[i] == 0.0) i -= 1;
    var ty: [3]f64 = @splat(0);
    const e0 = @as(i32, @intCast(ix >> 20)) - (0x3ff + 23);
    assert(tx[0] != 0.0); // the leading 24-bit chunk of a normal x
    const n = remPio2Large(tx[0 .. i + 1], &ty, e0, 1);
    assert(@abs(ty[0]) < 0.786);
    if (sign) return .{ .n = -n, .y0 = -ty[0], .y1 = -ty[1] };
    return .{ .n = n, .y0 = ty[0], .y1 = ty[1] };
}

const init_jk = [4]usize{ 3, 4, 4, 6 };

/// 2/π in 24-bit chunks: the 66 entries f64 needs (Rust's 64-bit table repeats these first
/// 66 and continues for long double; f64 never reads past them).
const ipio2 = [66]i32{
    0xA2F983, 0x6E4E44, 0x1529FC, 0x2757D1, 0xF534DD, 0xC0DB62, 0x95993C, 0x439041, 0xFE5163,
    0xABDEBB, 0xC561B7, 0x246E3A, 0x424DD2, 0xE00649, 0x2EEA09, 0xD1921C, 0xFE1DEB, 0x1CB129,
    0xA73EE8, 0x8235F5, 0x2EBB44, 0x84E99C, 0x7026B4, 0x5F7E41, 0x3991D6, 0x398353, 0x39F49C,
    0x845F8B, 0xBDF928, 0x3B1FF8, 0x97FFDE, 0x05980F, 0xEF2F11, 0x8B5A0A, 0x6D1F6D, 0x367ECF,
    0x27CB09, 0xB74F46, 0x3F669E, 0x5FEA2D, 0x7527BA, 0xC7EBE5, 0xF17B3D, 0x0739F7, 0x8A5292,
    0xEA6BFB, 0x5FB11F, 0x8D5D08, 0x560330, 0x46FC7B, 0x6BABF0, 0xCFBC20, 0x9AF436, 0x1DA9E3,
    0x91615E, 0xE61B08, 0x659985, 0x5F14A0, 0x68408D, 0xFFD880, 0x4D7327, 0x310606, 0x1556CA,
    0x73A8C9, 0x60E27B, 0xC08C6B,
};

const pio2_table = [8]f64{
    1.57079625129699707031e+00, 7.54978941586159635335e-08, 5.39030252995776476554e-15,
    3.28200341580791294123e-22, 1.27065575308067607349e-29, 1.22933308981111328932e-36,
    2.73370053816464559624e-44, 2.16741683877804819444e-51,
};

const x1p24: f64 = @bitCast(@as(u64, 0x4170000000000000));
const x1p_24: f64 = @bitCast(@as(u64, 0x3e70000000000000));

/// The working state of `remPio2Large`, carried between its phases.
const Large = struct {
    f: [20]f64 = @splat(0),
    fq: [20]f64 = @splat(0),
    q: [20]f64 = @splat(0),
    iq: [20]i32 = @splat(0),
    jz: usize = 0,
    q0: i32 = 0,
    n: i32 = 0,
    ih: i32 = 0,
    z: f64 = 0,
};

fn shl(x: i32, s: i32) i32 {
    assert(s >= 0);
    assert(s < 32);
    return @bitCast(@as(u32, @bitCast(x)) << @intCast(s));
}

fn sumQ(s: *Large, x: []const f64, jx: usize, i: usize) void {
    assert(i < s.q.len);
    assert(jx < x.len);
    var fw: f64 = 0;
    for (0..jx + 1) |j| fw += x[j] * s.f[jx + i - j];
    s.q[i] = fw;
}

/// One distill pass (`'recompute` loop body); true when more terms are needed.
fn distill(s: *Large, x: []const f64, jx: usize, jk: usize, jv: usize) bool {
    assert(s.jz >= jk);
    var i: usize = 0;
    s.z = s.q[s.jz];
    var j = s.jz;
    while (j >= 1) : (j -= 1) {
        const fw: f64 = @floatFromInt(@as(i32, @intFromFloat(x1p_24 * s.z)));
        s.iq[i] = @intFromFloat(s.z - x1p24 * fw);
        s.z = s.q[j - 1] + fw;
        i += 1;
    }
    s.z = scalbn(s.z, s.q0);
    s.z -= 8.0 * @floor(s.z * 0.125);
    s.n = @intFromFloat(s.z);
    s.z -= @floatFromInt(s.n);
    s.ih = 0;
    if (s.q0 > 0) {
        const k = s.iq[s.jz - 1] >> @intCast(24 - s.q0);
        s.n += k;
        s.iq[s.jz - 1] -= shl(k, 24 - s.q0);
        s.ih = s.iq[s.jz - 1] >> @intCast(23 - s.q0);
    } else if (s.q0 == 0) {
        s.ih = s.iq[s.jz - 1] >> 23;
    } else if (s.z >= 0.5) {
        s.ih = 2;
    }
    if (s.ih > 0) roundUp(s);
    if (s.z != 0.0) return false;
    var acc: i32 = 0;
    var k = s.jz - 1;
    while (k >= jk) : (k -= 1) {
        acc |= s.iq[k];
        if (k == 0) break;
    }
    if (acc != 0) return false;
    var need: usize = 1;
    while (s.iq[jk - need] == 0) need += 1;
    for (s.jz + 1..s.jz + need + 1) |m| {
        s.f[jx + m] = @floatFromInt(ipio2[jv + m]);
        sumQ(s, x, jx, m);
    }
    s.jz += need;
    return true;
}

fn roundUp(s: *Large) void {
    assert(s.ih > 0);
    s.n += 1;
    var carry: i32 = 0;
    for (0..s.jz) |i| {
        const j = s.iq[i];
        if (carry == 0) {
            if (j != 0) {
                carry = 1;
                s.iq[i] = 0x1000000 - j;
            }
        } else {
            s.iq[i] = 0xffffff - j;
        }
    }
    if (s.q0 > 0) {
        switch (s.q0) {
            1 => s.iq[s.jz - 1] &= 0x7fffff,
            2 => s.iq[s.jz - 1] &= 0x3fffff,
            else => {},
        }
    }
    if (s.ih == 2) {
        s.z = 1.0 - s.z;
        if (carry != 0) s.z -= scalbn(1.0, s.q0);
    }
    assert(s.n >= 1);
}

/// k_rem_pio2 for `prec` = 1 (double): x (24-bit chunks scaled by 2^e0) mod π/2 into y.
fn remPio2Large(x: []const f64, y: *[3]f64, e0: i32, prec: usize) i32 {
    assert(prec == 1);
    assert(e0 <= 16360);
    const nx = x.len;
    const jk = init_jk[prec];
    const jp = jk;
    const jx = nx - 1;
    var jv_i: i32 = @divTrunc(e0 - 3, 24);
    if (jv_i < 0) jv_i = 0;
    var s: Large = .{ .q0 = e0 - 24 * (jv_i + 1) };
    const jv: usize = @intCast(jv_i);
    var j: i32 = jv_i - @as(i32, @intCast(jx));
    for (0..jx + jk + 1) |i| {
        s.f[i] = if (j < 0) 0.0 else @floatFromInt(ipio2[@intCast(j)]);
        j += 1;
    }
    for (0..jk + 1) |i| sumQ(&s, x, jx, i);
    s.jz = jk;
    var rounds: u32 = 0;
    while (distill(&s, x, jx, jk, jv)) : (rounds += 1) assert(rounds < 20);
    chop(&s);
    compress(&s, y, jp);
    return s.n & 7;
}

fn chop(s: *Large) void {
    assert(s.jz < 20);
    if (s.z == 0.0) {
        var jz = s.jz - 1;
        var q0 = s.q0 - 24;
        while (s.iq[jz] == 0) {
            jz -= 1;
            q0 -= 24;
        }
        s.jz = jz;
        s.q0 = q0;
    } else {
        s.z = scalbn(s.z, -s.q0);
        if (s.z >= x1p24) {
            const fw: f64 = @floatFromInt(@as(i32, @intFromFloat(x1p_24 * s.z)));
            s.iq[s.jz] = @intFromFloat(s.z - x1p24 * fw);
            s.jz += 1;
            s.q0 += 24;
            s.iq[s.jz] = @intFromFloat(fw);
        } else {
            s.iq[s.jz] = @intFromFloat(s.z);
        }
    }
    var fw = scalbn(1.0, s.q0);
    var i = s.jz + 1;
    while (i > 0) {
        i -= 1;
        s.q[i] = fw * @as(f64, @floatFromInt(s.iq[i]));
        fw *= x1p_24;
    }
    assert(s.jz < 20);
}

fn compress(s: *Large, y: *[3]f64, jp: usize) void {
    assert(jp == 4);
    const jz = s.jz;
    var i = jz + 1;
    while (i > 0) {
        i -= 1;
        var fw: f64 = 0;
        var k: usize = 0;
        while (k <= jp and k <= jz - i) : (k += 1) fw += pio2_table[k] * s.q[i + k];
        s.fq[jz - i] = fw;
    }
    var fw: f64 = 0;
    i = jz + 1;
    while (i > 0) {
        i -= 1;
        fw += s.fq[i];
    }
    y[0] = if (s.ih == 0) fw else -fw;
    fw = s.fq[0] - fw;
    for (1..jz + 1) |m| fw += s.fq[m];
    y[1] = if (s.ih == 0) fw else -fw;
    assert(!std.math.isNan(y[0]));
}
