//! The one expression language: source text → a compiled `Program` → a `Value`, a column, or
//! rendered template text. Pure and total; owns no tables. Every expected failure is `error.Expr`
//! with the code, span and message in the caller's `Diag`; allocation failure is
//! `error.OutOfMemory`; programmer errors are asserts. Transcendentals go through `libm` only, so
//! results are bit-identical on every target.

const std = @import("std");
const assert = std.debug.assert;

/// Deterministic transcendentals, Rust `libm 0.2.16` ported line for line.
pub const libm = @import("libm.zig");
/// Complex numbers and the complex elementary functions.
pub const dmath = @import("dmath.zig");
/// Canonical number text, `eng()`, `num()`.
pub const num_text = @import("num_text.zig");
const program = @import("program.zig");
const eval = @import("eval.zig");
const template = @import("template.zig");
const graph = @import("graph.zig");
const calc = @import("calc.zig");
const minmax_mod = @import("minmax.zig");
/// The discrete Fourier transform.
pub const fft = @import("fft.zig");

/// A compiled expression or template's holes.
pub const Program = program.Program;
/// Splits an `op` signal name `inst[param]`.
pub const opParts = program.opParts;
/// An `op` signal name split by `opParts`.
pub const OpParts = program.OpParts;
/// One plugin function slot.
pub const PluginFunction = program.PluginFunction;
/// Reusable evaluation memory.
pub const Scratch = eval.Scratch;
/// A parsed template.
pub const Template = template.Template;
/// One template piece.
pub const Segment = template.Segment;
/// A template render's output list and its allocator.
pub const TemplateOut = template.Out;
/// A result set seen by a calculator expression.
pub const Plot = calc.Plot;
/// One borrowed signal column.
pub const Column = calc.Column;
/// One sweep step `[start, end)`.
pub const Step = calc.Step;
/// The result of a calculator evaluation.
pub const CalcResult = calc.CalcResult;
/// What a column's elements are.
pub const ColumnKind = calc.ColumnKind;
/// An evaluated column.
pub const ColumnOut = calc.ColumnOut;
/// A derived axis.
pub const AxisOutput = calc.AxisOutput;
/// A dependency table in CSR form.
pub const Deps = graph.Deps;
/// Dependency-graph algorithms.
pub const topoOrder = graph.topoOrder;
/// All components and covering cycles in one pass.
pub const topoOrderAll = graph.topoOrderAll;
/// Reverses a dependency table.
pub const reverse = graph.reverse;
/// The cycles `topoOrderAll` reports.
pub const Cycles = graph.Cycles;
/// The X005 diagnostic of a cycle.
pub const cycleDiag = graph.cycleDiag;
/// Least and greatest sample.
pub const MinMax = minmax_mod.MinMax;
/// NaN-skipping min/max, 8 lanes.
pub const minmax = minmax_mod.minmax;
/// The scalar oracle of `minmax`.
pub const minmaxScalar = minmax_mod.minmaxScalar;
/// Column reductions the measurements are made of.
pub const waveform = @import("waveform.zig");
/// The physical unit of a measurement and how one is worked out.
pub const unit = @import("unit.zig");
/// A complex number.
pub const Cnum = dmath.Cnum;

/// Evaluation mode an expression is compiled for.
pub const Mode = enum(u8) { scalar, calc };

/// Kind of a result signal: `v(net)`, `i(dev)`, `op(inst, param)`.
pub const SignalKind = enum(u8) { v, i, op };

/// A scalar value: what identifiers are bound to and what scalar evaluation returns. `str`
/// borrows (inputs from the caller, results from the `Scratch` until its next evaluation).
/// NaN and infinities are never valid values (X010).
pub const Value = union(enum) {
    int: i64,
    num: f64,
    bool: bool,
    cnum: Cnum,
    str: []const u8,

    /// Bitwise equality (`num` and `cnum` compare by bits; `str` by bytes).
    pub fn eql(a: Value, b: Value) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .int => |x| x == b.int,
            .num => |x| @as(u64, @bitCast(x)) == @as(u64, @bitCast(b.num)),
            .bool => |x| x == b.bool,
            .cnum => |z| std.meta.eql(z, b.cnum),
            .str => |s| std.mem.eql(u8, s, b.str),
        };
    }
};

/// Expression error codes. Only X007 is a warning.
pub const Code = enum(u8) {
    X001 = 1,
    X002,
    X003,
    X004,
    X005,
    X006,
    X007,
    X008,
    X009,
    X010,
    X011,

    /// The code as written in reports (`"X004"`).
    pub fn asStr(c: Code) []const u8 {
        return @tagName(c);
    }

    /// True for codes that are reported but do not block (X007).
    pub fn isWarning(c: Code) bool {
        return c == .X007;
    }
};

/// Byte range `[start, end)` of the compiled source (a template: the whole template text);
/// 0..0 when the error has no source position.
pub const Span = struct {
    start: u32 = 0,
    end: u32 = 0,

    /// The span `[start, end)`; asserts order and the 4 GiB source bound.
    pub fn init(start: usize, end: usize) Span {
        assert(start <= end);
        assert(end <= std.math.maxInt(u32));
        return .{ .start = @intCast(start), .end = @intCast(end) };
    }

    /// The smallest span covering both.
    pub fn join(a: Span, b: Span) Span {
        assert(a.start <= a.end);
        assert(b.start <= b.end);
        return .{ .start = @min(a.start, b.start), .end = @max(a.end, b.end) };
    }

    /// True for 0..0, "no source position".
    pub fn isEmpty(s: Span) bool {
        return s.start == 0 and s.end == 0;
    }
};

/// Every expected expr failure: `Expr` (details in the `Diag`) or allocation failure.
pub const Error = error{ Expr, OutOfMemory };

/// Longest message a `Diag` keeps.
const msg_max = 64 << 10;

/// Where an expr failure is reported: the code, the span, and a message allocated in the
/// caller's arena (`arena`, freed with it). One `Diag` may be reused; each failure overwrites.
pub const Diag = struct {
    arena: std.mem.Allocator,
    code: Code = .X009,
    span: Span = .{},
    msg: []const u8 = "",

    /// A diagnostic whose messages live in `arena`.
    pub fn init(arena: std.mem.Allocator) Diag {
        return .{ .arena = arena };
    }

    /// Records a failure; returns `error.Expr` (or `error.OutOfMemory`).
    pub fn fail(d: *Diag, code: Code, span: Span, comptime fmt: []const u8, args: anytype) Error {
        assert(span.start <= span.end);
        d.code = code;
        d.span = span;
        d.msg = try bounded(d.arena, fmt, args);
        assert(d.msg.len <= msg_max);
        return error.Expr;
    }

    /// Spans a failure raised away from the source (`Error::at`): only an empty span is set.
    pub fn at(d: *Diag, span: Span) void {
        assert(span.start <= span.end);
        if (d.span.isEmpty()) d.span = span;
        if (!span.isEmpty()) assert(!d.span.isEmpty()); // a set span is never cleared
    }

    /// Appends ` (at point {i})` to the message (element-wise calculator failures).
    pub fn atPoint(d: *Diag, i: usize) error{OutOfMemory}!void {
        assert(d.msg.len > 0);
        d.msg = try bounded(d.arena, "{s} (at point {d})", .{ d.msg, i });
        assert(d.msg.len <= msg_max);
    }

    /// `"{code} at {start}..{end}: {msg}"`.
    pub fn format(d: Diag, w: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(d.span.start <= d.span.end);
        assert(d.msg.len <= msg_max);
        try w.print("{s} at {d}..{d}: {s}", .{ d.code.asStr(), d.span.start, d.span.end, d.msg });
    }
};

/// `fmt` with `args` in `arena`, cut at a UTF-8 boundary past `msg_max` bytes.
fn bounded(arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype) ![]const u8 {
    const n = std.fmt.count(fmt, args);
    const buf = try arena.alloc(u8, @min(n, msg_max));
    var w = std.Io.Writer.fixed(buf);
    // A message past msg_max stops writing here: that is the bound, not a lost error.
    w.print(fmt, args) catch assert(n > msg_max);
    var len = w.end;
    if (n > msg_max) {
        while (len > 0 and (buf[len - 1] & 0xC0) == 0x80) len -= 1;
        if (len > 0 and buf[len - 1] >= 0xC0) len -= 1;
    }
    assert(len <= msg_max);
    return buf[0..len];
}

/// Most AST nodes per expression or template hole; more is X002.
pub const max_nodes = 65_536;
/// Deepest syntactic nesting; more is X002.
pub const max_depth = 256;
/// Longest string value; longer is X002.
pub const max_str_bytes = 1 << 20;
/// Most string bytes one evaluation creates; more is X002.
pub const max_scratch_str_bytes = 64 << 20;
/// Most arguments of a plugin function `ns.f(…)` (an op's u8 `sub`); more is X008.
pub const max_plugin_args = 16;

comptime {
    assert(max_nodes <= std.math.maxInt(u32));
    assert(max_str_bytes < std.math.maxInt(u32));
    assert(max_plugin_args <= std.math.maxInt(u8));
    assert(max_scratch_str_bytes <= std.math.maxInt(u32));
    assert(@sizeOf(Value) == 24);
}
