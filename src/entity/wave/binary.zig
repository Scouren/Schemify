//! Binary `.raw` sections, all little-endian unless the samples say otherwise:
//!   - ngspice / Xyce real: row-major, every value f64
//!   - ngspice / Xyce / LTspice complex: row-major, every value (f64, f64)
//!   - LTspice real: row-major, scale f64 then f32 data (or all f64, told apart by size)
//!   - LTspice fastaccess: column-major, the f64 scale column then f32 data columns
//! Spectre's `nutbin` is big-endian with nothing in its header to say so: `fixByteOrder`.
//! No allocation exceeds what the input can fill (`takeBytes` checks before `alloc`).

const std = @import("std");
const assert = std.debug.assert;
const plot = @import("plot.zig");
const Reader = @import("reader.zig").Reader;

const Allocator = std.mem.Allocator;

/// What the header's `Flags:` and `Command:` lines select.
// tidy: allow(bool-heavy-struct) one per block, read once: cold header data
pub const Layout = struct {
    /// Every value is a `(re, im)` pair.
    complex: bool,
    /// LTspice column-major binary.
    fastaccess: bool,
    /// LTspice: f32 data, negative times marking compressed points.
    ltspice: bool,
};

/// A block's samples, column-major: `re[v*n + p]`; `im` empty for real data. Owned.
pub const Samples = struct { re: []f64, im: []f64 };

/// Points per block of `transpose` above `pointwise_nv_max` variables: a block writes 16
/// consecutive f64 (two cache lines) of each column.
const block = 16;
/// Widest row `transpose` copies a point at a time.
const pointwise_nv_max = 128;

/// Reads `n` points of `nv` variables in `layout` from `r`. `Truncated` when the section is
/// short, `Header` when the counts overflow.
pub fn parse(
    gpa: Allocator,
    r: *Reader,
    n: usize,
    nv: usize,
    layout: Layout,
    d: *plot.Diag,
) plot.Error!Samples {
    assert(nv > 0);
    const cells = std.math.mul(usize, n, nv) catch return overflow(d);
    if (layout.complex) {
        const bytes = std.math.mul(usize, cells, 16) catch return overflow(d);
        const data = try r.takeBytes(bytes, d);
        const re = try gpa.alloc(f64, cells);
        errdefer gpa.free(re);
        const im = try gpa.alloc(f64, cells);
        transpose(data, 16, 0, n, nv, re);
        transpose(data, 16, 8, n, nv, im);
        fixByteOrder(re, im);
        return .{ .re = re, .im = im };
    }
    const all_f64 = std.math.mul(usize, cells, 8) catch return overflow(d);
    const row_mixed = std.math.add(usize, std.math.mul(usize, nv - 1, 4) catch
        return overflow(d), 8) catch return overflow(d);
    const mixed = std.math.mul(usize, n, row_mixed) catch return overflow(d);
    const avail = r.remaining();
    if (layout.ltspice and avail >= mixed and (avail < all_f64 or nv == 1)) {
        const data = try r.takeBytes(mixed, d);
        const re = try gpa.alloc(f64, cells);
        if (layout.fastaccess) fastaccess(data, n, re) else rowMixed(data, n, nv, re);
        return .{ .re = re, .im = &.{} };
    }
    const data = try r.takeBytes(all_f64, d);
    const re = try gpa.alloc(f64, cells);
    transpose(data, 8, 0, n, nv, re);
    fixByteOrder(re, &.{});
    assert(re.len == n * nv);
    return .{ .re = re, .im = &.{} };
}

/// The header error for a point × variable count that overflows `usize`.
pub fn overflow(d: *plot.Diag) plot.Error {
    return d.header("point \u{d7} variable count overflows", .{});
}

/// LTspice fastaccess: the f64 scale column, then f32 columns widened.
fn fastaccess(data: []const u8, n: usize, re: []f64) void {
    assert(data.len == n * 8 + (re.len - n) * 4);
    assert(re.len >= n);
    for (re[0..n], 0..) |*x, p| x.* = f64le(data[p * 8 ..]);
    const rest = data[n * 8 ..];
    for (re[n..], 0..) |*x, k| x.* = f32le(rest[k * 4 ..]);
}

/// LTspice row-major mixed: per row the f64 scale, then one f32 per other variable.
fn rowMixed(data: []const u8, n: usize, nv: usize, re: []f64) void {
    const row = (nv - 1) * 4 + 8;
    assert(data.len == n * row);
    assert(re.len == n * nv);
    for (0..n) |p| {
        const r = data[p * row ..][0..row];
        re[p] = f64le(r);
        for (1..nv) |v| re[v * n + p] = f32le(r[8 + (v - 1) * 4 ..]);
    }
}

/// Transposes `n` row-major rows of `nv` cells of `cell` bytes into columns: `out[v*n + p]`
/// is the little-endian f64 at byte `off` of cell `(p, v)`. Rows wider than
/// `pointwise_nv_max` go `block` points at a time.
fn transpose(data: []const u8, cell: usize, off: usize, n: usize, nv: usize, out: []f64) void {
    assert(data.len == n * nv * cell);
    assert(out.len == n * nv);
    assert(off + 8 <= cell);
    if (n == 0) return;
    const row = nv * cell;
    if (nv <= pointwise_nv_max) {
        for (0..n) |p| {
            const r = data[p * row ..][0..row];
            for (0..nv) |v| out[v * n + p] = f64le(r[v * cell + off ..]);
        }
        return;
    }
    var p0: usize = 0;
    while (p0 < n) : (p0 += block) {
        const b = @min(block, n - p0);
        const rows = data[p0 * row ..][0 .. b * row];
        for (0..nv) |v| {
            const col = out[v * n + p0 ..][0..b];
            const at = v * cell + off;
            for (col, 0..) |*x, k| x.* = f64le(rows[k * row + at ..]);
        }
    }
}

/// Swaps the bytes of every value when more samples are plausible read big-endian than
/// little-endian. A circuit value is 0 or within 1e-30..1e30 in magnitude; a misread one is
/// a subnormal, NaN or past 1e100. Ties keep little-endian. Two passes.
// ponytail: a plausibility count, not a header flag (nutbin has none); all-zero data reads
// the same either way.
fn fixByteOrder(re: []f64, im: []f64) void {
    assert(im.len == 0 or im.len == re.len);
    var little: usize = 0;
    var big: usize = 0;
    for ([2][]f64{ re, im }) |part| {
        for (part) |x| {
            little += @intFromBool(plausible(x));
            big += @intFromBool(plausible(swapped(x)));
        }
    }
    if (big <= little) return;
    for ([2][]f64{ re, im }) |part| {
        for (part) |*x| x.* = swapped(x.*);
    }
    assert(big > 0);
}

fn plausible(x: f64) bool {
    assert(@sizeOf(@TypeOf(x)) == 8);
    const m = @abs(x);
    return x == 0 or (m >= 1e-30 and m <= 1e30);
}

fn swapped(x: f64) f64 {
    assert(@sizeOf(@TypeOf(x)) == 8);
    const b: u64 = @bitCast(x);
    return @bitCast(@byteSwap(b));
}

/// One little-endian f64 from the first 8 bytes of `b`.
fn f64le(b: []const u8) f64 {
    assert(@sizeOf(f64) == 8);
    assert(b.len >= 8);
    return @bitCast(std.mem.readInt(u64, b[0..8], .little));
}

/// One little-endian f32 from the first 4 bytes of `b`, widened.
fn f32le(b: []const u8) f64 {
    assert(@sizeOf(f32) == 4);
    assert(b.len >= 4);
    const x: f32 = @bitCast(std.mem.readInt(u32, b[0..4], .little));
    return x;
}

/// The point-at-a-time transpose `transpose` replaced: the oracle.
fn transposeSimple(data: []const u8, cell: usize, off: usize, n: usize, out: []f64) void {
    assert(off + 8 <= cell);
    const nv = out.len / @max(n, 1);
    assert(data.len == n * nv * cell);
    for (0..n) |p| {
        for (0..nv) |v| out[v * n + p] = f64le(data[(p * nv + v) * cell + off ..]);
    }
}

test "blocked transpose matches the simple one bit for bit" {
    const gpa = std.testing.allocator;
    var seed: u64 = 0x9e37_79b9_7f4a_7c15;
    const sizes = [_][2]usize{
        .{ 0, 1 },   .{ 1, 1 },    .{ 17, 1 },   .{ 33, 3 },   .{ 0, 129 },
        .{ 1, 129 }, .{ 15, 129 }, .{ 16, 200 }, .{ 17, 300 }, .{ 100, 129 },
    };
    for (sizes) |sz| {
        for ([_][2]usize{ .{ 8, 0 }, .{ 16, 0 }, .{ 16, 8 } }) |co| {
            const n = sz[0];
            const nv = sz[1];
            const data = try gpa.alloc(u8, n * nv * co[0]);
            defer gpa.free(data);
            for (data) |*b| {
                seed ^= seed << 13;
                seed ^= seed >> 7;
                seed ^= seed << 17;
                b.* = @truncate(seed);
            }
            const out = try gpa.alloc(f64, n * nv);
            defer gpa.free(out);
            const want = try gpa.alloc(f64, n * nv);
            defer gpa.free(want);
            transpose(data, co[0], co[1], n, nv, out);
            transposeSimple(data, co[0], co[1], n, want);
            try std.testing.expectEqualSlices(
                u8,
                std.mem.sliceAsBytes(want),
                std.mem.sliceAsBytes(out),
            );
        }
    }
}
