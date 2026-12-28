//! The suffix table (exhaustive) and canonical text (round trip over random f64 with the same case
//! counts, seeded).
// tidy: allow-file(allocation-in-loop) test data generation, sized per case
// tidy: allow-file(missing-reserve) test data generation, sized per case

const std = @import("std");
const assert = std.debug.assert;
const expr = @import("../expr.zig");
const u = @import("util.zig");
const nt = expr.num_text;

const Code = expr.Code;

const table = [_]struct { []const u8, i32 }{
    .{ "f", -15 }, .{ "p", -12 }, .{ "n", -9 },  .{ "u", -6 }, .{ "\u{b5}", -6 },
    .{
        "\u{3bc}",
        -6,
    },
    .{ "m", -3 },  .{ "k", 3 },   .{ "meg", 6 }, .{ "g", 9 },  .{ "t", 12 },
};

fn canon(buf: *[nt.num_text_max]u8, x: f64) []const u8 {
    return nt.formatNum(buf, x);
}

test "canonical examples (strings)" {
    const c = try u.Ctx.init();
    defer c.deinit();
    try u.expectValue(u.str("1000000000000000000"), try c.eval("str(1000000000000000000)"));
    try u.expectValue(u.str("1e18"), try c.eval("str(1e18)"));
}

test "num(str(x)) == x for 20 000 random bit patterns" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const p = try c.compile("num(str(x)) == x", .scalar);
    var rng = std.Random.DefaultPrng.init(0x5eed_0001);
    var n: usize = 0;
    while (n < 20_000) {
        const x: f64 = @bitCast(rng.random().int(u64));
        if (!std.math.isFinite(x)) continue;
        n += 1;
        var b: [nt.num_text_max]u8 = undefined;
        const t = canon(&b, x);
        const back = nt.parseNum(t).ok;
        try std.testing.expect(back == x);
        try std.testing.expect(std.mem.indexOfScalar(u8, t, '+') == null);
        try std.testing.expect(std.mem.indexOf(u8, t, ".e") == null);
        try std.testing.expect(t[t.len - 1] != '.');
        try u.expectValue(u.boolean(true), try p.eval(&.{u.num(x)}, &c.s, &c.d));
    }
}

fn eng(c: *u.Ctx, x: f64, digits: usize) ![]const u8 {
    var b: [nt.num_text_max]u8 = undefined;
    const src = try std.fmt.allocPrint(c.a(), "eng({s}, {d})", .{ canon(&b, x), digits });
    return (try c.eval(src)).str;
}

test "eng reads back" {
    const c = try u.Ctx.init();
    defer c.deinit();
    var rng = std.Random.DefaultPrng.init(0x5eed_0002);
    for (0..256) |_| {
        const x = (rng.random().float(f64) * 2.0 - 1.0) * 1e20;
        const digits = rng.random().intRangeAtMost(u32, 1, 17);
        var b: [nt.num_text_max]u8 = undefined;
        const src = try std.fmt.allocPrint(c.a(), "num(eng({s}, {d}))", .{ canon(&b, x), digits });
        const y = (try c.eval(src)).num;
        const tol = @abs(x) * std.math.pow(
            f64,
            10.0,
            1.0 - @as(f64, @floatFromInt(digits)),
        ) + 1e-300;
        try std.testing.expect(@abs(y - x) <= tol);
    }
}

test "eng is narrow and reads back over all f64" {
    const c = try u.Ctx.init();
    defer c.deinit();
    var rng = std.Random.DefaultPrng.init(0x5eed_0003);
    var n: usize = 0;
    while (n < 256) {
        const x: f64 = @bitCast(rng.random().int(u64));
        if (!std.math.isFinite(x)) continue;
        n += 1;
        const digits = rng.random().intRangeAtMost(usize, 1, 17);
        const t = try eng(c, x, digits);
        try std.testing.expect(t.len <= digits + 7);
        const y = nt.parseNum(t).ok;
        const tol = @abs(x) * std.math.pow(
            f64,
            10.0,
            1.0 - @as(f64, @floatFromInt(digits)),
        ) + @as(f64, @bitCast(@as(u64, 1)));
        try std.testing.expect(@abs(y - x) <= tol);
    }
}

test "eng beyond the suffixes is scientific" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const max = std.math.floatMax(f64);
    const cases = [_]struct { f64, usize, []const u8 }{
        .{ 1e-20, 3, "1e-20" },
        .{
            -1.234e-19,
            4,
            "-1.234e-19",
        },
        .{ 1e-18, 4, "0.001f" },
        .{ 9.99e-19, 3, "9.99e-19" },
        .{
            9.9996e-19,
            4,
            "0.001f",
        },
        .{ 1.5e15, 3, "1500t" },
        .{
            999.94e15,
            4,
            "999900t",
        },
        .{ 999.95e15, 4, "1e18" },
        .{ 1e18, 4, "1e18" },
        .{ 1e300, 3, "1e300" },
        .{
            @bitCast(@as(u64, 1)),
            4,
            "4.941e-324",
        },
        .{ max, 4, "1.797e308" },
        .{ max, 1, "1e308" },
        .{
            -max,
            17,
            "-1.7976931348623157e308",
        },
    };
    for (cases) |k| {
        const got = try eng(c, k[0], k[1]);
        if (!std.mem.eql(u8, got, k[2])) std.debug.print(
            "eng({e}, {d}) = {s}\n",
            .{ k[0], k[1], got },
        );
        try std.testing.expectEqualStrings(k[2], got);
    }
}

fn literal(c: *u.Ctx, src: []const u8) !f64 {
    const v = try c.eval(src);
    return switch (v) {
        .num => |x| x,
        .int => |x| @floatFromInt(x),
        else => error.TestUnexpectedResult,
    };
}

fn literalCode(c: *u.Ctx, src: []const u8) !?Code {
    _ = literal(c, src) catch |e| {
        if (e == error.Expr) return c.d.code;
        return e;
    };
    return null;
}

/// Every ASCII casing of `s` (non-letters kept).
fn casings(a: std.mem.Allocator, s: []const u8) ![]const []const u8 {
    assert(s.len > 0);
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(a, "");
    for (s) |ch| {
        var next: std.ArrayList([]const u8) = .empty;
        for (out.items) |p| {
            if (std.ascii.isAlphabetic(ch)) {
                try next.append(
                    a,
                    try std.fmt.allocPrint(a, "{s}{c}", .{ p, std.ascii.toLower(ch) }),
                );
                try next.append(
                    a,
                    try std.fmt.allocPrint(a, "{s}{c}", .{ p, std.ascii.toUpper(ch) }),
                );
            } else try next.append(a, try std.fmt.allocPrint(a, "{s}{c}", .{ p, ch }));
        }
        out = next;
    }
    return out.items;
}

fn inTable(s: []const u8) bool {
    for (table) |t| if (std.ascii.eqlIgnoreCase(t[0], s)) return true;
    return false;
}

test "SI suffix table exhaustive" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const a = c.a();
    const mantissas = [_][]const u8{ "1", "2.5", ".5", "3e2", "7E-1", "12.75e+3" };
    for (table) |row| for (try casings(a, row[0])) |spelled| {
        for (mantissas) |mant| {
            const ei = std.mem.indexOfAny(u8, mant, "eE");
            const m = if (ei) |i| mant[0..i] else mant;
            const e: i32 = if (ei) |i| try std.fmt.parseInt(i32, mant[i + 1 ..], 10) else 0;
            const want = try std.fmt.parseFloat(
                f64,
                try std.fmt.allocPrint(a, "{s}e{d}", .{ m, e + row[1] }),
            );
            const src = try std.fmt.allocPrint(a, "{s}{s}", .{ mant, spelled });
            try std.testing.expectEqual(want, try literal(c, src));
            try std.testing.expectEqual(want, nt.parseNum(src).ok);
        }
        for ([_][]const u8{ "a", "x", "F", "V", "0", "9", "_", "\u{b5}", "meg", "s" }) |tail| {
            const both = try std.fmt.allocPrint(a, "{s}{s}", .{ spelled, tail });
            if (inTable(both)) continue;
            const src = try std.fmt.allocPrint(a, "1{s}", .{both});
            try std.testing.expectEqual(@as(?Code, .X001), try literalCode(c, src));
        }
    };
    for (try casings(a, "mil")) |spelled| {
        try std.testing.expectEqual(
            10.0 * 25.4e-6,
            try literal(c, try std.fmt.allocPrint(a, "10{s}", .{spelled})),
        );
        try std.testing.expectEqual(
            @as(?Code, .X001),
            try literalCode(c, try std.fmt.allocPrint(a, "1{s}s", .{spelled})),
        );
    }
    for ("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ") |ch| {
        const src = try std.fmt.allocPrint(a, "1{c}", .{ch});
        const good = (try literalCode(c, src)) == null;
        try std.testing.expectEqual(inTable(&.{ch}), good);
    }
    try std.testing.expectEqual(@as(f64, 1e-3), try literal(c, "1M"));
    try std.testing.expectEqual(@as(f64, 1e6), try literal(c, "1MEG"));
    try std.testing.expectEqual(@as(f64, 2.5e-12), try literal(c, "2.5p"));
    try std.testing.expectEqual(@as(f64, 0.3e-6), try literal(c, "0.3u"));
    try std.testing.expectEqual(@as(f64, 1.0), try literal(c, "1e-3k"));
}
