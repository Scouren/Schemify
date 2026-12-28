//! The compiled form: a `Program` is stack bytecode plus the slot tables a caller binds before
//! evaluating (identifiers, signals, plugin functions). Built by `compile`, run by `eval` and
//! `calc`, never changed after; shareable across threads. The caller owns it (`deinit` with the
//! allocator that compiled it).

const std = @import("std");
const assert = std.debug.assert;
const expr = @import("expr.zig");
const eval_mod = @import("eval.zig");
const calc = @import("calc.zig");
const compile_mod = @import("compile.zig");

const Span = expr.Span;
const Value = expr.Value;

/// Bytecode operation. Lazy operators are bracketed jumps: `cond … else_ … end_cond`,
/// `and_ … end_and`, `or_ … end_or`.
pub const OpKind = enum(u8) {
    /// Pushes `consts[arg]`.
    const_,
    /// Pushes `inputs[arg]`.
    input,
    /// Pushes signal slot `arg` (calculator only).
    signal,
    /// Pushes the sweep axis `x()` (calculator only).
    axis,
    neg,
    not,
    add,
    sub,
    mul,
    div,
    rem,
    pow,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    /// Pops a bool; false jumps to `arg` (the else arm).
    cond,
    /// End of the then arm; jumps to `arg` (the matching `end_cond`).
    else_,
    end_cond,
    /// Pops a bool; false pushes false and jumps to `arg` (past `end_and`).
    and_,
    end_and,
    /// Pops a bool; true pushes true and jumps to `arg` (past `end_or`).
    or_,
    end_or,
    /// `sub` = builtin id, `arg` = argc.
    call,
    /// `sub` = argc, `arg` = plugin slot.
    plugin,
};

/// One instruction: kind and operands read together by the evaluator.
pub const Op = struct {
    arg: u32,
    kind: OpKind,
    sub: u8 = 0,
};

/// A byte range of `Program.pool`.
pub const Name = struct { start: u32, len: u32 };

/// One signal slot.
pub const Signal = struct { name: Name, kind: expr.SignalKind };

/// One plugin slot `namespace.function`.
pub const PluginFn = struct { namespace: Name, function: Name };

/// The ops `[start, end)` of one root.
pub const CodeRange = struct { start: u32, end: u32 };

/// An `op` signal name `inst[param]` split.
pub const OpParts = struct { instance: []const u8, parameter: []const u8 };

/// One plugin function of a program (`format` prints `namespace.function`).
pub const PluginFunction = struct {
    namespace: []const u8,
    function: []const u8,

    /// `namespace.function`.
    pub fn format(f: PluginFunction, w: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(f.namespace.len > 0);
        assert(f.function.len > 0);
        try w.print("{s}.{s}", .{ f.namespace, f.function });
    }
};

comptime {
    assert(@sizeOf(Op) == 8);
}

/// Splits `inst[param]` at the last `[` (`x[3]/m2[gm]` → `x[3]/m2`, `gm`). Asserts the shape:
/// the compiler only makes such names.
pub fn opParts(n: []const u8) OpParts {
    const open = std.mem.lastIndexOfScalar(u8, n, '[') orelse unreachable; // an op name
    assert(n[n.len - 1] == ']');
    const parts: OpParts = .{ .instance = n[0..open], .parameter = n[open + 1 .. n.len - 1] };
    assert(parts.instance.len > 0);
    assert(parts.parameter.len > 0);
    return parts;
}

/// A compiled expression (one root) or a template's holes (one root per hole).
pub const Program = struct {
    ops: []Op,
    /// Parallel to `ops`; read only on errors.
    spans: []Span,
    /// Literals and folded constants; `str` ranges index `pool`.
    consts: []eval_mod.Scalar,
    /// Names and string constants, back to back.
    pool: []u8,
    idents: []Name,
    /// Parallel to `idents`: first occurrence.
    ident_spans: []Span,
    signals: []Signal,
    /// Parallel to `signals`: the call that first names each.
    signal_spans: []Span,
    plugins: []PluginFn,
    roots: []CodeRange,
    mode: expr.Mode,

    /// Compiles one expression. Errors: X001 X002 X003 X004 X006 X008 X009 X010 (constant
    /// subexpressions that always run fail here). Asserts `src` is valid UTF-8 < 4 GiB.
    pub fn compile(
        gpa: std.mem.Allocator,
        src: []const u8,
        mode: expr.Mode,
        d: *expr.Diag,
    ) expr.Error!Program {
        assert(src.len <= std.math.maxInt(u32));
        assert(std.unicode.utf8ValidateSlice(src));
        var c = compile_mod.Compiler.init(gpa, mode);
        defer c.deinit();
        try c.addRoot(src, 0, src.len, d);
        const p = try c.finish();
        assert(p.roots.len == 1);
        return p;
    }

    /// Frees every table.
    pub fn deinit(p: *Program, gpa: std.mem.Allocator) void {
        assert(p.ops.len == p.spans.len);
        gpa.free(p.ops);
        gpa.free(p.spans);
        gpa.free(p.consts);
        gpa.free(p.pool);
        gpa.free(p.idents);
        gpa.free(p.ident_spans);
        gpa.free(p.signals);
        gpa.free(p.signal_spans);
        gpa.free(p.plugins);
        assert(p.idents.len == p.ident_spans.len);
        assert(p.signals.len == p.signal_spans.len);
        gpa.free(p.roots);
        p.* = undefined;
    }

    /// The pool text `n` names.
    pub fn name(p: *const Program, n: Name) []const u8 {
        assert(n.start + n.len <= p.pool.len);
        return p.pool[n.start..][0..n.len];
    }

    /// Identifier count: the length `eval` expects its inputs to have.
    pub fn identCount(p: *const Program) usize {
        assert(p.idents.len == p.ident_spans.len);
        return p.idents.len;
    }

    /// Identifier `k` in input-slot order (`phys.*` excluded, `a.b` verbatim).
    pub fn identName(p: *const Program, k: usize) []const u8 {
        assert(k < p.idents.len);
        return p.name(p.idents[k]);
    }

    /// Signal count: the length `Plot.signals` must have. Zero in scalar mode.
    pub fn signalCount(p: *const Program) usize {
        assert(p.mode == .calc or p.signals.len == 0);
        return p.signals.len;
    }

    /// Signal `k`: kind and name (`op` names are `inst[param]`).
    pub fn signal(p: *const Program, k: usize) struct { kind: expr.SignalKind, name: []const u8 } {
        assert(k < p.signals.len);
        return .{ .kind = p.signals[k].kind, .name = p.name(p.signals[k].name) };
    }

    /// The span of the call that first names signal `k`.
    pub fn signalSpan(p: *const Program, k: usize) Span {
        assert(k < p.signal_spans.len);
        return p.signal_spans[k];
    }

    /// Plugin slot count; nonzero means the value depends on plugins.
    pub fn pluginCount(p: *const Program) usize {
        assert(p.plugins.len <= std.math.maxInt(u32));
        return p.plugins.len;
    }

    /// Plugin slot `k`: the slot number a plugin call receives.
    pub fn pluginFn(p: *const Program, k: usize) PluginFunction {
        assert(k < p.plugins.len);
        return .{
            .namespace = p.name(p.plugins[k].namespace),
            .function = p.name(p.plugins[k].function),
        };
    }

    /// Resolves every identifier through `ctx.lookup(name) ?Value` into `out`
    /// (`out.len == identCount()`). X004 names the first miss, spanned at its first
    /// occurrence; `out` then holds the inputs before it.
    pub fn bind(p: *const Program, out: []Value, ctx: anytype, d: *expr.Diag) expr.Error!void {
        assert(out.len == p.idents.len);
        for (out, 0..) |*o, i| {
            const n = p.identName(i);
            o.* = ctx.lookup(n) orelse return d.fail(
                .X004,
                p.ident_spans[i],
                "unknown identifier `{s}`",
                .{n},
            );
        }
        assert(out.len == p.identCount());
    }

    /// Scalar evaluation (see `eval.eval`).
    pub const eval = eval_mod.eval;
    /// Scalar evaluation with plugin functions (see `eval.evalWith`).
    pub const evalWith = eval_mod.evalWith;
    /// Calculator evaluation over a plot (see `calc.evalCalc`).
    pub const evalCalc = calc.evalCalc;
    /// Calculator evaluation without plugins.
    pub const evalCalcPlain = calc.evalCalcPlain;
};

test "opParts splits at the last bracket" {
    const parts = opParts("x[3]/m2[gm]");
    try std.testing.expectEqualStrings("x[3]/m2", parts.instance);
    try std.testing.expectEqualStrings("gm", parts.parameter);
}
