//! The calculator over raw data: a calc-mode program's `v()`/`i()` signals bound to `RawPlot`
//! columns and evaluated by expr. Binding copies no sample: every `Column` borrows the plot's
//! storage, the sweep axis is the plot's scale and the steps are the plot's steps. Owns nothing.

const std = @import("std");
const assert = std.debug.assert;
const expr = @import("../expr/expr.zig");
const plot_mod = @import("plot.zig");

const Allocator = std.mem.Allocator;
const RawPlot = plot_mod.RawPlot;
const Program = expr.Program;
const Column = expr.Column;
const Diag = expr.Diag;

/// A `Program.bind` lookup that knows no identifier.
pub const NoIdents = struct {
    /// Always null.
    pub fn lookup(_: NoIdents, name: []const u8) ?expr.Value {
        assert(name.len < std.math.maxInt(u32));
        assert(name.len > 0);
        return null;
    }
};

/// Evaluates `p` over `plot`: signals read `plot`'s columns by `findSignal` without a copy;
/// `ops[k]` is the value of the k-th `op(…)` signal (null where there is none); identifiers
/// resolve through `ctx.lookup(name) ?Value`. The result borrows `s` (and `plot`). Errors:
/// X004 for the first missing signal or identifier, X006 for `op(…)` without `ops`, then
/// `evalCalcPlain`'s. The binding tables (one slot per signal and identifier) go to `d`'s
/// arena. Asserts calc mode.
pub fn eval(
    p: *const Program,
    plot: *const RawPlot,
    ops: ?[]const f64,
    ctx: anytype,
    s: *expr.Scratch,
    d: *Diag,
) expr.Error!expr.CalcResult {
    assert(p.mode == .calc);
    const cols = try d.arena.alloc(Column, p.signalCount());
    try bind(p, plot, ops, cols, d);
    const inputs = try d.arena.alloc(expr.Value, p.identCount());
    try p.bind(inputs, ctx, d);
    assert(inputs.len == p.identCount());
    return p.evalCalcPlain(
        inputs,
        .{ .x = plot.scale(), .steps = plot.steps, .signals = cols },
        s,
        d,
    );
}

/// Fills `cols` (one per `Program` signal, in order) with borrowed columns resolved by
/// `findSignal`; `ops[k]` is the k-th `op(…)` signal's value. X004 names the first signal
/// the plot lacks; X006 an `op(…)` signal without `ops`. Asserts `ops` holds one value per
/// `op(…)` signal.
pub fn bind(
    p: *const Program,
    plot: *const RawPlot,
    ops: ?[]const f64,
    cols: []Column,
    d: *Diag,
) expr.Error!void {
    assert(cols.len == p.signalCount());
    var op_index: usize = 0;
    for (cols, 0..) |*c, k| {
        const sig = p.signal(k);
        if (sig.kind == .op) {
            const o = ops orelse &.{};
            if (op_index >= o.len) return d.fail(
                .X006,
                p.signalSpan(k),
                "op({s}) needs a simulation job's operating point: use it in a bench `output`",
                .{sig.name},
            );
            c.* = .{ .re = o[op_index..][0..1] };
            op_index += 1;
            continue;
        }
        const v = plot.findSignal(sig.kind, sig.name) orelse return d.fail(
            .X004,
            p.signalSpan(k),
            "no signal `{s}({s})` in `{s}`",
            .{ if (sig.kind == .v) "v" else "i", sig.name, plot.name },
        );
        c.* = .{ .re = plot.col(v), .im = plot.colIm(v) };
    }
    assert(ops == null or ops.?.len == op_index);
}

/// The operating-point plot: the first whose name contains "operating point" (ignoring
/// case), else the first one-point plot whose name contains "dc" (Xyce writes `.op` so).
pub fn opDataset(plots: []const RawPlot) ?*const RawPlot {
    assert(plots.len <= std.math.maxInt(u32));
    for (plots) |*p| {
        if (std.ascii.findIgnoreCase(p.name, "operating point") != null) return p;
    }
    for (plots) |*p| {
        if (std.ascii.findIgnoreCase(p.name, "dc") != null and p.len() == 1) return p;
    }
    assert(plots.len == 0 or plots[0].n > 0);
    return null;
}

/// The value of device vector `vector` (`@m.x1.mm2[gm]`) at operating point `op`: the
/// vector by that name, else `i(@…)`, else `v(@…)` (ignoring case); null when absent.
/// Asserts `vector` starts with `@`.
pub fn opValue(op: *const RawPlot, vector: []const u8) ?f64 {
    assert(vector.len > 0);
    assert(vector[0] == '@');
    const v = op.findVar(vector) orelse op.findWrapped("i(", vector, ")") orelse
        op.findWrapped("v(", vector, ")") orelse return null;
    assert(op.len() > 0);
    return op.col(v)[0];
}

/// Appends the calculator expression naming column `v` of `plot`: `v(out)`, `i(v1)`, or
/// the quoted `i("@m1[id]")` when the name is no identifier; Xyce's `OUT` is `v(OUT)` and
/// `V1#branch` is `i(V1)`. Compiling and binding it resolves back to `v`.
pub fn signalExpr(out: *std.ArrayList(u8), gpa: Allocator, plot: *const RawPlot, v: usize) !void {
    assert(v < plot.vars.len);
    const before = out.items.len;
    const name = plot.vars[v].name;
    var f: u8 = 'v';
    var arg = name;
    if (inner(name, 'v')) |a| {
        arg = a;
    } else if (inner(name, 'i')) |a| {
        f = 'i';
        arg = a;
    } else if (name.len >= 7 and std.ascii.eqlIgnoreCase(name[name.len - 7 ..], "#branch")) {
        f = 'i';
        arg = name[0 .. name.len - 7];
    } else if (plot.vars[v].kind == .current) {
        f = 'i';
    }
    var ident = arg.len > 0;
    for (arg, 0..) |c, k| {
        const ok = c == '_' or std.ascii.isAlphabetic(c) or (k > 0 and std.ascii.isDigit(c));
        if (!ok) ident = false;
    }
    try out.ensureUnusedCapacity(gpa, 2 * arg.len + 5);
    try out.append(gpa, f);
    if (ident) {
        try out.print(gpa, "({s})", .{arg});
    } else {
        try out.appendSlice(gpa, "(\"");
        for (arg) |c| {
            if (c == '\\' or c == '"') out.appendAssumeCapacity('\\');
            out.appendAssumeCapacity(c);
        }
        try out.appendSlice(gpa, "\")");
    }
    assert(out.items[before] == f);
    assert(out.items[out.items.len - 1] == ')');
}

/// `name[2..len-1]` when `name` is `p(…)` (p either case) longer than 3 bytes.
fn inner(name: []const u8, p: u8) ?[]const u8 {
    assert(name.len < std.math.maxInt(usize));
    assert(p == 'v' or p == 'i');
    if (name.len > 3 and std.ascii.toLower(name[0]) == p and name[1] == '(' and
        name[name.len - 1] == ')') return name[2 .. name.len - 1];
    return null;
}
