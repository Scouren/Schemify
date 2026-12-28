//! Element-wise calculator work: operands and a scalar kernel → one column on their common axis.
//! Operators and builtins reuse the scalar kernels per element, so both modes agree by
//! construction. Three shapes take a straight loop with the same arithmetic (bit-identical, just
//! faster): real `+ - * /` and comparisons, a one-argument `abs` or elementary function of a real
//! column, and a column `?:` choosing between real operands. Columns live in the scratch arena; an
//! owned operand is written in place.

const std = @import("std");
const assert = std.debug.assert;
const expr = @import("expr.zig");
const eval = @import("eval.zig");
const kernel = @import("kernel.zig");
const dmath = @import("dmath.zig");
const calc = @import("calc.zig");
const OpKind = @import("program.zig").OpKind;
const Builtin = @import("builtin.zig").Builtin;

const Scalar = eval.Scalar;
const Scratch = eval.Scratch;
const Diag = expr.Diag;
const Error = expr.Error;
const CalcValue = calc.CalcValue;
const ColumnValue = calc.ColumnValue;
const ColumnKind = calc.ColumnKind;
const Axis = calc.Axis;

/// Builds a column one element at a time, widening real to complex.
const Builder = struct {
    kind: ?ColumnKind = null,
    re: std.ArrayList(f64) = .empty,
    im: std.ArrayList(f64) = .empty,

    fn push(b: *Builder, arena: std.mem.Allocator, v: Scalar, d: *Diag) Error!void {
        assert(b.im.items.len == 0 or b.im.items.len == b.re.items.len);
        const k: ColumnKind, const re: f64, const im: f64 = switch (v) {
            .int => |x| .{ .real, @floatFromInt(x), 0.0 },
            .num => |x| .{ .real, x, 0.0 },
            .cnum => |z| .{ .complex, z[0], z[1] },
            .bool => |t| .{ .bool, if (t) 1.0 else 0.0, 0.0 },
            .str => return d.fail(.X003, .{}, "string columns do not exist", .{}),
        };
        if (b.kind == null) {
            b.kind = k;
        } else if (b.kind.? == k or (b.kind.? == .complex and k == .real)) {
            // the first kind sticks; complex absorbs real (im 0)
        } else if (b.kind.? == .real and k == .complex) {
            b.kind = .complex;
            try b.im.appendNTimes(arena, 0.0, b.re.items.len);
        } else {
            return d.fail(.X003, .{}, "column mixes bool and numeric elements", .{});
        }
        try b.re.append(arena, re);
        if (b.kind.? == .complex) try b.im.append(arena, im);
        assert(b.kind != null);
        if (b.kind.? == .complex) assert(b.im.items.len == b.re.items.len);
        if (b.kind.? != .complex) assert(b.im.items.len == 0);
    }

    fn finish(b: *Builder, axis: u32) ColumnValue {
        const kind = b.kind orelse .real;
        assert(kind == .complex or b.im.items.len == 0);
        if (kind == .complex) assert(b.im.items.len == b.re.items.len);
        return .{ .kind = kind, .re = b.re.items, .im = b.im.items, .axis = axis, .owned = true };
    }
};

fn childOf(axes: []const Axis, c: u32, p: u32) bool {
    assert(c < axes.len);
    assert(p < axes.len);
    return axes[c].kind == .per_step and axes[c].parent == p;
}

/// The axis every column argument lives on (or broadcasts to); X011 for unrelated axes.
fn commonAxis(args: []const CalcValue, axes: []const Axis, d: *Diag) Error!u32 {
    assert(args.len > 0);
    assert(axes.len > 0);
    var target: ?u32 = null;
    for (args) |a| {
        if (a != .column) continue;
        const ax = a.column.axis;
        if (target) |t| {
            if (t == ax or childOf(axes, ax, t)) continue;
            if (childOf(axes, t, ax)) {
                target = ax;
                continue;
            }
            return d.fail(.X011, .{}, "columns are on different sweep axes", .{});
        }
        target = ax;
    }
    const t = target orelse unreachable; // elementwise needs a column argument
    assert(t < axes.len);
    for (args) |a| if (a == .column and a.column.axis != t and !childOf(axes, a.column.axis, t)) {
        return d.fail(.X011, .{}, "columns are on different sweep axes", .{});
    };
    return t;
}

fn at(v: []const f64, i: usize) f64 {
    return if (i < v.len) v[i] else 0.0;
}

/// Element `i` of `c` as a scalar (out-of-range reads 0).
pub fn element(c: ColumnValue, i: usize) Scalar {
    assert(c.kind == .complex or c.im.len == 0);
    return switch (c.kind) {
        .real => .{ .num = at(c.re, i) },
        .complex => .{ .cnum = .{ at(c.re, i), at(c.im, i) } },
        .bool => .{ .bool = i < c.re.len and c.re[i] != 0.0 },
    };
}

/// Applies `f.call(vs, s, d) Error!Scalar` per element; per-step columns repeat over their
/// parent's steps, scalars over everything. Kernel errors get ` (at point {i})`.
pub fn elementwise(
    args: []const CalcValue,
    axes: []const Axis,
    f: anytype,
    s: *Scratch,
    d: *Diag,
) Error!ColumnValue {
    const axis = try commonAxis(args, axes, d);
    assert(axis < axes.len);
    assert(args.len > 0);
    const ax = axes[axis];
    const arena = s.arena.allocator();
    var vs = try arena.alloc(Scalar, args.len);
    var out: Builder = .{};
    try out.re.ensureTotalCapacity(arena, ax.x.len);
    for (ax.steps, 0..) |st, si| {
        for (st.start..st.end) |i| {
            for (args, 0..) |a, k| vs[k] = switch (a) {
                .scalar => |v| v,
                .column => |c| element(c, if (c.axis == axis) i else si),
            };
            const v = f.call(vs, s, d) catch |e| {
                if (e == error.Expr) try d.atPoint(i);
                return e;
            };
            try out.push(arena, v, d);
        }
    }
    assert(out.re.items.len == ax.x.len);
    return out.finish(axis);
}

/// What a straight loop makes of an operand: unusable, a number, or a real column.
const Real = union(enum) { no, number, column: u32 };

fn realOf(v: CalcValue) Real {
    return switch (v) {
        .scalar => |x| if (x == .int or x == .num) .number else .no,
        .column => |c| if (c.kind == .real) .{ .column = c.axis } else .no,
    };
}

/// The axis one straight loop over `a` and `b` runs on; null when either cannot take one,
/// or the columns are on different axes (two numbers never reach it: one operand is a column).
fn sharedAxis(a: CalcValue, b: CalcValue) ?u32 {
    return switch (realOf(a)) {
        .no => null,
        .number => switch (realOf(b)) {
            .no, .number => null,
            .column => |y| y,
        },
        .column => |x| switch (realOf(b)) {
            .no => null,
            .number => x,
            .column => |y| if (x == y) x else null,
        },
    };
}

/// Whether `v` takes a straight loop on `axis`: a number or a real column there.
fn onAxis(v: CalcValue, axis: u32) bool {
    return switch (realOf(v)) {
        .no => false,
        .number => true,
        .column => |x| x == axis,
    };
}

fn scalarF64(v: Scalar) f64 {
    return switch (v) {
        .int => |x| @floatFromInt(x),
        .num => |x| x,
        else => unreachable, // realOf checked it
    };
}

const BinaryF = struct {
    op: OpKind,
    pub fn call(f: BinaryF, vs: []const Scalar, s: *Scratch, d: *Diag) Error!Scalar {
        assert(vs.len == 2);
        return kernel.binary(f.op, vs[0], vs[1], s, d);
    }
};

/// Column binary operator: real `+ - * /` and comparisons on one axis take a straight loop,
/// in place when an operand is owned; everything else goes element-wise.
pub fn columnBinary(
    op: OpKind,
    a: CalcValue,
    b: CalcValue,
    axes: []const Axis,
    s: *Scratch,
    d: *Diag,
) Error!ColumnValue {
    assert(a == .column or b == .column);
    const cmp = kernel.isComparison(op);
    const straight = cmp or op == .add or op == .sub or op == .mul or op == .div;
    const common = sharedAxis(a, b);
    if (!straight or common == null) {
        const args = [2]CalcValue{ a, b };
        return elementwise(&args, axes, BinaryF{ .op = op }, s, d);
    }
    const axis = common.?;
    if (cmp) {
        assert(!hasNan(a));
        assert(!hasNan(b));
    }
    const re = try arith(op, a, b, s.arena.allocator());
    assert(re.len == axes[axis].x.len);
    if (cmp) return .{ .kind = .bool, .re = re, .im = &.{}, .axis = axis, .owned = true };
    if (firstNonfinite(re)) |i| {
        const e = kernel.nonFinite(re[i], kernel.opStr(op), d);
        try d.atPoint(i);
        return e;
    }
    return realColumn(re, axis, true);
}

fn hasNan(v: CalcValue) bool {
    return switch (v) {
        .scalar => |x| std.math.isNan(scalarF64(x)),
        .column => |c| for (c.re) |x| {
            if (std.math.isNan(x)) break true;
        } else false,
    };
}

/// A real column of `re` on `axis`; `owned` as given.
pub fn realColumn(re: []const f64, axis: u32, owned: bool) ColumnValue {
    return .{ .kind = .real, .re = re, .im = &.{}, .axis = axis, .owned = owned };
}

fn truth(b: bool) f64 {
    return if (b) 1.0 else 0.0;
}

fn apply(op: OpKind, x: f64, y: f64) f64 {
    return switch (op) {
        .add => x + y,
        .sub => x - y,
        .mul => x * y,
        .div => x / y,
        .eq => truth(x == y),
        .ne => truth(x != y),
        .lt => truth(x < y),
        .le => truth(x <= y),
        .gt => truth(x > y),
        .ge => truth(x >= y),
        else => unreachable, // straight operators only
    };
}

/// `x op y` per point into whichever column operand is owned (left first), else a new one.
// tidy: hot
fn arith(op: OpKind, a: CalcValue, b: CalcValue, arena: std.mem.Allocator) Error![]f64 {
    const ac = a == .column;
    const bc = b == .column;
    assert(ac or bc);
    const n = if (ac) a.column.re.len else b.column.re.len;
    if (ac and bc) assert(a.column.re.len == b.column.re.len);
    const dst: []f64 = if (ac and a.column.owned)
        @constCast(a.column.re)
    else if (bc and b.column.owned) @constCast(b.column.re) else try arena.alloc(f64, n);
    switch (op) {
        inline .add, .sub, .mul, .div, .eq, .ne, .lt, .le, .gt, .ge => |o| {
            if (ac and bc) {
                for (dst, a.column.re, b.column.re) |*r, x, y| r.* = apply(o, x, y);
            } else if (ac) {
                const y = scalarF64(b.scalar);
                for (dst, a.column.re) |*r, x| r.* = apply(o, x, y);
            } else {
                const x = scalarF64(a.scalar);
                for (dst, b.column.re) |*r, y| r.* = apply(o, x, y);
            }
        },
        else => unreachable, // straight operators only
    }
    return dst;
}

/// `f` of every value, in place when `v` is owned, else into a new column.
fn map(v: ColumnValue, arena: std.mem.Allocator, comptime f: anytype, ctx: anytype) Error![]f64 {
    const dst: []f64 = if (v.owned) @constCast(v.re) else try arena.alloc(f64, v.re.len);
    for (dst, v.re) |*r, x| r.* = f(ctx, x);
    assert(dst.len == v.re.len);
    return dst;
}

/// `-v` of a column part, in place when owned.
pub fn negated(part: []const f64, owned: bool, arena: std.mem.Allocator) Error![]f64 {
    const dst: []f64 = if (owned) @constCast(part) else try arena.alloc(f64, part.len);
    for (dst, part) |*r, x| r.* = -x;
    assert(dst.len == part.len);
    return dst;
}

const CallF = struct {
    b: Builtin,
    pub fn call(f: CallF, vs: []const Scalar, s: *Scratch, d: *Diag) Error!Scalar {
        assert(vs.len > 0);
        return kernel.call(f.b, vs, s, d);
    }
};

fn realF(b: Builtin, x: f64) f64 {
    assert(b == .abs or b == .sqrt or b.elementary());
    return switch (b) {
        .abs => @abs(x),
        .sqrt => @sqrt(x),
        else => dmath.real(b, x),
    };
}

/// A non-calculator builtin with a column argument: `abs` or an elementary function of one
/// real column takes a straight loop, the rest go element by element.
pub fn builtin(
    b: Builtin,
    args: []const CalcValue,
    axes: []const Axis,
    s: *Scratch,
    d: *Diag,
) Error!ColumnValue {
    assert(!b.calcOnly());
    const mapped = b == .abs or b.elementary();
    const one_real = args.len == 1 and args[0] == .column and args[0].column.kind == .real;
    if (!(mapped and one_real)) return elementwise(args, axes, CallF{ .b = b }, s, d);
    const c = args[0].column;
    const re = try map(c, s.arena.allocator(), realF, b);
    if (b != .abs) if (firstNonfinite(re)) |i| {
        const e = kernel.nonFinite(re[i], b.name(), d);
        try d.atPoint(i);
        return e;
    };
    assert(c.im.len == 0);
    return realColumn(re, c.axis, true);
}

const SelectF = struct {
    pub fn call(_: SelectF, vs: []const Scalar, s: *Scratch, d: *Diag) Error!Scalar {
        _ = .{ s, d };
        assert(vs.len == 3);
        return if (vs[0] == .bool and vs[0].bool) vs[1] else vs[2];
    }
};

/// `cond ? t : e` with a bool column condition (both arms evaluated): a straight loop when
/// both arms are numbers or real columns on the condition's axis, else element-wise.
pub fn select(
    cond: ColumnValue,
    t: CalcValue,
    e: CalcValue,
    axes: []const Axis,
    s: *Scratch,
    d: *Diag,
) Error!ColumnValue {
    assert(cond.kind == .bool);
    if (!(onAxis(t, cond.axis) and onAxis(e, cond.axis))) {
        const args = [3]CalcValue{ .{ .column = cond }, t, e };
        return elementwise(&args, axes, SelectF{}, s, d);
    }
    if (t == .column) assert(t.column.re.len == cond.re.len);
    if (e == .column) assert(e.column.re.len == cond.re.len);
    const out: []f64 = if (cond.owned) @constCast(cond.re) else try s.arena.allocator().dupe(
        f64,
        cond.re,
    );
    for (out, 0..) |*c, i| {
        const a = if (t == .column) t.column.re[i] else scalarF64(t.scalar);
        const b = if (e == .column) e.column.re[i] else scalarF64(e.scalar);
        c.* = if (c.* != 0.0) a else b;
    }
    assert(out.len == axes[cond.axis].x.len);
    return realColumn(out, cond.axis, true);
}

/// The arguments as scalars into `buf`, or null when any is a column.
pub fn scalars(args: []const CalcValue, buf: []Scalar) ?[]Scalar {
    assert(buf.len >= args.len);
    for (args, 0..) |a, k| {
        if (a != .scalar) return null;
        buf[k] = a.scalar;
    }
    return buf[0..args.len];
}

/// A representative scalar of `v` for type-error messages.
pub fn representativeScalar(v: CalcValue) Scalar {
    const r = switch (v) {
        .scalar => |x| x,
        .column => |c| element(c, 0),
    };
    assert(r != .str or v == .scalar);
    return r;
}

/// X010 naming `name` and the first non-finite point of `v`.
pub fn checkFinite(v: []const f64, name: []const u8, d: *Diag) Error!void {
    assert(name.len > 0);
    const i = firstNonfinite(v) orelse return;
    return d.fail(.X010, .{}, "`{s}` has no finite value at point {d}", .{ name, i });
}

/// Index of the first non-finite value: an 8-lane OR over exponent bits, then the scalar
/// oracle on the chunk (or the tail) that holds the hit.
// tidy: hot
pub fn firstNonfinite(v: []const f64) ?usize {
    const exp: u64 = 0x7ff0_0000_0000_0000;
    const lanes = 8;
    // tidy: allow(fixed-vector-width) the 8-lane scan; the result is width independent
    const U = @Vector(lanes, u64);
    const tail = v.len - v.len % lanes;
    assert(tail % lanes == 0);
    assert(tail <= v.len);
    var bad: @Vector(lanes, bool) = @splat(false);
    var i: usize = 0;
    while (i < tail) : (i += lanes) {
        const w: U = @bitCast(@as(@Vector(lanes, f64), v[i..][0..lanes].*));
        bad = bad | ((w & @as(U, @splat(exp))) == @as(U, @splat(exp)));
    }
    const r = if (@reduce(.Or, bad))
        firstNonfiniteScalar(v[0..tail])
    else if (firstNonfiniteScalar(v[tail..])) |k| k + tail else null;
    assert(r == firstNonfiniteScalar(v));
    return r;
}

fn firstNonfiniteScalar(v: []const f64) ?usize {
    for (v, 0..) |x, i| if (!std.math.isFinite(x)) return i;
    return null;
}

test "firstNonfinite matches the oracle" {
    var clean: [27]f64 = undefined;
    for (0..clean.len + 1) |n| {
        for (clean[0..n], 0..) |*x, i| x.* = @as(f64, @floatFromInt(i)) - 4.0;
        try std.testing.expectEqual(@as(?usize, null), firstNonfinite(clean[0..n]));
        const bads = [_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) };
        for (0..n) |k| for (bads) |bad| {
            var v = clean;
            v[k] = bad;
            if (k + 1 < n) v[n - 1] = std.math.nan(f64);
            try std.testing.expectEqual(@as(?usize, k), firstNonfinite(v[0..n]));
        };
    }
    try std.testing.expectEqual(
        @as(?usize, null),
        firstNonfinite(&.{ std.math.floatMax(f64), std.math.floatMin(f64), -0.0 }),
    );
}

test "a straight loop needs real operands on one axis" {
    const num: CalcValue = .{ .scalar = .{ .int = 3 } };
    const flag: CalcValue = .{ .scalar = .{ .bool = true } };
    const re1 = realColumn(&.{ 1.0, 2.0 }, 1, false);
    const re2 = realColumn(&.{ 1.0, 2.0 }, 2, true);
    var cplx = re1;
    cplx.kind = .complex;
    var mask = re1;
    mask.kind = .bool;
    const on1: CalcValue = .{ .column = re1 };
    const on2: CalcValue = .{ .column = re2 };
    try std.testing.expectEqual(@as(?u32, 1), sharedAxis(num, on1));
    try std.testing.expectEqual(@as(?u32, 1), sharedAxis(on1, num));
    try std.testing.expectEqual(@as(?u32, 2), sharedAxis(on2, on2));
    try std.testing.expectEqual(@as(?u32, null), sharedAxis(on1, on2));
    try std.testing.expectEqual(@as(?u32, null), sharedAxis(flag, on1));
    try std.testing.expectEqual(@as(?u32, null), sharedAxis(on1, .{ .column = cplx }));
    try std.testing.expectEqual(@as(?u32, null), sharedAxis(.{ .column = mask }, num));
    try std.testing.expect(onAxis(num, 7));
    try std.testing.expect(onAxis(on2, 2));
    try std.testing.expect(!onAxis(on2, 1));
    try std.testing.expect(!onAxis(flag, 0));
}
