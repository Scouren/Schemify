//! Number and value texts the run's messages show (Rust `Display` of f64, `Debug` of expr's
//! `Value`, canonical number text), and the expression helpers the run's readers share:
//! compile, evaluate a scalar, parse a count. Owns nothing; allocates in the caller's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const expr = @import("../expr/expr.zig");
const text = @import("../text/text.zig");
const limits = @import("limits.zig");

const Program = expr.Program;

/// Rust `{}` of `x` in `a`.
pub fn display(a: Allocator, x: f64) Allocator.Error![]const u8 {
    assert(!std.math.isNan(x));
    var buf: [text.float.display_max]u8 = undefined;
    const s = text.float.formatDisplay(&buf, x);
    assert(s.len > 0);
    return a.dupe(u8, s);
}

/// Canonical number text of `x` in `a`.
pub fn numText(a: Allocator, x: f64) Allocator.Error![]const u8 {
    assert(std.math.isFinite(x));
    var buf: [expr.num_text.num_text_max]u8 = undefined;
    const s = expr.num_text.formatNum(&buf, x);
    assert(s.len > 0);
    return a.dupe(u8, s);
}

/// Rust `{:?}` of a non-numeric `Value` (`Bool(true)`, `Str("x")`, `Cnum { re: 1.0, im:
/// 2.0 }`).
pub fn valueDebug(a: Allocator, v: expr.Value) Allocator.Error![]const u8 {
    assert(v != .num or !std.math.isNan(v.num));
    const out = switch (v) {
        .bool => |b| try std.fmt.allocPrint(a, "Bool({})", .{b}),
        .str => |s| try std.fmt.allocPrint(a, "Str({f})", .{text.unicode.DebugStr{ .s = s }}),
        .int => |i| try std.fmt.allocPrint(a, "Int({d})", .{i}),
        .num => |x| try std.fmt.allocPrint(a, "Num({s})", .{try debugF64(a, x)}),
        .cnum => |z| try std.fmt.allocPrint(a, "Cnum {{ re: {s}, im: {s} }}", .{
            try debugF64(a, z.re),
            try debugF64(a, z.im),
        }),
    };
    assert(out.len > 0);
    return out;
}

/// Rust `{:?}` of f64: Display plus `.0` when integral.
fn debugF64(a: Allocator, x: f64) Allocator.Error![]const u8 {
    assert(!std.math.isNan(x));
    const s = try display(a, x);
    assert(s.len > 0);
    if (std.mem.indexOfAny(u8, s, ".eNi") != null) return s;
    return std.fmt.allocPrint(a, "{s}.0", .{s});
}

/// A value or the reason it is refused (arena text).
pub fn Res(comptime T: type) type {
    return union(enum) { ok: T, err: []const u8 };
}

/// Compiles `src`, or the expr error text (`X001 at 0..1: …`).
pub fn compile(a: Allocator, src: []const u8, mode: expr.Mode) Allocator.Error!Res(Program) {
    assert(src.len < std.math.maxInt(u32));
    var d = expr.Diag.init(a);
    const p = Program.compile(a, src, mode, &d) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Expr => return .{ .err = try std.fmt.allocPrint(a, "{f}", .{d}) },
    };
    assert(p.mode == mode);
    return .{ .ok = p };
}

/// A `Program.bind` context that knows no identifier.
const NoNames = struct {
    /// Always null.
    pub fn lookup(_: NoNames, name: []const u8) ?expr.Value {
        assert(name.len > 0);
        assert(name.len < std.math.maxInt(u32));
        return null;
    }
};

/// Evaluates a constant scalar expression (`1k`, `2*pi*1meg`) to a finite number.
pub fn constValue(a: Allocator, src: []const u8) Allocator.Error!Res(f64) {
    assert(std.unicode.utf8ValidateSlice(src));
    assert(src.len < std.math.maxInt(u32));
    const prog = switch (try compile(a, src, .scalar)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    return evalScalar(a, &prog, NoNames{}, src);
}

/// Binds `prog` through `ctx` and evaluates it to a number (`Int` widened), or the error
/// text: expr's, or `` `{src}` is not a number ({v:?}) `` (`src` null: `is not a number: …`).
pub fn evalScalar(a: Allocator, prog: *const Program, ctx: anytype, src: ?[]const u8) !Res(f64) {
    assert(prog.mode == .scalar);
    var d = expr.Diag.init(a);
    const inputs = try a.alloc(expr.Value, prog.identCount());
    var s = expr.Scratch.init(a);
    defer s.deinit();
    const v = blk: {
        prog.bind(inputs, ctx, &d) catch |e| break :blk e;
        break :blk prog.eval(inputs, &s, &d);
    } catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Expr => return .{ .err = try std.fmt.allocPrint(a, "{f}", .{d}) },
    };
    const x: f64 = switch (v) {
        .num => |x| x,
        .int => |i| @floatFromInt(i),
        else => {
            const dbg = try valueDebug(a, v);
            return .{ .err = if (src) |t|
                try std.fmt.allocPrint(a, "`{s}` is not a number ({s})", .{ t, dbg })
            else
                try std.fmt.allocPrint(a, "is not a number: {s}", .{dbg}) };
        },
    };
    assert(std.math.isFinite(x));
    return .{ .ok = x };
}

/// Parses a count `1..=max` with Rust's `u32::from_str` (no exponent).
pub fn parseCount(a: Allocator, t: []const u8, max: u32) Allocator.Error!Res(u32) {
    assert(max >= 1);
    comptime assert(limits.SWEEP_POINTS_MAX <= limits.JOBS_MAX);
    comptime assert(limits.SAMPLES_MAX <= limits.JOBS_MAX);
    comptime assert(limits.BUDGET_MAX <= limits.JOBS_MAX);
    const n = text.int.parse(u32, t, 10) catch 0;
    if (n < 1 or n > max)
        return .{ .err = try std.fmt.allocPrint(
            a,
            "`{s}` is not a count in 1..={d}",
            .{ t, max },
        ) };
    assert(n >= 1);
    assert(n <= max);
    return .{ .ok = n };
}
