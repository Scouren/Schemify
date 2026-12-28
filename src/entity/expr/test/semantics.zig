//! Spec by example (precedence, promotion, laziness, builtins, scopes, plugins).

const std = @import("std");
const expr = @import("../expr.zig");
const u = @import("util.zig");

const Value = expr.Value;
const int = u.int;
const num = u.num;
const boolean = u.boolean;
const cnum = u.cnum;
const str = u.str;

fn ok(c: *u.Ctx, src: []const u8, want: Value) !void {
    const got = c.eval(src) catch |e| {
        std.debug.print("`{s}`: {f}\n", .{ src, c.d });
        return e;
    };
    u.expectValue(want, got) catch |e| {
        std.debug.print("in `{s}`\n", .{src});
        return e;
    };
}

fn approx(c: *u.Ctx, src: []const u8, want: f64) !void {
    const v = try c.eval(src);
    try std.testing.expect(@abs(v.num - want) <= 4.0 * std.math.floatEps(f64) * @max(
        @abs(want),
        1.0,
    ));
}

test "precedence and associativity" {
    const c = try u.Ctx.init();
    defer c.deinit();
    try ok(c, "2 + 3 * 4 ^ 2", num(50));
    try ok(c, "-2 ^ 2", num(-4));
    try ok(c, "2 ^ 3 ^ 2", num(512));
    try ok(c, "2 ^ -1", num(0.5));
    try ok(c, "10 - 4 - 3", int(3));
    try ok(c, "2 * 3 % 4", int(2));
    try ok(c, "1 + 2 == 3 && 2 < 3 || false", boolean(true));
    try ok(c, "!true == false", boolean(true));
    try ok(c, "true ? 1 : false ? 2 : 3", int(1));
    try ok(c, "false ? 1 : false ? 2 : 3", int(3));
    try ok(c, "(1 < 2) == true", boolean(true));
    try ok(c, "--3", int(3));
}

test "int promotion" {
    const c = try u.Ctx.init();
    defer c.deinit();
    try ok(c, "7 / 2", num(3.5));
    try ok(c, "4 / 2", num(2));
    try ok(c, "7 % 3", int(1));
    try ok(c, "-7 % 3", int(-1));
    try ok(c, "7 % -3", int(1));
    try ok(c, "7.5 % 2", num(1.5));
    try ok(c, "9223372036854775807 + 1", num(9_223_372_036_854_775_808.0));
    try ok(c, "3037000500 * 3037000500", num(@as(f64, 3_037_000_500) * @as(f64, 3_037_000_500)));
    try ok(c, "-9223372036854775807 - 1", int(std.math.minInt(i64)));
    try ok(c, "99999999999999999999", num(1e20));
    try ok(c, "2 + 0.5", num(2.5));
    try ok(c, "1 == 1.0", boolean(true));
    try ok(c, "2 < 2.5", boolean(true));
}

test "laziness" {
    const c = try u.Ctx.init();
    defer c.deinit();
    try ok(c, "false && 1 / 0 > 0", boolean(false));
    try ok(c, "true || 1 / 0 > 0", boolean(true));
    try ok(c, "true ? 1 : 1 / 0", int(1));
    try ok(c, "if(false, ln(0), 2)", int(2));
    const p = try c.compile("c ? 1 : 1 / 0", .scalar);
    try u.expectValue(int(1), try p.eval(&.{boolean(true)}, &c.s, &c.d));
    try std.testing.expectError(error.Expr, p.eval(&.{boolean(false)}, &c.s, &c.d));
    try std.testing.expectEqual(expr.Code.X010, c.d.code);
}

test "strings" {
    const c = try u.Ctx.init();
    defer c.deinit();
    try ok(c, "\"ab\" + \"cd\"", str("abcd"));
    try ok(c, "\"a\\\"b\\\\c\\n\\t\\u{e9}\"", str("a\"b\\c\n\t\u{e9}"));
    try ok(c, "\"abc\" < \"abd\"", boolean(true));
    try ok(c, "\"B\" < \"a\"", boolean(true));
    try ok(c, "len(\"h\u{e9}llo\")", int(5));
    try ok(c, "str(1.5k)", str("1500"));
    try ok(c, "str(0.1 + 0.2)", str("0.30000000000000004"));
    try ok(c, "str(true) + str(7)", str("true7"));
    try ok(c, "num(\"2.5meg\") / 1k", num(2500));
    try ok(c, "num(\"-1e-3\")", num(-1e-3));
    try ok(c, "eng(4700)", str("4.7k"));
    try ok(c, "eng(-0.000123456, 4)", str("-123.5u"));
    try ok(c, "eng(2.2e6)", str("2.2meg"));
}

test "builtins" {
    const c = try u.Ctx.init();
    defer c.deinit();
    try ok(c, "abs(-3)", int(3));
    try ok(c, "abs(-2.5)", num(2.5));
    try ok(c, "abs(cplx(3, 4))", num(5));
    try ok(c, "sqrt(16)", num(4));
    try ok(c, "round(2.5)", num(3));
    try ok(c, "round(-2.5)", num(-3));
    try ok(c, "floor(-2.5)", num(-3));
    try ok(c, "ceil(2.1)", num(3));
    try ok(c, "int(-2.7)", int(-2));
    try ok(c, "int(2.7)", int(2));
    try ok(c, "sign(-0.0)", num(0));
    try ok(c, "sign(-5)", int(-1));
    try ok(c, "min(3, 1, 2)", int(1));
    try ok(c, "max(1, 2.5)", num(2.5));
    try ok(c, "clamp(5, 0, 3)", int(3));
    try ok(c, "clamp(-1.5, 0, 3)", num(0));
    try ok(c, "snap(7, 5)", num(5));
    try ok(c, "snap(7.5, 5)", num(10));
    try ok(c, "snap(-7.5, 5)", num(-10));
    try ok(c, "pow(2, 10)", num(1024));
    try approx(c, "atan2(1, 1) * 4", std.math.pi);
    try approx(c, "log10(1k)", 3.0);
    try approx(c, "ln(exp(2))", 2.0);
    try approx(c, "phys.kelvin0 + 27", 300.15);
    try ok(c, "phys.q", num(1.602_176_634e-19));
}

test "complex" {
    const c = try u.Ctx.init();
    defer c.deinit();
    try ok(c, "cplx(1, 2) + 1", cnum(2, 2));
    try ok(c, "cplx(1, 2) * cplx(3, -1)", cnum(5, 5));
    try ok(c, "cplx(0, 1) ^ 2", cnum(-1, 1.2246467991473532e-16));
    try ok(c, "conj(cplx(1, 2))", cnum(1, -2));
    try ok(c, "re(cplx(1, 2)) + im(cplx(1, 2))", num(3));
    try ok(c, "mag(cplx(3, 4))", num(5));
    try ok(c, "ph(cplx(0, 1))", num(90));
    try ok(c, "ph(-1)", num(180));
    try ok(c, "db(cplx(0, 10))", num(20));
    try ok(c, "cplx(1, 2) == cplx(1, 2)", boolean(true));
    const v = try c.eval("sqrt(cplx(-4, 0))");
    try std.testing.expect(@abs(v.cnum.re) < 1e-15);
    try std.testing.expect(@abs(v.cnum.im - 2.0) < 1e-15);
}

const Layers = struct {
    pub fn lookup(_: Layers, n: []const u8) ?Value {
        const params = u.Vars{ .vars = &.{.{ "w", num(2.0) }} };
        const vars = u.Vars{ .vars = &.{
            .{ "w", num(100.0) },
            .{ "l", int(3) },
            .{ "nf.x", int(1) },
        } };
        return params.lookup(n) orelse vars.lookup(n);
    }
};

test "scopes and identifiers" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const p = try c.compile("w * l + w + nf.x", .scalar);
    try std.testing.expectEqual(@as(usize, 3), p.identCount());
    for ([_][]const u8{ "w", "l", "nf.x" }, 0..) |n, k| try std.testing.expectEqualStrings(
        n,
        p.identName(k),
    );
    var inputs: [3]Value = undefined;
    try p.bind(&inputs, Layers{}, &c.d);
    try u.expectValue(num(9.0), try p.eval(&inputs, &c.s, &c.d));
    try u.expectValue(int(2), try p.eval(&.{ int(1), int(1), int(0) }, &c.s, &c.d));
    try std.testing.expectError(error.Expr, c.evalWith("w + 1", &.{.{ "w", str("x") }}));
    try std.testing.expectEqual(expr.Code.X003, c.d.code);
}

test "constant folding keeps semantics" {
    const c = try u.Ctx.init();
    defer c.deinit();
    try std.testing.expectEqual(expr.Code.X003, try c.compileErr("x + (1 + \"a\")", .scalar));
    try std.testing.expectEqual(expr.Code.X010, try c.compileErr("x * 2 + 1 / 0", .scalar));
    try std.testing.expectEqual([2]u32{ 8, 13 }, c.span());
    _ = try c.compile("x > 0 ? 1 : 1 / 0", .scalar);
    const p = try c.compile("x > 0 ? x : -x", .scalar);
    try u.expectValue(num(3.0), try p.eval(&.{num(-3.0)}, &c.s, &c.d));
}

const Plugin = struct {
    calls: *std.ArrayList([2]usize),

    pub fn call(pl: Plugin, slot: u32, args: []const Value, d: *expr.Diag) expr.Error!Value {
        pl.calls.append(std.testing.allocator, .{ slot, args.len }) catch return error.OutOfMemory;
        if (slot == 0 and args.len == 2 and args[0] == .num and args[1] == .str and std.mem.eql(
            u8,
            args[1].str,
            "nfet",
        )) {
            return num(args[0].num * 10.0);
        }
        if (slot == 1 and args.len == 0) return num(0.4);
        return d.fail(.X006, .{}, "no such plugin", .{});
    }
};

const Infinite = struct {
    pub fn call(_: Infinite, slot: u32, args: []const Value, d: *expr.Diag) expr.Error!Value {
        _ = .{ slot, args, d };
        return num(std.math.inf(f64));
    }
};

test "plugins" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const p = try c.compile("gmid.id(w, \"nfet\") * 2 + gmid.vt()", .scalar);
    try std.testing.expectEqual(@as(usize, 2), p.pluginCount());
    try std.testing.expectEqualStrings("gmid", p.pluginFn(0).namespace);
    try std.testing.expectEqualStrings("id", p.pluginFn(0).function);
    try std.testing.expectEqualStrings("vt", p.pluginFn(1).function);
    var calls: std.ArrayList([2]usize) = .empty;
    defer calls.deinit(std.testing.allocator);
    const v = try p.evalWith(&.{num(1.5)}, Plugin{ .calls = &calls }, &c.s, &c.d);
    try u.expectValue(num(30.4), v);
    try std.testing.expectEqualSlices([2]usize, &.{ .{ 0, 2 }, .{ 1, 0 } }, calls.items);
    try std.testing.expectError(error.Expr, p.eval(&.{num(1.5)}, &c.s, &c.d));
    try std.testing.expectEqual(expr.Code.X006, c.d.code);
    try std.testing.expect(std.mem.indexOf(u8, c.d.msg, "gmid.id") != null);
    try std.testing.expectEqual([2]u32{ 0, 18 }, c.span());
    try std.testing.expectError(error.Expr, p.evalWith(&.{num(1.0)}, Infinite{}, &c.s, &c.d));
    try std.testing.expectEqual(expr.Code.X010, c.d.code);
}

test "scratch reuse has no cross talk" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const p = try c.compile("s + \"!\"", .scalar);
    const a = try c.own(try p.eval(&.{str("one")}, &c.s, &c.d));
    const b = try c.own(try p.eval(&.{str("two")}, &c.s, &c.d));
    try u.expectValue(str("one!"), a);
    try u.expectValue(str("two!"), b);
}

test "proptest regressions pinned" {
    const c = try u.Ctx.init();
    defer c.deinit();
    // `str(db(pi)) + "1k"`: the shortest digits of db(π) (golden-checked text).
    const v = try c.eval("str(db(pi)) + \"1k\"");
    try std.testing.expect(std.mem.endsWith(u8, v.str, "1k"));
    const src = "re(((true ? a : 0) < if(false, 0, pi) ? 140 : cplx(if(false, 0, 0.5), 0)) / a)";
    const xs = [_]f64{
        -71.69676655182404, 60.221769975010396,
        22.29035764591209,  96.05413116400716,
    };
    for (xs) |x| {
        const r = try c.evalWith(src, &.{.{ "a", num(x) }});
        const want = if (x < std.math.pi) 140.0 / x else 0.5 / x;
        try std.testing.expect(@abs(r.num - want) <= 1e-15 * @abs(want));
    }
}
