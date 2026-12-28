//! The calculator over raw data: signals bound to a plot, units, and the errors of a bad
//! expression.

const std = @import("std");
const assert = std.debug.assert;
const expr = @import("../../expr/expr.zig");
const wave = @import("../wave.zig");
const u = @import("util.zig");

const testing = std.testing;
const gpa = u.gpa;
const calc = wave.calc;
const RawPlot = wave.RawPlot;
const libm = expr.libm;

fn plot7() !RawPlot {
    assert(gpa.vtable == std.testing.allocator.vtable);
    const names = [_][]const u8{
        "time",
        "v(out)",
        "IN",
        "V1#branch",
        "i(@m1[id])",
        "v(x1.a)",
        "pow",
    };
    const kinds = [_]wave.VarKind{
        .time,
        .voltage,
        .voltage,
        .current,
        .current,
        .voltage,
        .other,
    };
    var vars: [7]wave.Variable = undefined;
    for (&vars, names, kinds) |*v, n, k| v.* = .{ .name = n, .kind = k };
    const re = try gpa.alloc(f64, 7 * 4);
    for (re, 0..) |*x, k| x.* = @floatFromInt(k);
    var d: wave.Diag = .init(gpa);
    return RawPlot.fromColumns(gpa, "t", &vars, re, &.{}, &d);
}

test "signalExpr round-trips through bind" {
    var p = try plot7();
    defer p.deinit(gpa);
    const want = [_][]const u8{
        "v(time)",
        "v(out)",
        "v(IN)",
        "i(V1)",
        "i(\"@m1[id]\")",
        "v(\"x1.a\")",
        "v(pow)",
    };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var d: expr.Diag = .init(arena.allocator());
    for (want, 0..) |w, v| {
        var src: std.ArrayList(u8) = .empty;
        defer src.deinit(gpa);
        try calc.signalExpr(&src, gpa, &p, v);
        try testing.expectEqualStrings(w, src.items);
        var prog = try expr.Program.compile(gpa, src.items, .calc, &d);
        defer prog.deinit(gpa);
        var cols: [1]expr.Column = undefined;
        try calc.bind(&prog, &p, null, &cols, &d);
        try testing.expectEqual(p.col(v).ptr, cols[0].re.ptr);
    }
}

const K = struct {
    pub fn lookup(_: K, n: []const u8) ?expr.Value {
        return if (std.mem.eql(u8, n, "k")) .{ .num = 3 } else null;
    }
};

test "eval borrows columns and reports unknown signals" {
    var p = try plot7();
    defer p.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var d: expr.Diag = .init(arena.allocator());
    var s: expr.Scratch = .init(gpa);
    defer s.deinit();
    var prog = try expr.Program.compile(gpa, "v(out) * 2 + i(v1)", .calc, &d);
    defer prog.deinit(gpa);
    const c = (try calc.eval(&prog, &p, null, calc.NoIdents{}, &s, &d)).column;
    try testing.expectEqual(expr.ColumnKind.real, c.kind);
    for (0..4) |k| try testing.expectEqual(p.col(1)[k] * 2 + p.col(3)[k], c.re[k]);
    var bad = try expr.Program.compile(gpa, "v(nope)", .calc, &d);
    defer bad.deinit(gpa);
    try testing.expectError(error.Expr, calc.eval(&bad, &p, null, calc.NoIdents{}, &s, &d));
    try testing.expectEqual(expr.Code.X004, d.code);
    var ident = try expr.Program.compile(gpa, "v(out) * k", .calc, &d);
    defer ident.deinit(gpa);
    try testing.expectError(error.Expr, calc.eval(&ident, &p, null, calc.NoIdents{}, &s, &d));
    try testing.expectEqual(expr.Code.X004, d.code);
    const r = (try calc.eval(&ident, &p, null, K{}, &s, &d)).column;
    try testing.expectEqual(p.col(1)[1] * 3, r.re[1]);
    var op = try expr.Program.compile(gpa, "op(M1, gm) + 1", .calc, &d);
    defer op.deinit(gpa);
    try testing.expectError(error.Expr, calc.eval(&op, &p, null, calc.NoIdents{}, &s, &d));
    try testing.expectEqual(expr.Code.X006, d.code);
    const ov = (try calc.eval(&op, &p, &.{2.5}, calc.NoIdents{}, &s, &d)).scalar;
    try testing.expectEqual(@as(f64, 3.5), ov.num);
}

/// A column evaluation over one plot, with its own scratch.
const Eval = struct {
    arena: std.heap.ArenaAllocator,
    s: expr.Scratch,
    progs: std.ArrayList(expr.Program) = .empty,

    fn init() Eval {
        return .{ .arena = .init(gpa), .s = .init(gpa) };
    }

    fn deinit(e: *Eval) void {
        for (e.progs.items) |*p| p.deinit(gpa);
        e.progs.deinit(gpa);
        e.s.deinit();
        e.arena.deinit();
    }

    /// `src` over `p` as an owned copy (each evaluation overwrites the scratch).
    fn col(e: *Eval, src: []const u8, p: *const RawPlot) ![]const f64 {
        var d: expr.Diag = .init(e.arena.allocator());
        var prog = try expr.Program.compile(gpa, src, .calc, &d);
        defer prog.deinit(gpa);
        const r = try calc.eval(&prog, p, null, calc.NoIdents{}, &e.s, &d);
        return e.arena.allocator().dupe(f64, r.column.re);
    }

    fn kind(e: *Eval, src: []const u8, p: *const RawPlot) !expr.ColumnKind {
        var d: expr.Diag = .init(e.arena.allocator());
        var prog = try expr.Program.compile(gpa, src, .calc, &d);
        defer prog.deinit(gpa);
        return (try calc.eval(&prog, p, null, calc.NoIdents{}, &e.s, &d)).column.kind;
    }
};

/// `integ(deriv(y)) ≈ y − y0` per step, bounded by the coarsest spacing times the steepest
/// slope and 5 % of the step's amplitude.
fn integDeriv(p: *const RawPlot, y: []const u8) !void {
    var e = Eval.init();
    defer e.deinit();
    var b: [64]u8 = undefined;
    const back = try e.col(try std.fmt.bufPrint(&b, "integ(deriv({s}))", .{y}), p);
    const slope = try e.col(try std.fmt.bufPrint(&b, "deriv({s})", .{y}), p);
    const orig = try e.col(y, p);
    const x = p.scale();
    for (p.steps) |s| {
        const y0 = orig[s.start];
        var worst: f64 = 0;
        var h: f64 = 0;
        var dmax: f64 = 0;
        var amp: f64 = 0;
        for (s.start..s.end) |i| {
            worst = @max(worst, @abs(back[i] - (orig[i] - y0)));
            if (i > s.start) h = @max(h, @abs(x[i] - x[i - 1]));
            dmax = @max(dmax, @abs(slope[i]));
            amp = @max(amp, @abs(orig[i]));
        }
        try testing.expect(worst <= h * dmax and worst <= 0.05 * amp);
    }
}

test "integ of deriv recovers the signal" {
    const ng = try u.datasets("dc_step.bin.raw", true);
    defer wave.freeDatasets(gpa, ng);
    try integDeriv(&ng[0], "v(a)");
    try integDeriv(&ng[0], "i(v1)");
    const xy = try u.datasets("dc_step.xyce.bin.raw", true);
    defer wave.freeDatasets(gpa, xy);
    try integDeriv(&xy[0], "v(a)");
    for ([_][]const u8{ "rc_tran.bin.raw", "rc_tran.xyce.bin.raw" }) |f| {
        const r = try u.datasets(f, false);
        defer wave.freeDatasets(gpa, r);
        try integDeriv(&r[0], "v(out)");
    }
}

test "linear combinations commute with evaluation" {
    const cases = [_][3][]const u8{
        .{ "rc_tran.bin.raw", "v(in)", "v(out)" },
        .{ "rc_tran.xyce.ascii.raw", "v(in)", "i(v1)" },
        .{ "dc_step.ascii.raw", "v(a)", "i(v1)" },
    };
    for (cases) |c| {
        const ds = try u.datasets(c[0], false);
        defer wave.freeDatasets(gpa, ds);
        const p = &ds[0];
        var e = Eval.init();
        defer e.deinit();
        var b: [64]u8 = undefined;
        const ya = try e.col(c[1], p);
        const yb = try e.col(c[2], p);
        const lin = try e.col(
            try std.fmt.bufPrint(&b, "2.5 * {s} - 3 * {s} + 1", .{ c[1], c[2] }),
            p,
        );
        const d = try e.col(try std.fmt.bufPrint(&b, "deriv({s} + {s})", .{ c[1], c[2] }), p);
        const da = try e.col(try std.fmt.bufPrint(&b, "deriv({s})", .{c[1]}), p);
        const db = try e.col(try std.fmt.bufPrint(&b, "deriv({s})", .{c[2]}), p);
        var mag: f64 = 0;
        for (ya, yb) |a, bb| mag = @max(mag, @max(@abs(a), @abs(bb)));
        const x = p.scale();
        for (0..p.len()) |i| {
            const want = 2.5 * ya[i] - 3.0 * yb[i] + 1.0;
            const scale = 2.5 * @abs(ya[i]) + 3.0 * @abs(yb[i]) + 1.0;
            try testing.expect(@abs(lin[i] - want) <= 1e-15 * scale);
            const dx = x[@min(i + 1, p.len() - 1)] - x[i -| 1];
            const tol = 8.0 * std.math.floatEps(f64) * mag / @abs(dx);
            try testing.expect(@abs(d[i] - (da[i] + db[i])) <= tol);
        }
    }
}

test "Kirchhoff holds through the name binding" {
    for ([_][]const u8{ "rc_tran.bin.raw", "rc_tran.xyce.bin.raw", "rc_tran.xyce.ascii.raw" }) |f| {
        const ds = try u.datasets(f, false);
        defer wave.freeDatasets(gpa, ds);
        var e = Eval.init();
        defer e.deinit();
        const kcl = try e.col("(v(in) - v(out)) / 1k + i(v1)", &ds[0]);
        var worst: f64 = 0;
        for (kcl) |v| worst = @max(worst, @abs(v));
        try testing.expect(worst < 1e-10);
    }
}

test "complex columns bind and reduce" {
    for ([_][]const u8{ "rlc_ac.bin.raw", "rlc_ac.xyce.ascii.raw" }) |f| {
        const ds = try u.datasets(f, false);
        defer wave.freeDatasets(gpa, ds);
        const p = &ds[0];
        var e = Eval.init();
        defer e.deinit();
        try testing.expectEqual(expr.ColumnKind.complex, try e.kind("v(out) / v(in)", p));
        const h = try e.col("v(out) / v(in)", p);
        const db = try e.col("db(v(out))", p);
        const mag = try e.col("mag(v(out))", p);
        const re = try e.col("re(v(out) / v(in))", p);
        var peak: usize = 0;
        for (0..p.len()) |i| {
            try testing.expect(u.close(db[i], 20.0 * libm.log10(mag[i]), 1e-9));
            try testing.expect(u.close(h[i], re[i], 1e-12));
            if (mag[i] > mag[peak]) peak = i;
        }
        const fp = @sqrt(0.5) / (2.0 * std.math.pi * @sqrt(10e-6 * 100e-9));
        try testing.expect(@abs(libm.log10(p.scale()[peak] / fp)) < 0.5 / 20.0);
    }
}
