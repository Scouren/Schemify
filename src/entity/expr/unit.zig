//! The physical unit of a measurement: a compiled calculator program and the unit of its plot's
//! axis in, the unit of its value out. Dimensions (volt, ampere, second) are followed through
//! the bytecode; a literal has none, a variable's is not known, dB and degrees are units of
//! their own. What cannot be told is `unknown`, never a guess. Pure, one pass over the program.

const std = @import("std");
const assert = std.debug.assert;
const program = @import("program.zig");
const builtin = @import("builtin.zig");

/// Values one expression may hold at once; a deeper one's unit is `unknown`.
const STACK_MAX = 64;

/// Longest text of `Unit.text`.
pub const text_max = 32;

/// A unit: powers of V, A and s, or one of the units that has none.
pub const Unit = struct {
    kind: enum(u8) { unknown, dims, db, deg } = .dims,
    v: i8 = 0,
    a: i8 = 0,
    s: i8 = 0,

    pub const unknown: Unit = .{ .kind = .unknown };
    pub const none: Unit = .{};
    pub const volt: Unit = .{ .v = 1 };
    pub const amp: Unit = .{ .a = 1 };
    pub const second: Unit = .{ .s = 1 };
    pub const hertz: Unit = .{ .s = -1 };

    fn eql(x: Unit, y: Unit) bool {
        return std.meta.eql(x, y);
    }

    /// `x` raised by `by` times `y`'s powers (1 a product, -1 a quotient).
    fn times(x: Unit, y: Unit, by: i8) Unit {
        assert(by == 1 or by == -1);
        // A gain in dB or a phase may be scaled by a number, and by nothing else.
        if (x.kind != .dims or y.kind != .dims) return if (y.eql(none))
            x
        else if (by == 1 and x.eql(none)) y else unknown;
        return .{
            .v = x.v +| by * y.v,
            .a = x.a +| by * y.a,
            .s = x.s +| by * y.s,
        };
    }

    /// The unit of a sum or a choice of the two: an unknown or a bare number takes the other's.
    fn with(x: Unit, y: Unit) Unit {
        if (x.eql(y) or y.kind == .unknown or y.eql(none)) return x;
        return if (x.kind == .unknown or x.eql(none)) y else unknown;
    }

    /// The text (`V/s`, `S`, `dB`, "" for a bare number), null when unknown.
    pub fn text(u: Unit, buf: *[text_max]u8) ?[]const u8 {
        switch (u.kind) {
            .unknown => return null,
            .db => return "dB",
            .deg => return "deg",
            .dims => {},
        }
        for (names) |n| if (n[0].eql(u)) return n[1];
        var w = std.Io.Writer.fixed(buf);
        for ([_]i8{ u.v, u.a, u.s }, "VAs") |n, c| {
            if (n == 0) continue;
            w.print("{s}{c}", .{ if (w.end > 0) "*" else "", c }) catch return null;
            if (n != 1) w.print("^{d}", .{n}) catch return null;
        }
        assert(w.end > 0);
        return w.buffered();
    }
};

const names = [_]struct { Unit, []const u8 }{
    .{ .none, "" },                         .{ .volt, "V" },
    .{ .amp, "A" },                         .{ .second, "s" },
    .{ .hertz, "Hz" },                      .{ .{ .a = 1, .v = -1 }, "S" },
    .{ .{ .v = 1, .a = -1 }, "ohm" },       .{ .{ .v = 1, .a = 1 }, "W" },
    .{ .{ .a = 1, .s = 1, .v = -1 }, "F" }, .{ .{ .a = 1, .s = 1 }, "C" },
    .{ .{ .v = 1, .s = 1, .a = -1 }, "H" }, .{ .{ .v = 1, .s = -1 }, "V/s" },
    .{ .{ .a = 1, .s = -1 }, "A/s" },       .{ .{ .v = -1 }, "1/V" },
    .{ .{ .v = 1, .s = 1 }, "Wb" },         .{ .{ .v = 1, .a = 1, .s = 1 }, "J" },
};

/// The unit of an operating-point parameter (`gm`, `id`, `vdsat`); unknown for another.
pub fn ofParam(name: []const u8) Unit {
    assert(name.len > 0);
    const volts = [_][]const u8{
        "vgs", "vds", "vbs", "vsb", "vth", "vdsat", "vdss", "von", "vgsteff",
    };
    for (volts) |n| if (std.ascii.eqlIgnoreCase(n, name)) return .volt;
    for ([_][]const u8{ "id", "ids", "ib", "is", "ig", "i" }) |n| {
        if (std.ascii.eqlIgnoreCase(n, name)) return .amp;
    }
    for ([_][]const u8{ "gm", "gds", "gmb", "gmbs" }) |n| {
        if (std.ascii.eqlIgnoreCase(n, name)) return .{ .a = 1, .v = -1 };
    }
    for ([_][]const u8{ "cgg", "cgs", "cgd", "cdb", "csb", "cgb", "cdd", "css" }) |n| {
        if (std.ascii.eqlIgnoreCase(n, name)) return .{ .a = 1, .s = 1, .v = -1 };
    }
    return .unknown;
}

/// The unit of `p`'s value over a plot whose axis is in `axis`. O(ops).
pub fn of(p: *const program.Program, axis: Unit) Unit {
    assert(p.mode == .calc);
    assert(p.roots.len == 1);
    var m: Walk = .{ .p = p, .axis = axis };
    for (p.ops[p.roots[0].start..p.roots[0].end]) |op| m.step(op);
    return if (m.n == 1 and !m.lost) m.stack[0] else .unknown;
}

/// The pass: a stack of units, popped and pushed as the evaluator does its values.
const Walk = struct {
    p: *const program.Program,
    /// Of the plot's axis; unknown once a spectrum put another one beside it.
    axis: Unit,
    stack: [STACK_MAX]Unit = undefined,
    n: usize = 0,
    lost: bool = false,

    fn push(m: *Walk, u: Unit) void {
        if (m.n == STACK_MAX) {
            m.lost = true;
            return;
        }
        m.stack[m.n] = u;
        m.n += 1;
    }

    fn pop(m: *Walk) Unit {
        if (m.n == 0) {
            m.lost = true;
            return .unknown;
        }
        m.n -= 1;
        return m.stack[m.n];
    }

    fn step(m: *Walk, op: program.Op) void {
        assert(m.n <= STACK_MAX);
        switch (op.kind) {
            .const_ => m.push(.none),
            .input => m.push(.unknown),
            .signal => {
                const s = m.p.signal(op.arg);
                m.push(switch (s.kind) {
                    .v => .volt,
                    .i => .amp,
                    .op => ofParam(program.opParts(s.name).parameter),
                });
            },
            .axis => m.push(m.axis),
            .neg => {},
            .not => {
                _ = m.pop();
                m.push(.none);
            },
            .add, .sub, .rem => m.push(m.pop().with(m.pop())),
            .mul, .div => {
                const y = m.pop();
                m.push(m.pop().times(y, if (op.kind == .mul) 1 else -1));
            },
            .pow => {
                _ = m.pop();
                const x = m.pop();
                m.push(if (x.eql(.none)) x else .unknown);
            },
            .eq, .ne, .lt, .le, .gt, .ge => {
                _ = m.pop();
                _ = m.pop();
                m.push(.none);
            },
            .cond, .and_, .or_ => _ = m.pop(),
            .else_ => {},
            .end_cond => m.push(m.pop().with(m.pop())),
            .end_and, .end_or => {
                _ = m.pop();
                m.push(.none);
            },
            .plugin => {
                for (0..op.sub) |_| _ = m.pop();
                m.push(.unknown);
            },
            .call => m.call(builtin.Builtin.fromId(op.sub), op.arg),
        }
    }

    fn call(m: *Walk, b: builtin.Builtin, argc: u32) void {
        assert(m.n <= STACK_MAX);
        // The arguments come off last first: the first one is what most functions keep.
        var all: Unit = .none;
        var first: Unit = .none;
        for (0..argc) |k| {
            first = m.pop();
            // `clamp`, `min`, `max` and `if` give one of their arguments; a condition is none.
            if (b != .@"if" or k + 1 < argc) all = first.with(all);
        }
        const x = m.axis;
        m.push(switch (b) {
            .abs, .floor, .ceil, .round, .int, .snap, .re, .im, .mag, .conj => first,
            .min, .max, .clamp, .@"if", .cplx => all,
            .avg, .rms, .ymax, .ymin, .pp, .at => first,
            .fft => fft: {
                m.axis = .unknown;
                break :fft first;
            },
            .sqrt => root(first),
            .db, .gain_margin => .{ .kind = .db },
            .ph, .phase_margin => .{ .kind = .deg },
            .x, .cross, .delay, .settle, .ugf, .bw3db => x,
            .deriv, .slew => first.times(x, -1),
            .integ => first.times(x, 1),
            .exp, .ln, .log10, .sin, .cos, .tan, .asin, .acos, .atan, .atan2 => .none,
            .sinh, .cosh, .tanh, .sign, .len => .none,
            .pow => if (first.eql(.none)) first else .unknown,
            .eng, .str, .num, .spectre_source, .steps, .v, .i, .op => .unknown,
        });
    }

    fn root(u: Unit) Unit {
        const odd = @rem(u.v, 2) != 0 or @rem(u.a, 2) != 0 or @rem(u.s, 2) != 0;
        if (u.kind != .dims or odd) return .unknown;
        return .{ .v = @divExact(u.v, 2), .a = @divExact(u.a, 2), .s = @divExact(u.s, 2) };
    }
};

test "a measurement's unit" {
    const t = std.testing;
    const expr = @import("expr.zig");
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { []const u8, Unit, ?[]const u8 };
    for ([_]Case{
        .{ "at(v(out), 1m)", .second, "V" },
        .{ "cross(v(out), 0.9, 1) - cross(v(out), 0.1, 1)", .second, "s" },
        .{ "slew(v(out)) * 1e-6", .second, "V/s" },
        .{ "db(v(out) / v(inp)) + 3", .hertz, "dB" },
        .{ "phase_margin(v(out))", .hertz, "deg" },
        .{ "ugf(v(out))", .hertz, "Hz" },
        .{ "cross(db(v(out)), 0, -1)", .hertz, "Hz" },
        .{ "op(M1, gm) / op(M1, id)", .hertz, "1/V" },
        .{ "op(\"X1/M2\", gds)", .second, "S" },
        .{ "integ(i(vs))", .second, "C" },
        .{ "-at(i(vs), 1) * 1.8", .volt, "A" },
        .{ "ymax(v(out)) - VDD", .second, "V" },
        .{ "ymax(v(out)) > 1 ? ymax(v(out)) : ymin(v(out))", .second, "V" },
        .{ "sqrt(v(out) * v(out))", .second, "V" },
        .{ "max(ymax(v(out)), 0.2)", .second, "V" },
        .{ "v(out) / v(inp)", .hertz, "" },
        // What is not known is not guessed.
        .{ "ymax(v(out)) * GAIN", .second, null },
        .{ "ymax(v(out)) + ymax(i(vs))", .second, null },
        .{ "cross(mag(fft(v(out))), 0.5, -1)", .second, null },
        .{ "op(M1, zzz)", .second, null },
    }) |c| {
        var d = expr.Diag.init(a);
        const p = try expr.Program.compile(a, c[0], .calc, &d);
        var buf: [text_max]u8 = undefined;
        const got = of(&p, c[1]).text(&buf);
        if (c[2]) |w| try t.expectEqualStrings(w, got orelse "?") else try t.expect(got == null);
    }
}
