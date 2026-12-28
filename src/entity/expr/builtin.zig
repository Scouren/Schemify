//! The builtin function table and the `phys.*` constants: a name → its `Builtin` and arity. The
//! compiler checks names, arity and mode against it once; the evaluators dispatch on the builtin id
//! a call op carries. The discriminant is the row index and an op's `sub` byte (stable order:
//! `steps` was appended after the calculator block).

const std = @import("std");
const assert = std.debug.assert;
const expr = @import("expr.zig");

/// Builtin functions in table order; `v` … `op` and those after `steps` are calculator-only.
pub const Builtin = enum(u8) {
    abs,
    sqrt,
    exp,
    ln,
    log10,
    sin,
    cos,
    tan,
    asin,
    acos,
    atan,
    atan2,
    sinh,
    cosh,
    tanh,
    floor,
    ceil,
    round,
    int,
    min,
    max,
    clamp,
    sign,
    pow,
    @"if",
    snap,
    eng,
    str,
    num,
    len,
    re,
    im,
    mag,
    ph,
    db,
    conj,
    cplx,
    spectre_source,
    v,
    i,
    x,
    deriv,
    integ,
    avg,
    rms,
    ymax,
    ymin,
    pp,
    at,
    cross,
    delay,
    settle,
    fft,
    gain_margin,
    phase_margin,
    op,
    steps,
    ugf,
    bw3db,
    slew,

    /// The row of the builtin spelled `name`; `V` and `I` are the only aliases.
    pub fn lookup(spelled: []const u8) ?*const Row {
        const n = if (std.mem.eql(u8, spelled, "V")) "v" else if (std.mem.eql(
            u8,
            spelled,
            "I",
        )) "i" else spelled;
        for (&table) |*r| {
            if (std.mem.eql(u8, r.name, n)) {
                assert(r.min_args <= r.max_args);
                assert(r.name.len > 0);
                return r;
            }
        }
        return null;
    }

    /// The builtin with discriminant `id` (a call op's `sub`); asserts it is one.
    pub fn fromId(id: u8) Builtin {
        assert(id < table.len);
        const b = table[id].builtin;
        assert(@backingInt(b) == id);
        return b;
    }

    /// The source spelling, for messages.
    pub fn name(b: Builtin) []const u8 {
        const r = &table[@backingInt(b)];
        assert(r.builtin == b);
        return r.name;
    }

    /// True for functions that need columns.
    pub fn calcOnly(b: Builtin) bool {
        const c = @backingInt(b) >= @backingInt(Builtin.v) and b != .steps;
        assert(!c or !b.elementary());
        return c;
    }

    /// True for the real/complex elementary functions of `dmath`.
    pub fn elementary(b: Builtin) bool {
        assert(@backingInt(b) < table.len);
        const e = switch (b) {
            .sqrt, .exp, .ln, .log10, .sin, .cos, .tan, .asin, .acos, .atan => true,
            .sinh, .cosh, .tanh => true,
            else => false,
        };
        assert(!e or table[@backingInt(b)].max_args == 1);
        return e;
    }
};

/// Maximum-arity marker of a variadic builtin.
const variadic = std.math.maxInt(u32);

/// One table row: spelling, builtin, accepted argument counts.
pub const Row = struct {
    name: []const u8,
    builtin: Builtin,
    min_args: u32,
    max_args: u32,

    /// Checks a call spelled `spelled` with `argc` arguments in `mode`: X008 for the arity,
    /// then X006 for a calculator-only builtin in scalar mode.
    pub fn checkCall(
        r: *const Row,
        mode: expr.Mode,
        spelled: []const u8,
        argc: u32,
        span: expr.Span,
        d: *expr.Diag,
    ) expr.Error!void {
        const lo = r.min_args;
        const hi = r.max_args;
        assert(lo <= hi);
        assert(std.ascii.eqlIgnoreCase(spelled, r.name));
        if (argc < lo or argc > hi) {
            const f = "`{s}` takes {s}{d}{s} arguments, got {d}";
            if (lo == hi) return d.fail(.X008, span, f, .{ spelled, "", lo, "", argc });
            if (hi == variadic) return d.fail(
                .X008,
                span,
                f,
                .{ spelled, "at least ", lo, "", argc },
            );
            var buf: [16]u8 = undefined;
            // tidy: allow(swallowed-error) fits
            const to = std.fmt.bufPrint(&buf, " to {d}", .{hi}) catch unreachable;
            return d.fail(.X008, span, f, .{ spelled, "", lo, to, argc });
        }
        if (r.builtin.calcOnly() and mode == .scalar) {
            return d.fail(.X006, span, "`{s}` is only available in calculator mode", .{spelled});
        }
    }
};

fn row(n: []const u8, b: Builtin, lo: u32, hi: u32) Row {
    assert(lo <= hi);
    assert(n.len > 0);
    return .{ .name = n, .builtin = b, .min_args = lo, .max_args = hi };
}

/// The builtin table, in discriminant order.
pub const table = blk: {
    const t = [_]Row{
        row("abs", .abs, 1, 1),                   row("sqrt", .sqrt, 1, 1),
        row("exp", .exp, 1, 1),                   row("ln", .ln, 1, 1),
        row("log10", .log10, 1, 1),               row("sin", .sin, 1, 1),
        row("cos", .cos, 1, 1),                   row("tan", .tan, 1, 1),
        row("asin", .asin, 1, 1),                 row("acos", .acos, 1, 1),
        row("atan", .atan, 1, 1),                 row("atan2", .atan2, 2, 2),
        row("sinh", .sinh, 1, 1),                 row("cosh", .cosh, 1, 1),
        row("tanh", .tanh, 1, 1),                 row("floor", .floor, 1, 1),
        row("ceil", .ceil, 1, 1),                 row("round", .round, 1, 1),
        row("int", .int, 1, 1),                   row("min", .min, 2, variadic),
        row("max", .max, 2, variadic),            row("clamp", .clamp, 3, 3),
        row("sign", .sign, 1, 1),                 row("pow", .pow, 2, 2),
        row("if", .@"if", 3, 3),                  row("snap", .snap, 2, 2),
        row("eng", .eng, 1, 2),                   row("str", .str, 1, 1),
        row("num", .num, 1, 1),                   row("len", .len, 1, 1),
        row("re", .re, 1, 1),                     row("im", .im, 1, 1),
        row("mag", .mag, 1, 1),                   row("ph", .ph, 1, 1),
        row("db", .db, 1, 1),                     row("conj", .conj, 1, 1),
        row("cplx", .cplx, 2, 2),                 row("spectre_source", .spectre_source, 1, 1),
        row("v", .v, 1, 1),                       row("i", .i, 1, 1),
        row("x", .x, 0, 0),                       row("deriv", .deriv, 1, 1),
        row("integ", .integ, 1, 1),               row("avg", .avg, 1, 1),
        row("rms", .rms, 1, 1),                   row("ymax", .ymax, 1, 1),
        row("ymin", .ymin, 1, 1),                 row("pp", .pp, 1, 1),
        row("at", .at, 2, 2),                     row("cross", .cross, 2, 4),
        row("delay", .delay, 4, 4),               row("settle", .settle, 2, 2),
        row("fft", .fft, 1, 1),                   row("gain_margin", .gain_margin, 1, 1),
        row("phase_margin", .phase_margin, 1, 1), row("op", .op, 2, 2),
        row("steps", .steps, 4, variadic),        row("ugf", .ugf, 1, 1),
        row("bw3db", .bw3db, 1, 1),               row("slew", .slew, 1, 1),
    };
    for (t, 0..) |r, k| {
        assert(@backingInt(r.builtin) == k);
        assert(r.min_args <= r.max_args);
    }
    assert(t.len == 60);
    break :blk t;
};

/// The `phys.*` constant `n` (SI 2019 exact values, CODATA 2022 for eps0), or null (X004).
pub fn phys(n: []const u8) ?f64 {
    const names = [_][]const u8{ "k", "q", "h", "c", "eps0", "kelvin0" };
    const values = [_]f64{
        1.380649e-23,     1.602176634e-19, 6.62607015e-34, 299792458.0,
        8.8541878188e-12, 273.15,
    };
    for (names, values) |k, v| {
        if (std.mem.eql(u8, k, n)) {
            assert(v > 0);
            assert(std.math.isFinite(v));
            return v;
        }
    }
    return null;
}

test "lookup" {
    try std.testing.expectEqual(Builtin.v, Builtin.lookup("V").?.builtin);
    try std.testing.expect(Builtin.lookup("Sin") == null);
    try std.testing.expect(Builtin.steps.calcOnly() == false);
    try std.testing.expect(Builtin.op.calcOnly());
    try std.testing.expectEqual(@as(f64, 273.15), phys("kelvin0").?);
}
