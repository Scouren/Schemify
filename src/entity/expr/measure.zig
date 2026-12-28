//! Calculator builtins: a builtin and its arguments, at least one a column → a column. Element-wise
//! builtins go to `column`; the step-aware ones (`deriv integ`, the reductions,
//! `at cross delay settle slew`, the margins, `ugf bw3db`, `fft`) work one sweep step at a time. A
//! reduction's result lives on the per-step axis of its source, an `fft`'s on one frequency axis
//! per source axis. Derived axes are appended, never removed.

const std = @import("std");
const assert = std.debug.assert;
const expr = @import("expr.zig");
const eval = @import("eval.zig");
const kernel = @import("kernel.zig");
const calc = @import("calc.zig");
const column = @import("column.zig");
const waveform = @import("waveform.zig");
const fft_mod = @import("fft.zig");
const dmath = @import("dmath.zig");
const Builtin = @import("builtin.zig").Builtin;

const Scalar = eval.Scalar;
const Scratch = eval.Scratch;
const Diag = expr.Diag;
const Error = expr.Error;
const CalcValue = calc.CalcValue;
const ColumnValue = calc.ColumnValue;
const Axis = calc.Axis;
const Axes = std.ArrayList(Axis);
const Step = calc.Step;

/// Calls `b`: the scalar kernel when every argument is a scalar, per element for a scalar
/// builtin, else the column function.
pub fn call(
    b: Builtin,
    args: []const CalcValue,
    axes: *Axes,
    s: *Scratch,
    d: *Diag,
) Error!CalcValue {
    assert(axes.items.len > 0);
    var buf: [64]Scalar = undefined;
    const room: ?[]Scalar = if (args.len <= buf.len) &buf else if (allScalar(args))
        try s.arena.allocator().alloc(Scalar, args.len)
    else
        null;
    if (room) |r| if (column.scalars(args, r)) |vs| {
        return .{ .scalar = try kernel.call(b, vs, s, d) };
    };
    if (!b.calcOnly()) return .{ .column = try column.builtin(b, args, axes.items, s, d) };
    assert(args.len > 0);
    const name = b.name();
    const y = try wantColumn(args[0], name, d);
    const rest = args[1..];
    const before = axes.items.len;
    const col: ColumnValue = switch (b) {
        .deriv, .integ => try derivInteg(b, axes.items, y, s, d),
        .avg, .rms, .ymax, .ymin, .pp => blk: {
            try wantReal(y, name, d);
            break :blk try perStep(axes, y, name, Reduce{ .b = b }, s, d);
        },
        .at => try at(axes, y, rest[0], name, s, d),
        .cross => try crossCall(axes, y, rest, name, s, d),
        .delay => try delay(axes, y, rest, name, s, d),
        .settle => blk: {
            try wantReal(y, name, d);
            const tol = try wantNum(rest[0], name, d);
            if (tol < 0.0) return d.fail(.X003, .{}, "`settle` tolerance must be >= 0", .{});
            break :blk try perStep(axes, y, name, Settle{ .tol = tol }, s, d);
        },
        .fft => blk: {
            try wantReal(y, name, d);
            break :blk try fft(axes, y, s, d);
        },
        .gain_margin, .phase_margin => try margins(b, axes, y, s, d),
        .ugf, .bw3db => try falls(b, axes, y, s, d),
        .slew => blk: {
            try wantReal(y, name, d);
            break :blk try perStep(axes, y, name, Slew{}, s, d);
        },
        else => unreachable, // the calculator-only builtins with their own ops never get here
    };
    assert(axes.items.len >= before);
    assert(col.axis < axes.items.len);
    return .{ .column = col };
}

fn allScalar(args: []const CalcValue) bool {
    for (args) |a| if (a != .scalar) return false;
    return true;
}

fn derivIntegStep(b: Builtin, x: []const f64, y: []const f64, out: []f64) void {
    assert(b == .deriv or b == .integ);
    if (b == .deriv) waveform.derivStep(x, y, out) else waveform.integStep(x, y, out);
}

fn derivInteg(
    b: Builtin,
    axes: []const Axis,
    y: ColumnValue,
    s: *Scratch,
    d: *Diag,
) Error!ColumnValue {
    assert(b.calcOnly());
    assert(y.axis < axes.len);
    const name = b.name();
    try noBool(y, name, d);
    const ax = axes[y.axis];
    const arena = s.arena.allocator();
    const re = try arena.alloc(f64, y.re.len);
    const im = try arena.alloc(f64, y.im.len);
    for (ax.steps) |st| {
        const x = ax.x[st.start..st.end];
        derivIntegStep(b, x, y.re[st.start..st.end], re[st.start..st.end]);
        if (im.len == 0) continue;
        derivIntegStep(b, x, y.im[st.start..st.end], im[st.start..st.end]);
    }
    try column.checkFinite(re, name, d);
    try column.checkFinite(im, name, d);
    return .{ .kind = y.kind, .re = re, .im = im, .axis = y.axis, .owned = true };
}

fn crossCall(
    axes: *Axes,
    y: ColumnValue,
    rest: []const CalcValue,
    name: []const u8,
    s: *Scratch,
    d: *Diag,
) Error!ColumnValue {
    assert(rest.len >= 1);
    assert(rest.len <= 3);
    try wantReal(y, name, d);
    const level = try wantNum(rest[0], name, d);
    const edge = if (rest.len > 1) try wantInt(rest[1], name, -1, 1, d) else 0;
    const nth = if (rest.len > 2) try wantInt(rest[2], name, 1, std.math.maxInt(i64), d) else 1;
    return perStep(axes, y, name, Cross{ .level = level, .edge = edge, .nth = nth }, s, d);
}

fn delay(
    axes: *Axes,
    y: ColumnValue,
    rest: []const CalcValue,
    name: []const u8,
    s: *Scratch,
    d: *Diag,
) Error!ColumnValue {
    assert(rest.len == 3);
    assert(y.axis < axes.items.len);
    try wantReal(y, name, d);
    const l1 = try wantNum(rest[0], name, d);
    const l2 = try wantNum(rest[2], name, d);
    const y2 = try wantColumn(rest[1], name, d);
    try wantReal(y2, name, d);
    if (y2.axis != y.axis) return d.fail(
        .X011,
        .{},
        "`delay` signals are on different sweep axes",
        .{},
    );
    const ax = axes.items[y.axis];
    const re = try s.arena.allocator().alloc(f64, ax.steps.len);
    for (ax.steps, re) |st, *r| {
        const x = ax.x[st.start..st.end];
        r.* = waveform.cross(
            x,
            y2.re[st.start..st.end],
            l2,
            0,
            1,
        ) - waveform.cross(x, y.re[st.start..st.end], l1, 0, 1);
    }
    try column.checkFinite(re, name, d);
    return column.realColumn(re, try perStepAxis(axes, y.axis, s), true);
}

fn margins(b: Builtin, axes: *Axes, y: ColumnValue, s: *Scratch, d: *Diag) Error!ColumnValue {
    assert(b.calcOnly());
    assert(y.axis < axes.items.len);
    const name = b.name();
    try noBool(y, name, d);
    const ax = axes.items[y.axis];
    const arena = s.arena.allocator();
    const out = try arena.alloc(f64, ax.steps.len);
    const phase = try arena.alloc(f64, y.re.len);
    const which: waveform.Margin = if (b == .gain_margin) .gain else .phase;
    for (ax.steps, out) |st, *o| {
        const im = if (y.im.len == 0) y.im else y.im[st.start..st.end];
        o.* = waveform.margin(which, y.re[st.start..st.end], im, phase[st.start..st.end]);
    }
    try column.checkFinite(out, name, d);
    return column.realColumn(out, try perStepAxis(axes, y.axis, s), true);
}

/// `ugf(h)` and `bw3db(h)`: where the magnitude falls through 1, or 3 dB below its first point.
fn falls(b: Builtin, axes: *Axes, y: ColumnValue, s: *Scratch, d: *Diag) Error!ColumnValue {
    assert(b == .ugf or b == .bw3db);
    assert(y.axis < axes.items.len);
    const name = b.name();
    try noBool(y, name, d);
    const ax = axes.items[y.axis];
    const out = try s.arena.allocator().alloc(f64, ax.steps.len);
    for (ax.steps, out) |st, *o| {
        const im = if (y.im.len == 0) y.im else y.im[st.start..st.end];
        const below: waveform.Below = if (b == .ugf) .unity else .first;
        const x = ax.x[st.start..st.end];
        o.* = waveform.fallsBelow(below, x, y.re[st.start..st.end], im);
    }
    if (column.firstNonfinite(out)) |i| return d.fail(
        .X010,
        .{},
        "`{s}` has no answer in sweep step {d}",
        .{ name, i },
    );
    return column.realColumn(out, try perStepAxis(axes, y.axis, s), true);
}

/// `at(y, x0)`: x0 is a number, or one value per sweep step of y (a reduction such as
/// `cross(...)`): step k is read at its own x. Complex columns interpolate both parts.
fn at(
    axes: *Axes,
    y: ColumnValue,
    x0: CalcValue,
    name: []const u8,
    s: *Scratch,
    d: *Diag,
) Error!ColumnValue {
    try noBool(y, name, d);
    const per = findAxis(axes.items, .per_step, y.axis);
    var one: [1]f64 = undefined;
    const xs: []const f64 = switch (x0) {
        .column => |c| if (c.kind == .real and per != null and per.? == c.axis) c.re else {
            return d.fail(.X003, .{}, "`{s}` needs a number or one value per sweep step " ++
                "(e.g. cross(...)) as its x, got a column", .{name});
        },
        .scalar => blk: {
            one[0] = try wantNum(x0, name, d);
            break :blk &one;
        },
    };
    const steps = axes.items[y.axis].steps.len;
    assert(y.axis < axes.items.len);
    assert(xs.len == 1 or xs.len == steps);
    const re_col = column.realColumn(y.re, y.axis, false);
    const re = try perStep(axes, re_col, name, Interp{ .xs = xs }, s, d);
    if (y.kind != .complex) return re;
    const im_col = column.realColumn(y.im, y.axis, false);
    const im = try perStep(axes, im_col, name, Interp{ .xs = xs }, s, d);
    assert(re.axis == im.axis);
    assert(re.re.len == im.re.len);
    return .{ .kind = .complex, .re = re.re, .im = im.re, .axis = re.axis, .owned = true };
}

fn wantColumn(v: CalcValue, name: []const u8, d: *Diag) Error!ColumnValue {
    assert(name.len > 0);
    return switch (v) {
        .column => |c| blk: {
            assert(c.kind == .complex or c.im.len == 0);
            break :blk c;
        },
        .scalar => |x| d.fail(
            .X003,
            .{},
            "`{s}` needs a column, got {s}",
            .{ name, kernel.typeName(x) },
        ),
    };
}

fn wantReal(c: ColumnValue, name: []const u8, d: *Diag) Error!void {
    assert(c.im.len == 0 or c.kind == .complex);
    if (c.kind == .real) {
        assert(c.im.len == 0);
        return;
    }
    return d.fail(.X003, .{}, "`{s}` needs a real column", .{name});
}

fn noBool(c: ColumnValue, name: []const u8, d: *Diag) Error!void {
    assert(name.len > 0);
    if (c.kind == .bool) try wantReal(c, name, d);
}

fn wantNum(v: CalcValue, name: []const u8, d: *Diag) Error!f64 {
    assert(name.len > 0);
    return switch (v) {
        .scalar => |x| switch (x) {
            .int => |i| @floatFromInt(i),
            .num => |n| n,
            else => d.fail(
                .X003,
                .{},
                "`{s}` needs a number, got {s}",
                .{ name, kernel.typeName(x) },
            ),
        },
        .column => d.fail(.X003, .{}, "`{s}` needs a scalar here, got a column", .{name}),
    };
}

fn wantInt(v: CalcValue, name: []const u8, lo: i64, hi: i64, d: *Diag) Error!i64 {
    assert(lo <= hi);
    if (v == .scalar and v.scalar == .int) {
        if (v.scalar.int >= lo and v.scalar.int <= hi) return v.scalar.int;
    }
    return d.fail(.X003, .{}, "`{s}`: argument out of range or not an int", .{name});
}

/// The derived axis of `kind` over `parent`, if it exists yet.
fn findAxis(axes: []const Axis, kind: calc.AxisKind, parent: u32) ?u32 {
    assert(kind != .plot);
    assert(parent < axes.len);
    for (axes, 0..) |a, i| if (a.kind == kind and a.parent == parent) return @intCast(i);
    return null;
}

/// The per-step axis of `parent` (x = 0, 1, …; one step), created on first use.
fn perStepAxis(axes: *Axes, parent: u32, s: *Scratch) Error!u32 {
    assert(parent < axes.items.len);
    if (findAxis(axes.items, .per_step, parent)) |i| return i;
    const n = axes.items[parent].steps.len;
    const arena = s.arena.allocator();
    const x = try arena.alloc(f64, n);
    for (x, 0..) |*v, i| v.* = @floatFromInt(i);
    const steps = try arena.alloc(Step, 1);
    steps[0] = .{ .start = 0, .end = @intCast(n) };
    try axes.append(arena, .{ .x = x, .steps = steps, .parent = parent, .kind = .per_step });
    assert(findAxis(axes.items, .per_step, parent).? == axes.items.len - 1);
    return @intCast(axes.items.len - 1);
}

const Reduce = struct {
    b: Builtin,
    fn f(r: Reduce, x: []const f64, y: []const f64, k: usize) f64 {
        _ = k;
        return waveform.reduce(r.b, x, y);
    }
};
const Settle = struct {
    tol: f64,
    fn f(r: Settle, x: []const f64, y: []const f64, k: usize) f64 {
        _ = k;
        return waveform.settle(x, y, r.tol);
    }
};
const Slew = struct {
    fn f(_: Slew, x: []const f64, y: []const f64, k: usize) f64 {
        _ = k;
        return waveform.slew(x, y);
    }
};
const Cross = struct {
    level: f64,
    edge: i64,
    nth: i64,
    fn f(r: Cross, x: []const f64, y: []const f64, k: usize) f64 {
        _ = k;
        return waveform.cross(x, y, r.level, r.edge, r.nth);
    }
};
const Interp = struct {
    xs: []const f64,
    fn f(r: Interp, x: []const f64, y: []const f64, k: usize) f64 {
        return waveform.interp(x, y, if (r.xs.len == 1) r.xs[0] else r.xs[k]);
    }
};

/// One value per step of y's axis; NaN (no answer) is X010.
fn perStep(
    axes: *Axes,
    y: ColumnValue,
    name: []const u8,
    f: anytype,
    s: *Scratch,
    d: *Diag,
) Error!ColumnValue {
    const ax = axes.items[y.axis];
    assert(y.re.len == ax.x.len);
    const re = try s.arena.allocator().alloc(f64, ax.steps.len);
    assert(y.axis < axes.items.len);
    for (ax.steps, re, 0..) |st, *r, k| r.* = f.f(
        ax.x[st.start..st.end],
        y.re[st.start..st.end],
        k,
    );
    if (column.firstNonfinite(re)) |i| return d.fail(
        .X010,
        .{},
        "`{s}` has no answer in sweep step {d}",
        .{ name, i },
    );
    const axis = try perStepAxis(axes, y.axis, s);
    assert(axes.items[axis].x.len == re.len); // one value per sweep step
    return column.realColumn(re, axis, true);
}

/// Single-sided spectrum per step: resample uniformly onto the next power of two, forward
/// transform, keep bins 0..m/2 scaled to amplitude; bin k is at k / span.
fn fft(axes: *Axes, y: ColumnValue, s: *Scratch, d: *Diag) Error!ColumnValue {
    const arena = s.arena.allocator();
    var re: std.ArrayList(f64) = .empty;
    var im: std.ArrayList(f64) = .empty;
    var fx: std.ArrayList(f64) = .empty;
    const src = axes.items[y.axis];
    assert(y.re.len == src.x.len);
    const steps = try arena.alloc(Step, src.steps.len);
    var bins: usize = 0;
    for (src.steps) |st| {
        bins += std.math.ceilPowerOfTwoAssert(usize, @max(st.end - st.start, 1)) / 2;
    }
    try re.ensureTotalCapacity(arena, bins);
    try im.ensureTotalCapacity(arena, bins);
    try fx.ensureTotalCapacity(arena, bins);
    for (src.steps, steps) |st, *out| {
        const xs = src.x[st.start..st.end];
        const ys = y.re[st.start..st.end];
        const n = xs.len;
        const span = if (n >= 2) xs[n - 1] - xs[0] else 0.0;
        if (n < 2 or span <= 0.0 or std.math.isNan(span)) {
            return d.fail(
                .X011,
                .{},
                "`fft` needs at least 2 points and an increasing axis per step",
                .{},
            );
        }
        const m = std.math.ceilPowerOfTwoAssert(usize, n);
        const buf = try resample(arena, xs, ys, m);
        try fft_mod.forward(arena, buf);
        const start: u32 = @intCast(re.items.len);
        const mf: f64 = @floatFromInt(m);
        for (buf[0 .. m / 2], 0..) |v, k| {
            const scale = (if (k == 0) @as(f64, 1.0) else 2.0) / mf;
            fx.appendAssumeCapacity(@as(f64, @floatFromInt(k)) / span);
            re.appendAssumeCapacity(v.re * scale);
            im.appendAssumeCapacity(v.im * scale);
        }
        out.* = .{ .start = start, .end = @intCast(re.items.len) };
    }
    assert(re.items.len == bins); // m/2 bins per step, m = the step's padded size
    assert(im.items.len == re.items.len);
    assert(fx.items.len == re.items.len);
    try column.checkFinite(re.items, "fft", d);
    try column.checkFinite(im.items, "fft", d);
    const axis = findAxis(axes.items, .fft, y.axis) orelse blk: {
        try axes.append(arena, .{ .x = fx.items, .steps = steps, .parent = y.axis, .kind = .fft });
        break :blk @as(u32, @intCast(axes.items.len - 1));
    };
    assert(axes.items[axis].x.len == re.items.len);
    return .{ .kind = .complex, .re = re.items, .im = im.items, .axis = axis, .owned = true };
}

/// Rust `f64::clamp(x, 0.0, 1.0)`: NaN passes through, a zero keeps its sign.
fn clamp01(x: f64) f64 {
    var r = x;
    if (r < 0.0) r = 0.0;
    if (r > 1.0) r = 1.0;
    assert(std.math.isNan(r) or (r >= 0.0 and r <= 1.0));
    return r;
}

/// m uniform samples over [x0, x_end) by linear interpolation; one forward pass.
fn resample(
    arena: std.mem.Allocator,
    xs: []const f64,
    ys: []const f64,
    m: usize,
) Error![]dmath.Cnum {
    assert(xs.len >= 2);
    assert(xs.len == ys.len);
    const out = try arena.alloc(dmath.Cnum, m);
    const x0 = xs[0];
    const span = xs[xs.len - 1] - xs[0];
    const mf: f64 = @floatFromInt(m);
    var k: usize = 0;
    for (out, 0..) |*o, i| {
        const t = x0 + span * @as(f64, @floatFromInt(i)) / mf;
        while (k + 2 < xs.len and xs[k + 1] <= t) k += 1;
        const a = xs[k];
        const b = xs[k + 1];
        const v = if (b > a) ys[k] + (ys[k + 1] - ys[k]) * clamp01((t - a) / (b - a)) else ys[k];
        o.* = .{ .re = v, .im = 0.0 };
    }
    return out;
}
