//! Calculator mode on analytic signals, with tolerances from the grid (deriv/integ, reductions,
//! at/cross/delay/settle, fft, margins, per-step semantics, column conditions, type errors, `op()`,
//! `at` with a per-step x).

const std = @import("std");
const assert = std.debug.assert;
const expr = @import("../expr.zig");
const u = @import("util.zig");
const libm = expr.libm;

const Code = expr.Code;
const Value = expr.Value;
const Step = expr.Step;
const pi = std.math.pi;
const freq = 3.0;

const Sig = struct { []const f64, []const f64 };

/// Evaluates `src` over signals named a, b, h by position on `x`.
fn calc(
    c: *u.Ctx,
    src: []const u8,
    x: []const f64,
    steps: []const Step,
    sigs: []const Sig,
) !expr.CalcResult {
    const p = try c.compile(src, .calc);
    const names = [_][]const u8{ "a", "b", "h" };
    const cols = try c.a().alloc(expr.Column, p.signalCount());
    for (cols, 0..) |*cl, k| {
        const n = p.signal(k).name;
        const idx = for (names, 0..) |m, i| {
            if (std.mem.eql(u8, m, n)) break i;
        } else unreachable; // known signal
        cl.* = .{ .re = sigs[idx][0], .im = sigs[idx][1] };
    }
    const inputs = try c.a().alloc(Value, p.identCount());
    @memset(inputs, u.num(0.5));
    return p.evalCalcPlain(inputs, .{ .x = x, .steps = steps, .signals = cols }, &c.s, &c.d);
}

fn col(r: anyerror!expr.CalcResult) !expr.ColumnOut {
    const v = try r;
    if (v != .column) return error.TestUnexpectedResult;
    return v.column;
}

fn calcCode(
    c: *u.Ctx,
    src: []const u8,
    x: []const f64,
    steps: []const Step,
    sigs: []const Sig,
) !Code {
    if (calc(c, src, x, steps, sigs)) |_| return error.TestUnexpectedResult else |e| {
        if (e != error.Expr) return e;
        return c.d.code;
    }
}

fn grid(a: std.mem.Allocator, n: usize, t_end: f64) ![]f64 {
    const x = try a.alloc(f64, n);
    for (x, 0..) |*v, i| v.* = t_end * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n - 1));
    return x;
}

fn sine(a: std.mem.Allocator, x: []const f64) ![]f64 {
    const y = try a.alloc(f64, x.len);
    for (y, x) |*v, t| v.* = libm.sin(2.0 * pi * freq * t);
    return y;
}

fn maxErr(v: []const f64, ctx: anytype) f64 {
    var m: f64 = 0.0;
    for (v, 0..) |x, i| m = @max(m, @abs(x - ctx.at(i)));
    return m;
}

const Zero = struct {
    fn at(_: Zero, _: usize) f64 {
        return 0.0;
    }
};

const none: []const f64 = &.{};

test "deriv and integ of sine" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const a = c.a();
    const x = try grid(a, 4001, 1.0);
    const y = try sine(a, x);
    const w = 2.0 * pi * freq;
    const d = try col(calc(c, "deriv(v(a))", x, &.{}, &.{.{ y, none }}));
    const Dcos = struct {
        x: []const f64,
        w: f64,
        fn at(s: @This(), i: usize) f64 {
            return s.w * libm.cos(s.w * s.x[i + 1]);
        }
    };
    try std.testing.expect(maxErr(d.re[1 .. x.len - 1], Dcos{ .x = x, .w = w }) < 1e-3 * w);
    const integ = try col(calc(c, "integ(v(a))", x, &.{}, &.{.{ y, none }}));
    const Icos = struct {
        x: []const f64,
        w: f64,
        fn at(s: @This(), i: usize) f64 {
            return (1.0 - libm.cos(s.w * s.x[i])) / s.w;
        }
    };
    try std.testing.expect(maxErr(integ.re, Icos{ .x = x, .w = w }) < 1e-5);
    const back = try col(calc(
        c,
        "integ(deriv(v(a))) - (v(a) - at(v(a), 0))",
        x,
        &.{},
        &.{.{ y, none }},
    ));
    try std.testing.expect(maxErr(back.re, Zero{}) < 2e-3);
    const lin = try col(calc(
        c,
        "deriv(2 * v(a) + 3) - 2 * deriv(v(a))",
        x,
        &.{},
        &.{.{ y, none }},
    ));
    try std.testing.expect(maxErr(lin.re, Zero{}) < 1e-9);
}

test "reductions" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const a = c.a();
    const x = try grid(a, 10_001, 1.0);
    const y = try sine(a, x);
    for (y) |*v| v.* = 2.0 * v.* + 0.5;
    const sig = [_]Sig{.{ y, none }};
    const one = struct {
        fn f(cc: *u.Ctx, src: []const u8, xx: []const f64, s: []const Sig) !f64 {
            return (try col(calc(cc, src, xx, &.{}, s))).re[0];
        }
    }.f;
    try std.testing.expect(@abs(try one(c, "avg(v(a))", x, &sig) - 0.5) < 1e-6);
    try std.testing.expect(@abs(try one(
        c,
        "rms(v(a) - avg(v(a)))",
        x,
        &sig,
    ) - 2.0 / @sqrt(2.0)) < 1e-6);
    try std.testing.expect(@abs(try one(c, "ymax(v(a))", x, &sig) - 2.5) < 1e-6);
    try std.testing.expect(@abs(try one(c, "ymin(v(a))", x, &sig) + 1.5) < 1e-6);
    try std.testing.expect(@abs(try one(c, "pp(v(a))", x, &sig) - 4.0) < 1e-6);
    const r = try col(calc(c, "avg(v(a))", x, &.{}, &sig));
    try std.testing.expectEqual(@as(usize, 1), r.axis.?.x.len);
}

fn one1(c: *u.Ctx, src: []const u8, x: []const f64, s: []const Sig) !f64 {
    return (try col(calc(c, src, x, &.{}, s))).re[0];
}

test "at cross delay settle" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const a = c.a();
    const x = try grid(a, 101, 10.0);
    const ramp = try a.alloc(f64, x.len);
    for (ramp, x) |*v, t| v.* = 2.0 * t - 5.0;
    try std.testing.expect(@abs(try one1(
        c,
        "at(v(a), 3.33)",
        x,
        &.{.{ ramp, none }},
    ) - (2.0 * 3.33 - 5.0)) < 1e-12);
    const neg = try a.alloc(f64, x.len);
    for (neg, ramp) |*v, r| v.* = -r;
    const z = try col(calc(c, "at(v(a), 3.33)", x, &.{}, &.{.{ ramp, neg }}));
    try std.testing.expectEqual(expr.ColumnKind.complex, z.kind);
    try std.testing.expect(@abs(z.re[0] - (2.0 * 3.33 - 5.0)) < 1e-12);
    try std.testing.expect(@abs(z.im[0] + z.re[0]) < 1e-12);
    try std.testing.expect(@abs(try one1(
        c,
        "cross(v(a), 0)",
        x,
        &.{.{ ramp, none }},
    ) - 2.5) < 1e-12);
    try std.testing.expectEqual(
        Code.X010,
        try calcCode(c, "cross(v(a), 0, -1)", x, &.{}, &.{.{ ramp, none }}),
    );
    try std.testing.expectEqual(
        Code.X010,
        try calcCode(c, "at(v(a), 11)", x, &.{}, &.{.{ ramp, none }}),
    );
    const shifted = try a.alloc(f64, x.len);
    for (shifted, x) |*v, t| v.* = 2.0 * (t - 1.5) - 5.0;
    try std.testing.expect(@abs(try one1(
        c,
        "delay(v(a), 0, v(b), 0)",
        x,
        &.{ .{ ramp, none }, .{ shifted, none } },
    ) - 1.5) < 1e-12);
    const xs = try grid(a, 20_001, 1.0);
    const s = try sine(a, xs);
    const ss = [_]Sig{.{ s, none }};
    const wants = [_]f64{ 1.0 / 36.0, 13.0 / 36.0, 25.0 / 36.0 };
    for (wants, 1..) |want, n| {
        const src = try std.fmt.allocPrint(a, "cross(v(a), 0.5, 1, {d})", .{n});
        try std.testing.expect(@abs(try one1(c, src, xs, &ss) - want) < 1e-6);
    }
    try std.testing.expect(@abs(try one1(c, "cross(v(a), 0.5, -1)", xs, &ss) - 5.0 / 36.0) < 1e-6);
    try std.testing.expect(@abs(try one1(c, "cross(v(a), 0.5)", xs, &ss) - 1.0 / 36.0) < 1e-6);
    const tau = 0.1;
    const xe = try grid(a, 100_001, 2.0);
    const e = try a.alloc(f64, xe.len);
    for (e, xe) |*v, t| v.* = 1.0 - libm.exp(-t / tau);
    const r = try one1(c, "settle(v(a), 0.01)", xe, &.{.{ e, none }});
    const want = -tau * libm.log(0.01 + libm.exp(-2.0 / tau));
    try std.testing.expect(@abs(r - want) < 1e-4);
}

test "fft finds the tone" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const a = c.a();
    const n = 256;
    const x = try a.alloc(f64, n);
    for (x, 0..) |*v, i| v.* = @as(f64, @floatFromInt(i)) / n;
    const y = try a.alloc(f64, n);
    for (y, x) |*v, t| v.* = 1.5 * libm.cos(2.0 * pi * 8.0 * t);
    const r = try col(calc(c, "mag(fft(v(a)))", x, &.{}, &.{.{ y, none }}));
    const axis = r.axis.?;
    var peak: usize = 0;
    for (r.re, 0..) |v, i| if (v > r.re[peak]) {
        peak = i;
    };
    const span = x[n - 1] - x[0];
    try std.testing.expect(@abs(axis.x[peak] - 8.0 / span) < 1e-9);
    try std.testing.expect(@abs(r.re[peak] - 1.5) < 0.05);
    const both = try col(calc(c, "fft(v(a)) - fft(v(a))", x, &.{}, &.{.{ y, none }}));
    for (both.re) |v| try std.testing.expectEqual(@as(f64, 0), v);
    for (both.im) |v| try std.testing.expectEqual(@as(f64, 0), v);
    try std.testing.expectEqual(expr.ColumnKind.complex, both.kind);
}

fn loopGain(a: std.mem.Allocator, f: []const f64) !Sig {
    assert(f.len > 0);
    const re = try a.alloc(f64, f.len);
    const im = try a.alloc(f64, f.len);
    for (f, re, im) |fv, *ro, *io| {
        var r: f64 = 1000.0;
        var i: f64 = 0.0;
        for ([_]f64{ 1e3, 1e5, 1e6 }) |pk| {
            const di = fv / pk;
            const d = 1.0 + di * di;
            const nr = (r + i * di) / d;
            i = (i - r * di) / d;
            r = nr;
        }
        ro.* = r;
        io.* = i;
    }
    return .{ re, im };
}

fn analyticMargins() [2]f64 {
    const S = struct {
        fn mag(f: f64) f64 {
            var p: f64 = 1.0;
            for ([_]f64{ 1e3, 1e5, 1e6 }) |pk| p *= @sqrt(1.0 + (f / pk) * (f / pk));
            return 1000.0 / p;
        }
        fn ph(f: f64) f64 {
            var s: f64 = 0.0;
            for ([_]f64{ 1e3, 1e5, 1e6 }) |pk| s += libm.atan(f / pk);
            return -s * expr.dmath.rad_to_deg;
        }
        fn solve(comptime g: fn (f64) f64) f64 {
            var lo: f64 = 1.0;
            var hi: f64 = 1e9;
            for (0..200) |_| {
                const mid = @sqrt(lo * hi);
                if (g(mid) > 0.0) lo = mid else hi = mid;
            }
            return lo;
        }
        fn g1(f: f64) f64 {
            return mag(f) - 1.0;
        }
        fn g2(f: f64) f64 {
            return ph(f) + 180.0;
        }
    };
    const fu = S.solve(S.g1);
    const f180 = S.solve(S.g2);
    assert(fu < f180);
    return .{ 180.0 + S.ph(fu), -20.0 * libm.log10(S.mag(f180)) };
}

test "stability margins" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const a = c.a();
    const f = try a.alloc(f64, 4001);
    for (f, 0..) |*v, i| v.* = libm.pow(10.0, @as(f64, @floatFromInt(i)) * 8.0 / 4000.0);
    const h = try loopGain(a, f);
    const m = analyticMargins();
    const sigs = [_]Sig{ .{ none, none }, .{ none, none }, h };
    try std.testing.expect(@abs(try one1(c, "phase_margin(v(h))", f, &sigs) - m[0]) < 0.05);
    try std.testing.expect(@abs(try one1(c, "gain_margin(v(h))", f, &sigs) - m[1]) < 0.05);
    const small_re = try a.dupe(f64, h[0]);
    const small_im = try a.dupe(f64, h[1]);
    for (small_re, small_im) |*r, *i| {
        r.* *= 1e-6;
        i.* *= 1e-6;
    }
    const small = [_]Sig{ .{ none, none }, .{ none, none }, .{ small_re, small_im } };
    try std.testing.expectEqual(Code.X010, try calcCode(c, "phase_margin(v(h))", f, &.{}, &small));
}

test "ugf, bw3db and slew" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const a = c.a();
    // One pole at 1 kHz, gain 100: 3 dB down there, unity at 1k * sqrt(100^2 - 1).
    const f = try a.alloc(f64, 801);
    const re = try a.alloc(f64, f.len);
    const im = try a.alloc(f64, f.len);
    for (f, re, im, 0..) |*v, *r, *i, k| {
        v.* = libm.pow(10.0, @as(f64, @floatFromInt(k)) / 100.0);
        const w = v.* / 1000.0;
        r.* = 100.0 / (1.0 + w * w);
        i.* = -100.0 * w / (1.0 + w * w);
    }
    const sigs = [_]Sig{ .{ none, none }, .{ none, none }, .{ re, im } };
    const ugf = try one1(c, "ugf(v(h))", f, &sigs);
    try std.testing.expectApproxEqRel(99995.0, ugf, 1e-3);
    const bw = try one1(c, "bw3db(v(h))", f, &sigs);
    try std.testing.expectApproxEqRel(1000.0, bw, 1e-3);
    // Never through unity: no answer, not a number.
    try std.testing.expectEqual(Code.X010, try calcCode(c, "ugf(v(h) * 1e-6)", f, &.{}, &sigs));
    // 0 to 2 in 1 us, then flat: 2 V/us; downwards it is negative.
    const t = [_]f64{ 0, 1e-6, 2e-6 };
    const up = [_]f64{ 0, 2, 2 };
    const down = [_]f64{ 2, 0, 0 };
    const tr = [_]Sig{ .{ &up, none }, .{ &down, none } };
    try std.testing.expectApproxEqRel(2e6, try one1(c, "slew(v(a))", &t, &tr), 1e-9);
    try std.testing.expectApproxEqRel(-2e6, try one1(c, "slew(v(b))", &t, &tr), 1e-9);
    const flat = [_]Sig{.{ &[_]f64{ 1, 1, 1 }, none }};
    try std.testing.expectEqual(Code.X010, try calcCode(c, "slew(v(a))", &t, &.{}, &flat));
}

test "per-step semantics" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const x = [_]f64{ 0, 1, 2, 0, 1, 2 };
    const y = [_]f64{ 0, 1, 2, 100, 103, 106 };
    const steps = [_]Step{ .{ .start = 0, .end = 3 }, .{ .start = 3, .end = 6 } };
    const sig = [_]Sig{.{ &y, none }};
    try std.testing.expectEqualSlices(
        f64,
        &.{ 1, 1, 1, 3, 3, 3 },
        (try col(calc(c, "deriv(v(a))", &x, &steps, &sig))).re,
    );
    try std.testing.expectEqualSlices(
        f64,
        &.{ 0, 0.5, 2, 0, 101.5, 206 },
        (try col(calc(c, "integ(v(a))", &x, &steps, &sig))).re,
    );
    const av = try col(calc(c, "avg(v(a))", &x, &steps, &sig));
    try std.testing.expectEqualSlices(f64, &.{ 1, 103 }, av.re);
    try std.testing.expectEqualSlices(f64, &.{ 0, 1 }, av.axis.?.x);
    const centered = try col(calc(c, "v(a) - avg(v(a))", &x, &steps, &sig));
    try std.testing.expectEqualSlices(f64, &.{ -1, 0, 1, -3, 0, 3 }, centered.re);
    try std.testing.expect(centered.axis == null);
    const s = try col(calc(c, "v(a) * k + 1", &x, &steps, &sig));
    try std.testing.expectEqual(103.0 * 0.5 + 1.0, s.re[4]);
}

test "column conditions select per element" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const x = [_]f64{ 0, 1, 2, 3 };
    const y = [_]f64{ -2, 1, -0.5, 4 };
    const sig = [_]Sig{.{ &y, none }};
    try std.testing.expectEqualSlices(
        f64,
        &.{ 2, 1, 0.5, 4 },
        (try col(calc(c, "v(a) > 0 ? v(a) : -v(a)", &x, &.{}, &sig))).re,
    );
    const b = try col(calc(c, "v(a) > 0 && v(a) < 2", &x, &.{}, &sig));
    try std.testing.expectEqual(expr.ColumnKind.bool, b.kind);
    try std.testing.expectEqualSlices(f64, &.{ 0, 1, 0, 0 }, b.re);
    try std.testing.expectEqualSlices(
        f64,
        &.{ 1, 0, 1, 1 },
        (try col(calc(c, "!(v(a) > 0) || x() == 3", &x, &.{}, &sig))).re,
    );
    const r = try calc(c, "1 > 2 ? deriv(v(a)) : 7", &x, &.{}, &sig);
    try u.expectValue(u.int(7), r.scalar);
    const re = [_]f64{ 3, 0 };
    const im = [_]f64{ 4, 1 };
    try std.testing.expectEqualSlices(
        f64,
        &.{ 5, 1 },
        (try col(calc(c, "mag(v(a))", &.{ 0, 1 }, &.{}, &.{.{ &re, &im }}))).re,
    );
    const p = try col(calc(c, "ph(v(a))", &.{ 0, 1 }, &.{}, &.{.{ &re, &im }}));
    try std.testing.expect(@abs(p.re[1] - 90.0) < 1e-12);
    try std.testing.expectEqual(
        @as(f64, -1.0),
        (try col(calc(c, "V(a) + 1", &x, &.{}, &sig))).re[0],
    );
}

test "calc type errors" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const x = [_]f64{ 0, 1 };
    const y = [_]f64{ 1, 2 };
    const sig = [_]Sig{.{ &y, none }};
    for ([_][]const u8{
        "deriv(1)",      "avg(2)",            "cross(v(a), v(a))", "str(v(a))",
        "fft(v(a) > 0)", "cross(v(a), 0, 2)", "settle(v(a), -1)",
    }) |src| {
        try std.testing.expectEqual(Code.X003, try calcCode(c, src, &x, &.{}, &sig));
    }
    try std.testing.expectEqual(Code.X010, try calcCode(c, "v(a) / (v(a) - 1)", &x, &.{}, &sig));
}

test "op is one operating point number" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const p = try c.compile("op(\"x1/m2\", \"gm\") / op(M1, id) + v(a) - v(a)", .calc);
    try std.testing.expectEqual(@as(usize, 3), p.signalCount());
    const kinds = [_]expr.SignalKind{ .op, .op, .v };
    const names = [_][]const u8{ "x1/m2[gm]", "M1[id]", "a" };
    for (kinds, names, 0..) |k, n, i| {
        try std.testing.expectEqual(k, p.signal(i).kind);
        try std.testing.expectEqualStrings(n, p.signal(i).name);
    }
    try std.testing.expectEqual(expr.Span{ .start = 0, .end = 17 }, p.signalSpan(0));
    const x = [_]f64{ 0, 1, 2 };
    const av = [_]f64{ 5, 6, 7 };
    const gm = [_]f64{2e-3};
    const id = [_]f64{1e-4};
    const cols = [_]expr.Column{ .{ .re = &gm }, .{ .re = &id }, .{ .re = &av } };
    const r = try p.evalCalcPlain(&.{}, .{ .x = &x, .signals = &cols }, &c.s, &c.d);
    for (r.column.re) |v| try std.testing.expect(@abs(v - 20.0) < 1e-12);
    const q = try c.compile("op(\"M1\", \"gm\")", .calc);
    const r1 = try q.evalCalcPlain(&.{}, .{ .x = &x, .signals = cols[0..1] }, &c.s, &c.d);
    try u.expectValue(u.num(2e-3), r1.scalar);
    const wrong = [_]expr.Column{.{ .re = &av }};
    try std.testing.expectError(
        error.Expr,
        q.evalCalcPlain(&.{}, .{ .x = &x, .signals = &wrong }, &c.s, &c.d),
    );
    try std.testing.expectEqual(Code.X011, c.d.code);
    for ([_][]const u8{
        "op(\"M1\", 1)",       "op(\"\", \"gm\")",
        "op(\"M1\", \"g m\")", "op(1+2, \"gm\")",
    }) |bad| {
        try std.testing.expectEqual(Code.X003, try c.compileErr(bad, .calc));
    }
    try std.testing.expectEqual(Code.X006, try c.compileErr("op(\"M1\", \"gm\")", .scalar));
    try std.testing.expectEqual(Code.X008, try c.compileErr("op(\"M1\")", .calc));
}

test "at takes a per-step x" {
    const c = try u.Ctx.init();
    defer c.deinit();
    const a = c.a();
    const n = 101;
    const t = try grid(a, n, 10.0);
    const x = try std.mem.concat(a, f64, &.{ t, t });
    const steps = [_]Step{ .{ .start = 0, .end = n }, .{ .start = n, .end = 2 * n } };
    const av = try a.alloc(f64, 2 * n);
    for (t, 0..) |s, i| {
        av[i] = 2.0 * s - 5.0;
        av[n + i] = 2.0 * s - 7.0;
    }
    const bv = try a.alloc(f64, 2 * n);
    for (bv, x) |*v, s| v.* = 10.0 * s;
    const sigs = [_]Sig{ .{ av, none }, .{ bv, none } };
    const r = try col(calc(c, "at(v(b), cross(v(a), 0))", x, &steps, &sigs));
    try std.testing.expectEqual(@as(usize, 2), r.re.len);
    try std.testing.expect(@abs(r.re[0] - 25.0) < 1e-9);
    try std.testing.expect(@abs(r.re[1] - 35.0) < 1e-9);
    const d = try col(calc(c, "at(deriv(v(a)), cross(v(a), 0))", x, &steps, &sigs));
    for (d.re) |v| try std.testing.expect(@abs(v - 2.0) < 1e-9);
    try std.testing.expect(@abs((try col(calc(
        c,
        "at(v(b), 2.5)",
        x,
        &steps,
        &sigs,
    ))).re[1] - 25.0) < 1e-9);
    try std.testing.expectEqual(Code.X003, try calcCode(c, "at(v(b), v(a))", x, &steps, &sigs));
}
