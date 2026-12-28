//! A plain-number parameter value -> the value snapped to its param's `grid` or `step` (exact
//! decimal arithmetic, `i128` mantissas), plus the parameter facts edits read for it. (params:
//! computed, grid/step snapping; expressions are elab's). Operands over `DIGITS_MAX` chars, a
//! non-positive grid or overflow leave the value unsnapped.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");

/// Digits a snapped operand may have; beyond it the value is left for elab.
const DIGITS_MAX: usize = 30;

/// What edits need to know about one parameter of an instantiated cell. Borrowed texts.
pub const ParamFacts = struct {
    name: []const u8,
    computed: bool = false,
    grid: ?[]const u8 = null,
    step: ?[]const u8 = null,
    min: ?[]const u8 = null,

    /// Returns the snapped value (in `arena`) when `value` is a plain number and the param
    /// has a plain-number `grid` (it wins over `step`) or `step` (from `min`, else 0);
    /// null when nothing changes.
    pub fn snap(
        p: *const ParamFacts,
        arena: Allocator,
        value: []const u8,
    ) Allocator.Error!?[]const u8 {
        if (!format.isNumber(value)) return null;
        assert(value.len > 0);
        const out = if (p.grid) |g|
            try snapTo(arena, value, g, "0")
        else if (p.step) |st|
            try snapTo(arena, value, st, p.min orelse "0")
        else
            null;
        const s = out orelse return null;
        assert(format.isNumber(s));
        return if (std.mem.eql(u8, s, value)) null else s;
    }
};

/// Per cell reference text: the cell's parameters, or null when it does not resolve.
pub const ParamMap = struct {
    refs: []const []const u8 = &.{},
    facts: []const ?[]const ParamFacts = &.{},

    /// Returns the facts of `ref` (outer null: not in the map; inner null: unresolved).
    pub fn get(m: ParamMap, ref: []const u8) ?(?[]const ParamFacts) {
        assert(m.refs.len == m.facts.len);
        // ponytail: linear over the distinct cellrefs of one transaction (a handful).
        for (m.refs, m.facts) |r, f| if (std.mem.eql(u8, r, ref)) return f;
        return null;
    }
};

const Decimal = struct { mantissa: i128, scale: u32 };

/// Snaps `value` to `origin + k * grid` for the nearest integer `k` (ties away from zero).
fn snapTo(
    arena: Allocator,
    value: []const u8,
    grid: []const u8,
    origin: []const u8,
) Allocator.Error!?[]const u8 {
    const v0 = decimal(value) orelse return null;
    const g0 = decimal(grid) orelse return null;
    const o0 = decimal(origin) orelse return null;
    const s = @max(v0.scale, g0.scale, o0.scale);
    const v = rescale(v0, s) orelse return null;
    const g = rescale(g0, s) orelse return null;
    const o = rescale(o0, s) orelse return null;
    if (g <= 0) return null;
    const diff = std.math.sub(i128, v, o) catch return null;
    const q = @divTrunc(diff, g);
    const r = @rem(diff, g);
    const ra: i128 = @intCast(@abs(r));
    const k = if (2 * ra >= g) q + std.math.sign(diff) else q;
    const kg = std.math.mul(i128, k, g) catch return null;
    const out = std.math.add(i128, o, kg) catch return null;
    assert(@rem(out - o, g) == 0);
    assert(2 * @as(i128, @intCast(@abs(out - v))) <= g);
    return try formatDecimal(arena, out, s);
}

fn rescale(d: Decimal, s: u32) ?i128 {
    assert(s >= d.scale);
    const p = std.math.powi(i128, 10, s - d.scale) catch return null;
    return std.math.mul(i128, d.mantissa, p) catch null;
}

fn decimal(text: []const u8) ?Decimal {
    if (!format.isNumber(text) or text.len > DIGITS_MAX) return null;
    const neg = text[0] == '-';
    const body = if (neg) text[1..] else text;
    const dot = std.mem.indexOfScalar(u8, body, '.');
    const frac_len = if (dot) |d| body.len - d - 1 else 0;
    var m: i128 = 0;
    for (body) |b| {
        if (b == '.') continue;
        m = m * 10 + (b - '0');
    }
    assert(m >= 0);
    assert(m < std.math.pow(i128, 10, DIGITS_MAX));
    return .{ .mantissa = if (neg) -m else m, .scale = @intCast(frac_len) };
}

fn formatDecimal(arena: Allocator, m: i128, s: u32) Allocator.Error![]const u8 {
    assert(s <= DIGITS_MAX);
    var dbuf: [48]u8 = undefined;
    const digits = std.fmt.bufPrint(
        &dbuf,
        "{d}",
        .{@abs(m)},
    ) catch |e| std.debug.panic("{t}", .{e});
    var pbuf: [96]u8 = undefined;
    const padded = if (digits.len <= s) blk: {
        const zeros = s + 1 - digits.len;
        @memset(pbuf[0..zeros], '0');
        @memcpy(pbuf[zeros..][0..digits.len], digits);
        break :blk pbuf[0 .. zeros + digits.len];
    } else digits;
    assert(padded.len > s); // at least one whole digit
    const whole = padded[0 .. padded.len - s];
    const frac = std.mem.trimEnd(u8, padded[padded.len - s ..], "0");
    var out: std.ArrayList(u8) = .empty;
    if (m < 0 and (!std.mem.eql(u8, whole, "0") or frac.len > 0)) try out.append(arena, '-');
    try out.appendSlice(arena, whole);
    if (frac.len > 0) {
        try out.append(arena, '.');
        try out.appendSlice(arena, frac);
    }
    assert(format.isNumber(out.items));
    return out.items;
}

test "snapping is exact decimal" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const cases = [_][4][]const u8{
        .{ "0.153", "0.005", "0", "0.155" },  .{ "0.152", "0.005", "0", "0.15" },
        .{ "0.1525", "0.005", "0", "0.155" }, .{ "-0.1525", "0.005", "0", "-0.155" },
        .{ "7", "2", "0", "8" },              .{ "0.4", "1", "0", "0" },
        .{ "-0.4", "1", "0", "0" },           .{ "1.07", "0.1", "0.15", "1.05" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[3], (try snapTo(ar, c[0], c[1], c[2])).?);
    try std.testing.expectEqual(null, try snapTo(ar, "1u", "0.1", "0"));
    try std.testing.expectEqual(null, try snapTo(ar, "1", "0", "0"));
    try std.testing.expectEqual(null, try snapTo(ar, "1", "-1", "0"));
    try std.testing.expectEqual(null, try snapTo(ar, "1", "w", "0"));
}

test "param facts choose grid then step" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    var p: ParamFacts = .{ .name = "L", .grid = "0.005", .step = "1" };
    try std.testing.expectEqualStrings("0.15", (try p.snap(ar, "0.151")).?);
    try std.testing.expectEqual(null, try p.snap(ar, "0.15"));
    p.grid = "lambda";
    try std.testing.expectEqual(null, try p.snap(ar, "2.6"));
    p.grid = null;
    p.min = "0.5";
    try std.testing.expectEqualStrings("2.5", (try p.snap(ar, "2.6")).?);
    p.min = "lmin";
    try std.testing.expectEqual(null, try p.snap(ar, "2.6"));
}
