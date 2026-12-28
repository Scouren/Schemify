//! Holes, escapes, canonical numbers, caller-bound netlist identifiers, error spans and atomicity,
//! segments, `spectre_source`.

const std = @import("std");
const expr = @import("../expr.zig");
const u = @import("util.zig");

const Code = expr.Code;
const Value = expr.Value;

fn render(c: *u.Ctx, src: []const u8, vars: []const u.Var) ![]const u8 {
    const t = try expr.Template.parse(c.a(), src, &c.d);
    const inputs = try c.a().alloc(Value, t.program.identCount());
    try t.program.bind(inputs, u.Vars{ .vars = vars }, &c.d);
    var out: std.ArrayList(u8) = .empty;
    try out.append(c.a(), '>');
    try t.render(inputs, &c.s, .{ .gpa = c.a(), .list = &out }, &c.d);
    return out.items[1..];
}

fn expectRender(c: *u.Ctx, src: []const u8, vars: []const u.Var, want: []const u8) !void {
    const got = render(c, src, vars) catch |e| {
        std.debug.print("`{s}`: {f}\n", .{ src, c.d });
        return e;
    };
    try std.testing.expectEqualStrings(want, got);
}

test "netlist line" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const vars = [_]u.Var{
        .{ "name", u.str("M1") }, .{ "pins", u.str("d g s b") },
        .{
            "model",
            u.str("nfet_01v8"),
        },
        .{ "w", u.num(1e-6) },    .{ "l", u.num(0.15e-6) },
        .{ "nf", u.int(2) },
    };
    try expectRender(
        c,
        "X{name} {pins} {model} w={w} l={l} nf={nf} m={nf > 1 ? 1 : 2}",
        &vars,
        "XM1 d g s b nfet_01v8 w=1e-6 l=1.5e-7 nf=2 m=1",
    );
}

test "escapes, strings and values" {
    const c = try u.Ctx.init();
    defer c.deinit();
    try expectRender(c, "{{literal}} {1+1}", &.{}, "{literal} 2");
    try expectRender(c, "}}{{", &.{}, "}{");
    try expectRender(c, "{\"a}b\" + \"{\"}", &.{}, "a}b{");
    try expectRender(c, "{\"q\\\"}\"}", &.{}, "q\"}");
    try expectRender(c, "{true} {2.5k} {0.1} {1/3}", &.{}, "true 2500 0.1 0.3333333333333333");
    try expectRender(c, "no holes", &.{}, "no holes");
    try expectRender(c, "", &.{}, "");
    try expectRender(c, "{ eng(r) }\u{3a9}", &.{.{ "r", u.num(4700) }}, "4.7k\u{3a9}");
}

test "identifiers are shared across holes" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const t = try expr.Template.parse(c.a(), "{a} {b} {a + b}", &c.d);
    try std.testing.expectEqual(@as(usize, 2), t.program.identCount());
    try std.testing.expectEqualStrings("a", t.program.identName(0));
    try std.testing.expectEqualStrings("b", t.program.identName(1));
}

test "errors and atomicity" {
    const c = try u.Ctx.init();
    defer c.deinit();
    try std.testing.expectError(error.Expr, expr.Template.parse(c.a(), "R1 {1 +} x", &c.d));
    try std.testing.expectEqual(Code.X009, c.d.code);
    try std.testing.expectEqual(@as(u32, 7), c.d.span.start);
    try std.testing.expectError(error.Expr, expr.Template.parse(c.a(), "R1 {foo(1)}", &c.d));
    try std.testing.expectEqual(Code.X006, c.d.code);
    try std.testing.expectEqual([2]u32{ 4, 10 }, c.span());
    const t = try expr.Template.parse(c.a(), "ok {x} {1/x}", &c.d);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(c.a(), "keep");
    try std.testing.expectError(
        error.Expr,
        t.render(&.{u.int(0)}, &c.s, .{ .gpa = c.a(), .list = &out }, &c.d),
    );
    try std.testing.expectEqual(Code.X010, c.d.code);
    try std.testing.expectEqualStrings("keep", out.items);
    try std.testing.expectError(error.Expr, render(c, "{cplx(1, 2)}", &.{}));
    try std.testing.expectEqual(Code.X003, c.d.code);
    try std.testing.expectError(error.Expr, render(c, "{missing}", &.{}));
    try std.testing.expectEqual(Code.X004, c.d.code);
}

test "segments spell the template" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const a = c.a();
    const cases = [_][2][]const u8{
        .{ "M{name} {D}", "M<name> <D>" },          .{ "{ D }{{x}}", "<D>{x}" },
        .{
            "{{[}} {B} ] [{A}] {C}",
            "{[} <B> ] [<A>] <C>",
        },
        .{ "[{(B)}] {true} {A}", "[<?>] <?> <A>" }, .{ "{\"D\"} {D+1} {D}", "<?> <?> <D>" },
        .{ "{pins}", "<pins>" },                    .{ "plain", "plain" },
    };
    for (cases) |k| {
        const t = try expr.Template.parse(a, k[0], &c.d);
        var spelled: std.ArrayList(u8) = .empty;
        var bare = true;
        for (0..t.segmentCount()) |i| switch (t.segment(i)) {
            .lit => |s| {
                try std.testing.expect(s.len > 0);
                try spelled.appendSlice(a, s);
            },
            .hole => |id| if (id) |slot| {
                try spelled.print(a, "<{s}>", .{t.program.identName(slot)});
            } else {
                bare = false;
                try spelled.appendSlice(a, "<?>");
            },
        };
        try std.testing.expectEqualStrings(k[1], spelled.items);
        if (!bare) continue;
        const vars = try a.alloc(u.Var, t.program.identCount());
        for (vars, 0..) |*v, i| {
            const n = t.program.identName(i);
            v.* = .{ n, u.str(try std.fmt.allocPrint(a, "<{s}>", .{n})) };
        }
        try expectRender(c, k[0], vars, k[1]);
    }
}

test "spectre_source in a template" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const t = "{name} ({p} {n}) vsource {spectre_source(value)}";
    try expectRender(c, t, &.{
        .{ "name", u.str("V1") },
        .{ "p", u.str("in") },
        .{ "n", u.str("0") },
        .{ "value", u.str("dc 0.9 ac 1 pulse(0 1.8 1n 1n 1n 5n 10n)") },
    }, "V1 (in 0) vsource dc=0.9 mag=1 type=pulse val0=0 val1=1.8 delay=1e-9 rise=1e-9 " ++
        "fall=1e-9 width=5e-9 period=1e-8");
    try std.testing.expectError(
        error.Expr,
        render(c, "{spectre_source(v)}", &.{.{ "v", u.str("sffm(0 1 1k)") }}),
    );
    try std.testing.expectEqual(Code.X009, c.d.code);
    try std.testing.expectError(
        error.Expr,
        render(c, "{spectre_source(v)}", &.{.{ "v", u.num(1.0) }}),
    );
    try std.testing.expectEqual(Code.X003, c.d.code);
}
