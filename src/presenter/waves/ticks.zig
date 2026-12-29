//! The ticks of an axis (round values, or the powers of ten) and the words of a value: as many
//! digits as tell one tick from the next, its prefix and its unit. Pure; the buffers are the
//! caller's.

const std = @import("std");
const assert = std.debug.assert;
const wave = @import("../../entity/wave/wave.zig");

/// Ticks of an axis at most, and the powers of ten among them.
pub const TICKS_MAX = 64;
const DECADES_MAX = 24;
/// Significant digits of a value that is compared with none.
pub const DIGITS = 4;
/// Label height, px.
pub const TEXT_PX: f32 = 11;
/// One label character's width, px (the bundled font's advance is 0.6 em).
pub const CHAR_W: f32 = TEXT_PX * 0.6;

/// The width of label `s`, about.
pub fn width(s: []const u8) f32 {
    const n = std.unicode.utf8CountCodepoints(s) catch s.len;
    return CHAR_W * @as(f32, @floatFromInt(n));
}

/// `<name><value><unit>`, the value to `digits`, after two spaces when it is not the first.
pub fn said(
    w: *std.Io.Writer,
    name: []const u8,
    v: f64,
    digits: usize,
    unit: []const u8,
) void {
    var buf: [wave.si_max]u8 = undefined;
    const gap = if (w.end > 0) "  " else "";
    const bare = std.mem.eql(u8, unit, "dB") or std.mem.eql(u8, unit, "deg"); // no prefix to these
    const text = if (bare)
        std.fmt.bufPrint(&buf, "{d:.2}", .{std.math.clamp(v, -1e9, 1e9)}) catch ""
    else
        wave.formatSi(&buf, v, digits);
    // tidy: allow(swallowed-error) the buffers hold what is written into them
    w.print("{s}{s}{s}{s}{s}", .{ gap, name, text, if (bare) " " else "", unit }) catch {};
}

/// Significant digits that tell each of `ticks` from the next, `DIGITS` at least.
pub fn digitsOf(ticks: []const f64) usize {
    if (ticks.len < 2) return DIGITS;
    const top = @max(@abs(ticks[0]), @abs(ticks[ticks.len - 1]));
    const step = ticks[1] - ticks[0];
    assert(step > 0);
    const n = @floor(std.math.log10(top)) - @floor(std.math.log10(step) + 1e-9) + 1;
    return @intFromFloat(std.math.clamp(n, DIGITS, 17));
}

/// Ticks at the powers of ten inside `[lo, hi]` (at most `DECADES_MAX`, the decades thinned).
pub fn decades(lo: f64, hi: f64, out: *[TICKS_MAX]f64) []const f64 {
    assert(lo > 0);
    assert(lo < hi);
    var e = @ceil(std.math.log10(lo) - 1e-9);
    const top = std.math.log10(hi) + 1e-9;
    const stride: f64 = @max(1, @ceil((top - e + 1) / DECADES_MAX));
    var n: usize = 0;
    while (e <= top and n < DECADES_MAX) : (e += stride) {
        out[n] = std.math.pow(f64, 10, e);
        n += 1;
    }
    return out[0..n];
}

/// Ticks of 1, 2 or 5 times a power of ten inside `[lo, hi]`, about `want` of them, in `out`: half
/// as many again at most, so that `out` holds them to the end of the range.
pub fn nice(lo: f64, hi: f64, want: usize, out: *[TICKS_MAX]f64) []const f64 {
    assert(lo < hi);
    const about = std.math.clamp(want, 1, TICKS_MAX * 2 / 3 - 1);
    const raw = (hi - lo) / @as(f64, @floatFromInt(about));
    const mag = std.math.pow(f64, 10, @floor(std.math.log10(raw)));
    const m = raw / mag;
    const step = mag * @as(f64, if (m < 1.5) 1 else if (m < 3) 2 else if (m < 7) 5 else 10);
    var t = @ceil(lo / step) * step;
    var n: usize = 0;
    while (t <= hi + step * 1e-9 and n < TICKS_MAX) : (n += 1) {
        out[n] = if (@abs(t) < step * 1e-9) 0 else t;
        t += step;
    }
    return out[0..n];
}

test "ticks are round, reach the end of a tall axis, and thin out over many decades" {
    const t = std.testing;
    var buf: [TICKS_MAX]f64 = undefined;
    const five = nice(0, 1, 5, &buf);
    try t.expectEqual(@as(usize, 6), five.len);
    try t.expectEqual(@as(f64, 0), five[0]);
    try t.expectApproxEqAbs(@as(f64, 1), five[5], 1e-12);
    for ([_]usize{ 24, 30, 42, 200 }) |want| {
        const tall = nice(-56, 0, want, &buf);
        try t.expectEqual(@as(f64, 0), tall[tall.len - 1]);
    }
    try t.expectEqual(@as(usize, 7), decades(1, 1e6, &buf).len);
    try t.expect(decades(1e-30, 1e30, &buf).len <= DECADES_MAX);
}

test "digits tell a tick from the next, and a value has its prefix and unit" {
    const t = std.testing;
    try t.expectEqual(DIGITS, digitsOf(&.{ 0, 1, 2 }));
    try t.expectEqual(5, digitsOf(&.{ 0.366, 0.36602, 0.36604 }));
    var buf: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    said(&w, "A ", 5e-4, DIGITS, "s");
    said(&w, "B ", 0.366021, 5, "V");
    try t.expectEqualStrings("A 500\u{b5}s  B 366.02mV", w.buffered());
}
