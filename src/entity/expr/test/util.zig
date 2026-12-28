//! Test helpers: compile + bind + evaluate a closed or bound
//! scalar expression with everything in one arena, and owned results for asserts.

const std = @import("std");
const expr = @import("../expr.zig");

const Value = expr.Value;

/// A name → value binding.
pub const Var = struct { []const u8, Value };

/// `bind` lookup over a slice of `Var`s.
pub const Vars = struct {
    vars: []const Var,

    /// The value bound to `n`, if any.
    pub fn lookup(v: Vars, n: []const u8) ?Value {
        for (v.vars) |p| if (std.mem.eql(u8, p[0], n)) return p[1];
        return null;
    }
};

/// One test's memory: an arena for programs and messages, a diagnostic, a scratch.
pub const Ctx = struct {
    arena: std.heap.ArenaAllocator,
    d: expr.Diag,
    s: expr.Scratch,

    /// Allocates a context (heap, so `d.arena` stays valid).
    pub fn init() !*Ctx {
        const c = try std.testing.allocator.create(Ctx);
        c.arena = .init(std.testing.allocator);
        c.d = .init(c.arena.allocator());
        c.s = .init(std.testing.allocator);
        return c;
    }

    /// Frees everything.
    pub fn deinit(c: *Ctx) void {
        c.s.deinit();
        c.arena.deinit();
        std.testing.allocator.destroy(c);
    }

    /// The arena.
    pub fn a(c: *Ctx) std.mem.Allocator {
        return c.arena.allocator();
    }

    /// Compiles `src` in `mode`.
    pub fn compile(c: *Ctx, src: []const u8, mode: expr.Mode) !expr.Program {
        return expr.Program.compile(c.a(), src, mode, &c.d);
    }

    /// Compiles and evaluates a closed scalar expression; the value is copied out.
    pub fn eval(c: *Ctx, src: []const u8) !Value {
        return c.evalWith(src, &.{});
    }

    /// Compiles, binds `vars` and evaluates; a string result is copied into the arena.
    pub fn evalWith(c: *Ctx, src: []const u8, vars: []const Var) !Value {
        const p = try c.compile(src, .scalar);
        const inputs = try c.a().alloc(Value, p.identCount());
        try p.bind(inputs, Vars{ .vars = vars }, &c.d);
        return c.own(try p.eval(inputs, &c.s, &c.d));
    }

    /// `v` with its string copied into the arena.
    pub fn own(c: *Ctx, v: Value) !Value {
        if (v == .str) return .{ .str = try c.a().dupe(u8, v.str) };
        return v;
    }

    /// The code of the failure of `src` (compile or evaluation); fails if it evaluates.
    pub fn code(c: *Ctx, src: []const u8) !expr.Code {
        if (c.eval(src)) |v| {
            std.debug.print("`{s}` evaluated to {any}, expected an error\n", .{ src, v });
            return error.TestUnexpectedResult;
        } else |e| {
            if (e != error.Expr) return e;
            return c.d.code;
        }
    }

    /// The compile error of `src` in `mode`; fails if it compiles.
    pub fn compileErr(c: *Ctx, src: []const u8, mode: expr.Mode) !expr.Code {
        if (c.compile(src, mode)) |_| {
            std.debug.print("`{s}` compiled, expected an error\n", .{src});
            return error.TestUnexpectedResult;
        } else |e| {
            if (e != error.Expr) return e;
            return c.d.code;
        }
    }

    /// The span of the last failure.
    pub fn span(c: *const Ctx) [2]u32 {
        return .{ c.d.span.start, c.d.span.end };
    }
};

/// Asserts `got` equals `want` (bitwise for numbers).
pub fn expectValue(want: Value, got: Value) !void {
    if (want.eql(got)) return;
    std.debug.print("want {any}, got {any}\n", .{ want, got });
    return error.TestExpectedEqual;
}

/// An int value.
pub fn int(x: i64) Value {
    return .{ .int = x };
}

/// A num value.
pub fn num(x: f64) Value {
    return .{ .num = x };
}

/// A bool value.
pub fn boolean(x: bool) Value {
    return .{ .bool = x };
}

/// A cnum value.
pub fn cnum(re: f64, im: f64) Value {
    return .{ .cnum = .{ .re = re, .im = im } };
}

/// A str value.
pub fn str(s: []const u8) Value {
    return .{ .str = s };
}
