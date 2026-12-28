//! Every code, with spans where they matter.

const std = @import("std");
const expr = @import("../expr.zig");
const u = @import("util.zig");

const Code = expr.Code;
const Value = expr.Value;

fn eq(c: *u.Ctx, want: Code, src: []const u8, mode: expr.Mode) !void {
    const got = try c.compileErr(src, mode);
    if (got != want) std.debug.print("`{s}`: {f}\n", .{ src, c.d });
    try std.testing.expectEqual(want, got);
}

test "X001 number literals" {
    const c = try u.Ctx.init();
    defer c.deinit();
    for ([_][]const u8{
        "1x",  "2.5megs", "1.",                     "1e", "1e+", "1E-x", "10nF", "1kk",
        "1_0", "3meg2",
        "1µF",
        "4mi", "1e400",   "1e99999999999999999999",
    }) |src| try eq(c, .X001, src, .scalar);
    try eq(c, .X001, "a + 10nF", .scalar);
    try std.testing.expectEqual([2]u32{ 4, 8 }, c.span());
    try std.testing.expect(std.mem.indexOf(u8, c.d.msg, "10nF") != null);
    try std.testing.expectEqual(Code.X004, try c.code("1 + num(s)"));
    try std.testing.expectError(error.Expr, c.evalWith("1 + num(s)", &.{.{ "s", u.str("12abc") }}));
    try std.testing.expectEqual(Code.X001, c.d.code);
    try std.testing.expectEqual([2]u32{ 4, 10 }, c.span());
    for ([_][]const u8{ "", "-", "abc", " 1", "1 ", "1e", "--1", "1k2", "0x10" }) |s| {
        try std.testing.expect(expr.num_text.parseNum(s) == .err);
        try std.testing.expectError(error.Expr, expr.num_text.parseNumDiag(s, &c.d));
        try std.testing.expectEqual(Code.X001, c.d.code);
    }
}

fn repeat(
    a: std.mem.Allocator,
    parts: []const []const u8,
    n: usize,
    mid: []const u8,
    tail: []const []const u8,
    m: usize,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..n) |_| for (parts) |p| try out.appendSlice(a, p);
    try out.appendSlice(a, mid);
    for (0..m) |_| for (tail) |p| try out.appendSlice(a, p);
    return out.items;
}

test "X002 limits" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const a = c.a();
    _ = try c.compile(try repeat(a, &.{"("}, 255, "1", &.{")"}, 255), .scalar);
    try eq(c, .X002, try repeat(a, &.{"("}, 256, "1", &.{")"}, 256), .scalar);
    try eq(c, .X002, try repeat(a, &.{"-"}, 300, "1", &.{}, 0), .scalar);
    try eq(c, .X002, try repeat(a, &.{}, 0, "2", &.{"^2"}, 300), .scalar);
    _ = try c.compile(try repeat(a, &.{}, 0, "-x", &.{"+x"}, 32_767), .scalar);
    try eq(c, .X002, try repeat(a, &.{}, 0, "-x", &.{"+x"}, 32_768), .scalar);
    const big = try repeat(a, &.{}, 0, "\"", &.{"a"}, (1 << 20) + 1);
    try eq(c, .X002, try std.mem.concat(a, u8, &.{ big, "\"" }), .scalar);
    const half = try repeat(a, &.{}, 0, "", &.{"b"}, (1 << 19) + 1);
    try std.testing.expectError(error.Expr, c.evalWith("s + s", &.{.{ "s", u.str(half) }}));
    try std.testing.expectEqual(Code.X002, c.d.code);
}

test "X003 types" {
    const c = try u.Ctx.init();
    defer c.deinit();
    for ([_][]const u8{
        "1 + \"a\"",      "!1",              "true + 1",       "1 ? 2 : 3",       "\"a\" < 1",
        "cplx(1, 2) < 1", "cplx(1, 2) == 1", "cplx(1, 2) % 2", "str(cplx(1, 0))", "len(3)",
        "if(1, 2, 3)",    "1 && true",       "true && 1",      "false || 2",      "-true",
        "\"a\" * 2",      "floor(\"x\")",    "eng(1, 0)",      "eng(1, 2.5)",     "min(1, true)",
    }) |src| {
        const got = try c.code(src);
        if (got != .X003) std.debug.print("`{s}`: {f}\n", .{ src, c.d });
        try std.testing.expectEqual(Code.X003, got);
    }
    try std.testing.expectError(error.Expr, c.evalWith("1 + x * 2", &.{.{ "x", u.boolean(true) }}));
    try std.testing.expectEqual(Code.X003, c.d.code);
    try std.testing.expectEqual([2]u32{ 4, 9 }, c.span());
    try eq(c, .X003, "v(1 + 2)", .calc);
}

test "X004 unknown identifier" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const p = try c.compile("1 + width * 2", .scalar);
    var out: [1]Value = undefined;
    try std.testing.expectError(error.Expr, p.bind(&out, u.Vars{ .vars = &.{} }, &c.d));
    try std.testing.expectEqual(Code.X004, c.d.code);
    try std.testing.expectEqual([2]u32{ 4, 9 }, c.span());
    try std.testing.expect(std.mem.indexOf(u8, c.d.msg, "width") != null);
    try eq(c, .X004, "phys.nope", .scalar);
}

const Names = struct {
    names: []const []const u8,
    pub fn name(n: Names, k: u32) []const u8 {
        return n.names[k];
    }
};

test "X005 cycle" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const e = expr.cycleDiag(&.{ 2, 0 }, Names{ .names = &.{ "a", "b", "c" } }, &c.d);
    try std.testing.expectEqual(error.Expr, e);
    try std.testing.expectEqual(Code.X005, c.d.code);
    try std.testing.expectEqualStrings("dependency cycle: c -> a -> c", c.d.msg);
}

test "X006 unknown function" {
    const c = try u.Ctx.init();
    defer c.deinit();
    try eq(c, .X006, "foo(1)", .scalar);
    try eq(c, .X006, "Sin(1)", .scalar);
    try eq(c, .X006, "1 + deriv(x)", .scalar);
    try std.testing.expectEqual([2]u32{ 4, 12 }, c.span());
    try eq(c, .X006, "v(out)", .scalar);
    try eq(c, .X006, "phys.k(1)", .scalar);
    try std.testing.expectEqual(Code.X006, try c.code("gmid.lookup(1)"));
    _ = try c.compile("deriv(v(out))", .calc);
}

test "X007 is a warning" {
    try std.testing.expect(Code.X007.isWarning());
    try std.testing.expect(!Code.X004.isWarning());
}

test "X008 arity" {
    const c = try u.Ctx.init();
    defer c.deinit();
    for ([_][]const u8{
        "sin(1, 2)",   "min(1)", "atan2(1)",     "if(true, 1)",
        "clamp(1, 2)", "eng()",  "pow(1, 2, 3)",
    }) |src| {
        try eq(c, .X008, src, .scalar);
    }
    try eq(c, .X008, "x(1)", .calc);
    try eq(c, .X008, "cross(v(a))", .calc);
    try eq(c, .X008, "p.f(1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1)", .scalar);
    _ = try c.compile("p.f(1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1)", .scalar);
}

test "X009 parse" {
    const c = try u.Ctx.init();
    defer c.deinit();
    for ([_][]const u8{
        "",      "   ",   "1 +",   "(1",      "1)",            "1 2",       "a < b < c", "a = b",
        "a & b", "a | b", "\"abc", "\"\\q\"", "\"\\u{d800}\"", "\"\\u{}\"", "+1",        "1 ? 2",
        "f(1,)", "(,)",   "a.b.c", "$x",      "1 ? 2 : ",      "true(1)",   "3(4)",
    }) |src| try eq(c, .X009, src, .scalar);
    try eq(c, .X009, "1 + * 2", .scalar);
    try std.testing.expectEqual([2]u32{ 4, 5 }, c.span());
    try eq(c, .X009, "a == b == c", .scalar);
    try std.testing.expect(std.mem.indexOf(u8, c.d.msg, "chain") != null);
    for ([_][]const u8{ "{", "{}", "{ }", "a}b", "{1 +}", "x {a" }) |t| {
        try std.testing.expectError(error.Expr, expr.Template.parse(c.a(), t, &c.d));
        try std.testing.expectEqual(Code.X009, c.d.code);
    }
}

test "X010 non-finite" {
    const c = try u.Ctx.init();
    defer c.deinit();
    for ([_][]const u8{
        "1 / 0",        "0 / 0",         "ln(0)",      "sqrt(-1)",
        "exp(1000)",    "1e300 * 1e300", "int(1e300)", "asin(2)",
        "(-8) ^ (1/3)", "db(0)",         "snap(1, 0)", "0 ^ -1",
        "1 % 0",
    }) |src| {
        const got = try c.code(src);
        if (got != .X010) std.debug.print("`{s}`: {f}\n", .{ src, c.d });
        try std.testing.expectEqual(Code.X010, got);
    }
    try std.testing.expectError(error.Expr, c.evalWith("2 * (1 / x)", &.{.{ "x", u.int(0) }}));
    try std.testing.expectEqual([2]u32{ 5, 10 }, c.span());
    try std.testing.expectError(
        error.Expr,
        c.evalWith("x", &.{.{ "x", u.num(std.math.nan(f64)) }}),
    );
    try std.testing.expectEqual(Code.X010, c.d.code);
    try std.testing.expectError(
        error.Expr,
        c.evalWith("x", &.{.{ "x", u.cnum(0, std.math.inf(f64)) }}),
    );
    try std.testing.expectEqual(Code.X010, c.d.code);
}

fn calcErr(c: *u.Ctx, p: *const expr.Program, plot: expr.Plot) !Code {
    if (p.evalCalcPlain(&.{}, plot, &c.s, &c.d)) |_| return error.TestUnexpectedResult else |e| {
        if (e != error.Expr) return e;
        return c.d.code;
    }
}

test "X011 axes" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const p = try c.compile("v(a) + v(b)", .calc);
    const x = [_]f64{ 0, 1, 2 };
    const a = [_]f64{ 1, 2, 3 };
    const b = [_]f64{ 1, 2 };
    try std.testing.expectEqual(
        Code.X011,
        try calcErr(c, &p, .{ .x = &x, .signals = &.{ .{ .re = &a }, .{ .re = &b } } }),
    );
    const cols = [_]expr.Column{ .{ .re = &a }, .{ .re = &a } };
    const bad_steps = [_][]const expr.Step{ &.{
        .{ .start = 0, .end = 1 },
        .{ .start = 2, .end = 3 },
    }, &.{.{ .start = 0, .end = 2 }}, &.{.{ .start = 1, .end = 3 }} };
    for (bad_steps) |steps| {
        try std.testing.expectEqual(
            Code.X011,
            try calcErr(c, &p, .{ .x = &x, .steps = steps, .signals = &cols }),
        );
    }
    const q = try c.compile("fft(v(a)) + v(a)", .calc);
    const x8 = [_]f64{ 0, 1, 2, 3, 4, 5, 6, 7 };
    try std.testing.expectEqual(
        Code.X011,
        try calcErr(c, &q, .{ .x = &x8, .signals = &.{.{ .re = &x8 }} }),
    );
    const r = try c.compile("fft(v(a))", .calc);
    const one = [_]f64{1};
    try std.testing.expectEqual(
        Code.X011,
        try calcErr(c, &r, .{ .x = &one, .signals = &.{.{ .re = &one }} }),
    );
}

test "error display names code and span" {
    const c = try u.Ctx.init();
    defer c.deinit();
    try eq(c, .X009, "1 +", .scalar);
    var buf: [128]u8 = undefined;
    const s = try std.fmt.bufPrint(&buf, "{f}", .{c.d});
    try std.testing.expectEqualStrings("X009 at 3..3: unexpected end of expression", s);
    try std.testing.expectEqual(expr.Span{ .start = 3, .end = 3 }, c.d.span);
}
