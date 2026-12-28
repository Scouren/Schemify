//! Scalar kernels: an operator or builtin and its scalar operands → one scalar or a spanned-later
//! error. Shared by the scalar evaluator, constant folding and the calculator's element-wise path,
//! so all three agree by construction. Transcendentals go through `dmath`/`libm`. Strings are
//! appended to the scratch strings.

const std = @import("std");
const assert = std.debug.assert;
const text = @import("../text/text.zig");
const expr = @import("expr.zig");
const eval = @import("eval.zig");
const dmath = @import("dmath.zig");
const libm = @import("libm.zig");
const num_text = @import("num_text.zig");
const spectre = @import("spectre.zig");
const OpKind = @import("program.zig").OpKind;
const Builtin = @import("builtin.zig").Builtin;

const Scalar = eval.Scalar;
const Scratch = eval.Scratch;
const Diag = expr.Diag;
const Error = expr.Error;
const Cnum = dmath.Cnum;

/// `-x` and `!b`.
pub fn unary(op: OpKind, a: Scalar, d: *Diag) Error!Scalar {
    assert(op == .neg or op == .not);
    const r: ?Scalar = switch (a) {
        .int => |x| if (op == .neg) (if (x == std.math.minInt(i64))
            Scalar{ .num = -@as(f64, @floatFromInt(x)) }
        else
            Scalar{ .int = -x }) else null,
        .num => |x| if (op == .neg) Scalar{ .num = -x } else null,
        .cnum => |z| if (op == .neg) Scalar{ .cnum = .{ -z[0], -z[1] } } else null,
        .bool => |b| if (op == .not) Scalar{ .bool = !b } else null,
        .str => null,
    };
    const v = r orelse return d.fail(
        .X003,
        .{},
        "`{s}` cannot take {s}",
        .{ opStr(op), typeName(a) },
    );
    assert((v == .bool) == (op == .not));
    return v;
}

fn isNumeric(v: Scalar) bool {
    return v == .int or v == .num;
}

/// Binary operators: int stays int for `+ - * %` unless it overflows; `/` and `^` are num;
/// cnum absorbs int/num; `str + str` concatenates; comparisons of int/num compare as num.
pub fn binary(op: OpKind, a: Scalar, b: Scalar, s: *Scratch, d: *Diag) Error!Scalar {
    assert(op != .neg);
    assert(op != .not);
    const eq_op = op == .eq or op == .ne;
    const r: Scalar = blk: {
        if (a == .int and b == .int) break :blk try intBinary(op, a.int, b.int, d);
        if (isNumeric(a) and isNumeric(b)) break :blk try numBinary(op, real(a), real(b), d);
        if (a == .cnum and b == .cnum and eq_op) {
            const same = a.cnum[0] == b.cnum[0] and a.cnum[1] == b.cnum[1];
            break :blk .{ .bool = same == (op == .eq) };
        }
        if ((a == .cnum or isNumeric(a)) and (b == .cnum or isNumeric(b))) {
            break :blk try cnumBinary(op, a, b, d);
        }
        if (a == .str and b == .str) break :blk try strBinary(op, a.str, b.str, s, d);
        if (a == .bool and b == .bool and eq_op) {
            break :blk .{ .bool = (a.bool == b.bool) == (op == .eq) };
        }
        return typeErr(opStr(op), a, b, d);
    };
    assert((r == .bool) == isComparison(op));
    return r;
}

/// Whether `op` compares (`== != < <= > >=`).
pub fn isComparison(op: OpKind) bool {
    return switch (op) {
        .eq, .ne, .lt, .le, .gt, .ge => true,
        else => false,
    };
}

/// `Num(x)` if finite, else X010 naming `what`.
pub fn finite(x: f64, what: []const u8, d: *Diag) Error!Scalar {
    assert(what.len > 0);
    if (std.math.isFinite(x)) return .{ .num = x };
    return nonFinite(x, what, d);
}

/// X010 `` `what` produced NaN|infinity `` for non-finite `x`.
pub fn nonFinite(x: f64, what: []const u8, d: *Diag) Error {
    assert(!std.math.isFinite(x));
    const kind = if (std.math.isNan(x)) "NaN" else "infinity";
    return d.fail(.X010, .{}, "`{s}` produced {s}", .{ what, kind });
}

/// `Cnum(z)` if both parts are finite, else X010 naming `what`.
pub fn complexFinite(z: Cnum, what: []const u8, d: *Diag) Error!Scalar {
    assert(what.len > 0);
    if (std.math.isFinite(z.re) and std.math.isFinite(z.im)) return .{ .cnum = .{ z.re, z.im } };
    return d.fail(.X010, .{}, "`{s}` produced a non-finite complex value", .{what});
}

/// The type name of `v`.
pub fn typeName(v: Scalar) []const u8 {
    return switch (v) {
        .int => "int",
        .num => "num",
        .bool => "bool",
        .cnum => "cnum",
        .str => "str",
    };
}

/// The source spelling of an operator.
pub fn opStr(op: OpKind) []const u8 {
    const s = opStrRaw(op);
    assert(s.len > 0);
    assert(s.len <= 7);
    return s;
}

// tidy: allow-fn(missing-assertion) a total table; opStr asserts the result
fn opStrRaw(op: OpKind) []const u8 {
    return switch (op) {
        .neg, .sub => "-",
        .not => "!",
        .add => "+",
        .mul => "*",
        .div => "/",
        .rem => "%",
        .pow => "^",
        .eq => "==",
        .ne => "!=",
        .lt => "<",
        .le => "<=",
        .gt => ">",
        .ge => ">=",
        .and_, .end_and => "&&",
        .or_, .end_or => "||",
        .cond, .else_, .end_cond => "?:",
        .const_, .input, .signal, .axis, .call, .plugin => "operand",
    };
}

/// X003: `what` (a condition or logical operator) got a non-bool.
pub fn notBool(what: []const u8, v: Scalar, d: *Diag) Error {
    assert(v != .bool);
    return d.fail(.X003, .{}, "`{s}` needs bool, got {s}", .{ what, typeName(v) });
}

fn typeErr(what: []const u8, a: Scalar, b: Scalar, d: *Diag) Error {
    assert(what.len > 0);
    return d.fail(.X003, .{}, "`{s}` cannot take {s} and {s}", .{ what, typeName(a), typeName(b) });
}

fn real(v: Scalar) f64 {
    const x: f64 = switch (v) {
        .int => |i| @floatFromInt(i),
        .num => |n| n,
        else => unreachable, // callers pass numbers
    };
    assert(!std.math.isNan(x));
    return x;
}

fn complex(v: Scalar) Cnum {
    if (v == .cnum) return .{ .re = v.cnum[0], .im = v.cnum[1] };
    return .{ .re = real(v), .im = 0.0 };
}

fn intBinary(op: OpKind, x: i64, y: i64, d: *Diag) Error!Scalar {
    const r: ?i64 = switch (op) {
        .add => std.math.add(i64, x, y) catch null,
        .sub => std.math.sub(i64, x, y) catch null,
        .mul => std.math.mul(i64, x, y) catch null,
        .rem => if (y == 0 or (x == std.math.minInt(i64) and y == -1)) null else @rem(x, y),
        .div, .pow => null,
        else => return .{ .bool = cmp(op, std.math.order(x, y)) },
    };
    if (op == .rem and y == 0) assert(r == null);
    if (r) |v| {
        // `/` and `^` always leave the integers.
        assert(op != .div);
        assert(op != .pow);
        return .{ .int = v };
    }
    return numBinary(op, @floatFromInt(x), @floatFromInt(y), d);
}

fn numBinary(op: OpKind, x: f64, y: f64, d: *Diag) Error!Scalar {
    assert(!std.math.isNan(x));
    assert(!std.math.isNan(y));
    const r = switch (op) {
        .add => x + y,
        .sub => x - y,
        .mul => x * y,
        .div => x / y,
        .rem => @rem(x, y),
        .pow => libm.pow(x, y),
        else => return .{ .bool = cmp(op, std.math.order(x, y)) },
    };
    return finite(r, opStr(op), d);
}

fn cnumBinary(op: OpKind, a: Scalar, b: Scalar, d: *Diag) Error!Scalar {
    const x = complex(a);
    const y = complex(b);
    const r = switch (op) {
        .add => x.add(y),
        .sub => x.sub(y),
        .mul => x.mul(y),
        .div => x.div(y),
        .pow => dmath.cpow(x, y),
        else => return typeErr(opStr(op), a, b, d),
    };
    return complexFinite(r, opStr(op), d);
}

fn strBinary(op: OpKind, a: Scalar.Str, b: Scalar.Str, s: *Scratch, d: *Diag) Error!Scalar {
    assert(a.start + a.len <= s.strings.items.len);
    assert(b.start + b.len <= s.strings.items.len);
    switch (op) {
        .add => {
            const n = a.len + b.len;
            try eval.checkStrLen(s.strings.items.len, n, d);
            const start = s.strings.items.len;
            try s.strings.ensureUnusedCapacity(s.gpa, n);
            s.strings.appendSliceAssumeCapacity(s.strings.items[a.start..][0..a.len]);
            s.strings.appendSliceAssumeCapacity(s.strings.items[b.start..][0..b.len]);
            return .{ .str = .{ .start = @intCast(start), .len = n } };
        },
        .sub, .mul, .div, .rem, .pow => return typeErr(opStr(op), .{ .str = a }, .{ .str = b }, d),
        else => return .{ .bool = cmp(op, std.mem.order(u8, s.str(a), s.str(b))) },
    }
}

fn cmp(op: OpKind, ord: std.math.Order) bool {
    assert(isComparison(op));
    return switch (op) {
        .eq => ord == .eq,
        .ne => ord != .eq,
        .lt => ord == .lt,
        .le => ord != .gt,
        .gt => ord == .gt,
        else => ord != .lt,
    };
}

/// `num(v)` of a builtin argument: int → f64, num; else X003 naming the builtin.
fn num(name: []const u8, v: Scalar, d: *Diag) Error!f64 {
    assert(name.len > 0);
    return switch (v) {
        .int => |x| @floatFromInt(x),
        .num => |x| x,
        else => d.fail(.X003, .{}, "`{s}` needs a number, got {s}", .{ name, typeName(v) }),
    };
}

fn bad(name: []const u8, v: Scalar, d: *Diag) Error {
    assert(name.len > 0);
    return d.fail(.X003, .{}, "`{s}` cannot take {s}", .{ name, typeName(v) });
}

/// Scalar builtins. Calculator-only builtins with scalar arguments are X003. Asserts `args` is
/// non-empty and `b` is not `if v i x op` (dedicated ops).
pub fn call(b: Builtin, args: []const Scalar, s: *Scratch, d: *Diag) Error!Scalar {
    assert(args.len > 0);
    const name = b.name();
    const a0 = args[0];
    const r: Scalar = switch (b) {
        .abs => switch (a0) {
            .int => |x| if (x == std.math.minInt(i64)) .{ .num = @abs(@as(
                f64,
                @floatFromInt(x),
            )) } else .{ .int = @intCast(@abs(x)) },
            .cnum => |z| try finite(libm.hypot(z[0], z[1]), name, d),
            else => .{ .num = @abs(try num(name, a0, d)) },
        },
        .sqrt, .exp, .ln, .log10, .sin, .cos, .tan => try elementary(b, a0, d),
        .asin, .acos, .atan, .sinh, .cosh, .tanh => try elementary(b, a0, d),
        .atan2 => try finite(libm.atan2(try num(name, a0, d), try num(name, args[1], d)), name, d),
        .floor, .ceil, .round => if (a0 == .int) a0 else blk: {
            const x = try num(name, a0, d);
            break :blk .{ .num = switch (b) {
                .floor => @floor(x),
                .ceil => @ceil(x),
                else => @round(x),
            } };
        },
        .int => try toInt(a0, d),
        .min, .max => try minMax(b == .max, args, d),
        .steps => try steps(args, d),
        .clamp => try clamp(args, d),
        .sign => switch (a0) {
            .int => |x| .{ .int = std.math.sign(x) },
            else => blk: {
                const x = try num(name, a0, d);
                break :blk .{ .num = if (x > 0.0) 1.0 else if (x < 0.0) -1.0 else 0.0 };
            },
        },
        .pow => try binary(.pow, a0, args[1], s, d),
        .snap => blk: {
            const x = try num(name, a0, d);
            const g = try num(name, args[1], d);
            break :blk try finite(@round(x / g) * g, name, d);
        },
        .eng => try eng(args, s, d),
        .str => try strOf(a0, s, d),
        .num => switch (a0) {
            .str => |r| .{ .num = try num_text.parseNumDiag(s.str(r), d) },
            else => .{ .num = try num(name, a0, d) },
        },
        .len => switch (a0) {
            .str => |r| .{ .int = @intCast(codepoints(s.str(r))) },
            else => return bad(name, a0, d),
        },
        .re, .im, .mag, .ph, .db, .conj => try parts(b, a0, d),
        .cplx => .{ .cnum = .{ try num(name, a0, d), try num(name, args[1], d) } },
        .spectre_source => switch (a0) {
            .str => |r| try spectreSource(r, s, d),
            else => return bad(name, a0, d),
        },
        .@"if", .v, .i, .x, .op => unreachable, // dedicated ops
        else => {
            assert(b.calcOnly());
            return d.fail(.X003, .{}, "`{s}` needs a column argument", .{name});
        },
    };
    assert(r != .num or std.math.isFinite(r.num));
    return r;
}

fn elementary(b: Builtin, a0: Scalar, d: *Diag) Error!Scalar {
    assert(b.elementary());
    const name = b.name();
    return switch (a0) {
        .cnum => |z| complexFinite(dmath.complex(b, .{ .re = z[0], .im = z[1] }), name, d),
        else => finite(dmath.real(b, try num(name, a0, d)), name, d),
    };
}

/// Unicode scalar values in `t` (Rust `chars().count()`); string values are valid UTF-8.
fn codepoints(t: []const u8) usize {
    // tidy: allow(swallowed-error) valid UTF-8
    const n = std.unicode.utf8CountCodepoints(t) catch unreachable;
    assert(n <= t.len);
    return n;
}

fn toInt(a0: Scalar, d: *Diag) Error!Scalar {
    if (a0 == .int) return a0;
    const t = @trunc(try num("int", a0, d));
    if (t >= -9_223_372_036_854_775_808.0 and t < 9_223_372_036_854_775_808.0) {
        return .{ .int = @intFromFloat(t) };
    }
    return d.fail(.X010, .{}, "`int` result outside the int range", .{});
}

fn minMax(is_max: bool, args: []const Scalar, d: *Diag) Error!Scalar {
    assert(args.len >= 2);
    const name = if (is_max) "max" else "min";
    const all_int = for (args) |v| {
        if (v != .int) break false;
    } else true;
    if (all_int) {
        var m = args[0].int;
        for (args[1..]) |v| m = if (is_max) @max(m, v.int) else @min(m, v.int);
        return .{ .int = m };
    }
    var m = try num(name, args[0], d);
    for (args[1..]) |v| {
        const x = try num(name, v, d);
        m = if (is_max) @max(m, x) else @min(m, x);
    }
    assert(!std.math.isNan(m));
    return .{ .num = m };
}

fn clamp(args: []const Scalar, d: *Diag) Error!Scalar {
    assert(args.len == 3);
    if (args[0] == .int and args[1] == .int and args[2] == .int) {
        const r = @min(@max(args[0].int, args[1].int), args[2].int);
        assert(r <= args[2].int);
        return .{ .int = r };
    }
    const x = try num("clamp", args[0], d);
    const lo = try num("clamp", args[1], d);
    const hi = try num("clamp", args[2], d);
    return .{ .num = @min(@max(x, lo), hi) };
}

fn eng(args: []const Scalar, s: *Scratch, d: *Diag) Error!Scalar {
    assert(args.len >= 1);
    assert(args.len <= 2);
    const x = try num("eng", args[0], d);
    var digits: u32 = 3;
    if (args.len > 1) {
        const a = args[1];
        if (a != .int or a.int < 1 or a.int > 17) {
            return d.fail(.X003, .{}, "`eng` digits must be an int in 1..=17", .{});
        }
        digits = @intCast(a.int);
        assert(digits >= 1);
        assert(digits <= 17);
    }
    var b: [num_text.eng_text_max]u8 = undefined;
    return eval.pushStr(s, num_text.formatEng(&b, x, digits, &num_text.spice_suffixes), d);
}

fn strOf(a0: Scalar, s: *Scratch, d: *Diag) Error!Scalar {
    var b: [num_text.num_text_max]u8 = undefined;
    return switch (a0) {
        .str => a0,
        .int => |x| eval.pushStr(s, num_text.formatInt(&b, x), d),
        .num => |x| eval.pushStr(s, num_text.formatNum(&b, x), d),
        .bool => |v| eval.pushStr(s, if (v) "true" else "false", d),
        .cnum => d.fail(.X003, .{}, "`str` of cnum: use re/im/mag/ph", .{}),
    };
}

fn parts(b: Builtin, a0: Scalar, d: *Diag) Error!Scalar {
    // tidy: allow(compound-assertion) one membership check
    assert(b == .re or b == .im or b == .mag or b == .ph or b == .db or b == .conj);
    const name = b.name();
    const z: Cnum = if (a0 == .cnum) .{ .re = a0.cnum[0], .im = a0.cnum[1] } else .{
        .re = try num(name, a0, d),
        .im = 0.0,
    };
    return switch (b) {
        .re => .{ .num = z.re },
        .im => .{ .num = z.im },
        .mag => finite(dmath.norm(z), name, d),
        .ph => if (z.re == 0.0 and z.im == 0.0) .{ .num = 0.0 } else .{ .num = libm.atan2(
            z.im,
            z.re,
        ) * dmath.rad_to_deg },
        .db => finite(20.0 * libm.log10(dmath.norm(z)), name, d),
        .conj => if (a0 == .cnum) .{ .cnum = .{ z.re, -z.im } } else a0,
        else => unreachable, // the six part builtins only
    };
}

fn spectreSource(r: Scalar.Str, s: *Scratch, d: *Diag) Error!Scalar {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(s.gpa);
    try spectre.source(s.gpa, s.str(r), &out, d);
    return eval.pushStr(s, out.items, d);
}

fn near(a: f64, b: f64) bool {
    return @abs(a - b) <= 1e-9 * @max(@abs(a), @abs(b));
}

/// `steps(x, b0, y0, b1, y1, …, bn)`: yk for bk ≤ x < bk+1 and bn itself (breakpoints match
/// within 1e-9 relative), X010 outside [b0, bn].
fn steps(args: []const Scalar, d: *Diag) Error!Scalar {
    assert(args.len >= 4);
    if (args.len % 2 != 0) {
        return d.fail(
            .X008,
            .{},
            "`steps` takes x, then breakpoint/value pairs, then the last breakpoint",
            .{},
        );
    }
    const x = try num("steps", args[0], d);
    const nb = args.len / 2;
    assert(nb >= 2); // at least two breakpoints
    var i: usize = 1;
    while (i < args.len) : (i += 2) _ = try num("steps", args[i], d);
    const bound = struct {
        fn at(a: []const Scalar, k: usize) f64 {
            return real(a[1 + 2 * k]);
        }
    }.at;
    for (0..nb - 1) |k| {
        if (bound(args, k) >= bound(args, k + 1)) return d.fail(
            .X003,
            .{},
            "`steps` breakpoints must increase",
            .{},
        );
    }
    const last = bound(args, nb - 1);
    const found: ?usize = if (near(x, last)) nb - 2 else for (0..nb - 1) |k| {
        const lo = bound(args, k);
        const hi = bound(args, k + 1);
        if ((x > lo or near(x, lo)) and x < hi and !near(x, hi)) break k;
    } else null;
    const k = found orelse {
        var b0: [text.float.display_max]u8 = undefined;
        var b1: [text.float.display_max]u8 = undefined;
        var b2: [text.float.display_max]u8 = undefined;
        return d.fail(.X010, .{}, "`steps`: {s} is outside the measured range {s}..{s}", .{
            text.float.formatDisplay(&b0, x),
            text.float.formatDisplay(&b1, bound(args, 0)),
            text.float.formatDisplay(&b2, last),
        });
    };
    assert(k + 1 < nb);
    const y = args[2 + 2 * k];
    if (isNumeric(y)) return y;
    return bad("steps", y, d);
}

test "kernel basics" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var d: Diag = .init(arena.allocator());
    var s: Scratch = .init(std.testing.allocator);
    defer s.deinit();
    const v = try binary(.add, .{ .int = std.math.maxInt(i64) }, .{ .int = 1 }, &s, &d);
    try std.testing.expectEqual(@as(f64, 9223372036854775808.0), v.num);
    try std.testing.expectError(error.Expr, binary(.div, .{ .int = 1 }, .{ .int = 0 }, &s, &d));
    try std.testing.expectEqualStrings("`/` produced infinity", d.msg);
}
