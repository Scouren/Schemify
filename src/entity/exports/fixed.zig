//! Fixed-decimal printing the way Rust prints `{:.N}`: the exact binary value rounded half to even.
//! Zig's `{d:.N}` rounds the shortest round-trip digits half up instead (`1.005` prints `1.01`,
//! `502.625` prints `502.63`), so exports would differ from the by a digit. Values are below 2^53
//! in magnitude with at most four decimals.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;

/// A value printed with `p` decimals (`{f}`).
pub const Fx = struct {
    v: f64,
    p: u32,

    /// Prints sign, integer part and exactly `p` decimals.
    pub fn format(x: Fx, w: *Writer) Writer.Error!void {
        assert(x.p <= 4);
        assert(std.math.isFinite(x.v));
        const bits: u64 = @bitCast(@abs(x.v));
        const exp: i32 = @intCast(bits >> 52);
        const frac = bits & ((1 << 52) - 1);
        const m: u128 = if (exp == 0) frac else frac | (1 << 52);
        const e: i32 = if (exp == 0) -1074 else exp - 1075; // |v| = m * 2^e
        var scale: u128 = 1;
        for (0..x.p) |_| scale *= 10;
        var q: u128 = undefined; // |v| * 10^p rounded half to even
        if (e >= 0) {
            assert(e < 60);
            q = (m << @intCast(e)) * scale;
        } else if (-e >= 120) {
            q = 0;
        } else {
            const sh: u7 = @intCast(-e);
            const num = m * scale;
            q = num >> sh;
            const rem = num & ((@as(u128, 1) << sh) - 1);
            const half = @as(u128, 1) << (sh - 1);
            if (rem > half or (rem == half and q & 1 == 1)) q += 1;
        }
        if (std.math.signbit(x.v)) try w.writeByte('-');
        try w.print("{d}", .{q / scale});
        if (x.p > 0) try w.print(".{d:0>[1]}", .{ @as(u64, @intCast(q % scale)), x.p });
    }
};

/// `v` to print with `p` decimals.
pub fn fx(v: f64, p: u32) Fx {
    return .{ .v = v, .p = p };
}

test "ties round to even like Rust" {
    const t = std.testing;
    var buf: [32]u8 = undefined;
    const cases = [_]struct { f64, u32, []const u8 }{
        .{ 502.625, 2, "502.62" }, .{ 0.125, 2, "0.12" },      .{ 0.375, 2, "0.38" },
        .{ -0.125, 2, "-0.12" },   .{ 2.5, 2, "2.50" },        .{ 0.1, 2, "0.10" },
        .{ 1.005, 2, "1.00" },     .{ 4.0625, 2, "4.06" },     .{ 0.0625, 3, "0.062" },
        .{ 0.03125, 4, "0.0312" }, .{ -0.001, 2, "-0.00" },    .{ 842, 2, "842.00" },
        .{ 0.0, 3, "0.000" },      .{ 1.0 / 3.0, 3, "0.333" }, .{ 99.995, 2, "100.00" },
    };
    for (cases) |c| {
        const got = try std.fmt.bufPrint(&buf, "{f}", .{fx(c[0], c[1])});
        try t.expectEqualStrings(c[2], got);
    }
}
