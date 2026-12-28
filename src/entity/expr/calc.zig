//! Calculator mode: a calc-mode program and one result set (`Plot`) → a scalar or a column. The
//! same bytecode as scalar mode, run over columns. A column lives on an axis: the plot's sweep axis
//! (cut into steps), the per-step axis of a reduction, or an `fft`'s frequency axis; a per-step
//! column broadcasts over its parent's steps. Signals enter borrowed from the plot; everything an
//! evaluation makes lives in the scratch arena (reset per evaluation), so a result column borrows
//! the scratch until its next use.

const std = @import("std");
const assert = std.debug.assert;
const expr = @import("expr.zig");
const program = @import("program.zig");
const eval = @import("eval.zig");
const kernel = @import("kernel.zig");
const column = @import("column.zig");
const measure = @import("measure.zig");
const Builtin = @import("builtin.zig").Builtin;

const Scalar = eval.Scalar;
const Scratch = eval.Scratch;
const Diag = expr.Diag;
const Error = expr.Error;
const Value = expr.Value;
const Program = program.Program;

/// One sweep step `[start, end)` of an axis.
pub const Step = struct { start: u32, end: u32 };

/// A borrowed signal column; `im` empty for a real signal.
pub const Column = struct { re: []const f64, im: []const f64 = &.{} };

/// One result set: the sweep axis, its steps (empty = one step over all points), one column
/// per `Program.signal` in slot order (an `op` signal is one finite number).
pub const Plot = struct {
    x: []const f64,
    steps: []const Step = &.{},
    signals: []const Column = &.{},
};

/// What a column's elements are; bool elements are 0.0/1.0 in `re`.
pub const ColumnKind = enum(u8) { real, complex, bool };

/// A derived axis: per-step results (x = 0, 1, …, one step) or fft bins.
pub const AxisOutput = struct { x: []const f64, steps: []const Step };

/// An evaluated column, borrowing the scratch arena (copy it to keep it).
pub const ColumnOut = struct {
    kind: ColumnKind,
    re: []const f64,
    im: []const f64,
    /// null on the plot's own axis.
    axis: ?AxisOutput,
};

/// A calculator evaluation's result.
pub const CalcResult = union(enum) { scalar: Value, column: ColumnOut };

/// An intermediate column; `owned` = allocated in the scratch arena (writable in place).
pub const ColumnValue = struct {
    re: []const f64,
    im: []const f64,
    axis: u32,
    kind: ColumnKind,
    owned: bool,
};

/// A calculator stack value.
pub const CalcValue = union(enum) { scalar: Scalar, column: ColumnValue };

/// What an axis is.
pub const AxisKind = enum(u8) { plot, per_step, fft };

/// One axis: x values cut into steps; `parent` is the axis it derives from.
pub const Axis = struct { x: []const f64, steps: []const Step, parent: u32, kind: AxisKind };

/// Evaluates a calc-mode program over `plot`; plugin calls go to `plugins` (per element with column
/// arguments). Errors: X011 for column/axis mismatches, X003 X010 as Asserts mode, root count,
/// input and signal counts.
pub fn evalCalc(
    p: *const Program,
    inputs: []const Value,
    plot: Plot,
    plugins: anytype,
    s: *Scratch,
    d: *Diag,
) Error!CalcResult {
    assert(p.mode == .calc);
    assert(p.roots.len == 1);
    assert(inputs.len == p.idents.len);
    assert(plot.signals.len == p.signals.len);
    _ = s.arena.reset(.retain_capacity);
    s.strings.clearRetainingCapacity();
    const arena = s.arena.allocator();
    var axes: std.ArrayList(Axis) = .empty;
    try axes.append(
        arena,
        .{ .x = plot.x, .steps = try checkPlot(p, plot, arena, d), .parent = 0, .kind = .plot },
    );
    var r: Run = .{ .p = p, .inputs = inputs, .plot = plot, .axes = &axes, .s = s, .d = d };
    const v = try run(&r, plugins);
    assert(axes.items[0].kind == .plot);
    return switch (v) {
        .scalar => |x| .{ .scalar = eval.toValue(x, s.strings.items) },
        .column => |c| blk: {
            const a = axes.items[c.axis];
            assert(c.re.len == a.x.len);
            const axis: ?AxisOutput = if (c.axis == 0) null else .{ .x = a.x, .steps = a.steps };
            break :blk .{ .column = .{ .kind = c.kind, .re = c.re, .im = c.im, .axis = axis } };
        },
    };
}

/// `evalCalc` without plugins.
pub fn evalCalcPlain(
    p: *const Program,
    inputs: []const Value,
    plot: Plot,
    s: *Scratch,
    d: *Diag,
) Error!CalcResult {
    assert(inputs.len == p.identCount());
    assert(plot.x.len <= std.math.maxInt(u32));
    return evalCalc(p, inputs, plot, eval.NoPlugins{ .prog = p }, s, d);
}

/// Validates signal lengths and the step partition; returns the steps.
fn checkPlot(p: *const Program, plot: Plot, arena: std.mem.Allocator, d: *Diag) Error![]const Step {
    const n = plot.x.len;
    assert(n <= std.math.maxInt(u32));
    for (plot.signals, 0..) |sig, k| {
        const info = p.signal(k);
        if (info.kind == .op) {
            if (sig.re.len != 1 or sig.im.len != 0 or !std.math.isFinite(sig.re[0])) {
                return d.fail(
                    .X011,
                    .{},
                    "signal {d} `op({s})` must be one finite real number",
                    .{ k, info.name },
                );
            }
            continue;
        }
        if (sig.re.len != n or (sig.im.len != 0 and sig.im.len != n)) {
            const f = if (info.kind == .v) "v" else "i";
            return d.fail(
                .X011,
                .{},
                "signal {d} `{s}({s})` has {d} points, the axis has {d}",
                .{ k, f, info.name, sig.re.len, n },
            );
        }
    }
    if (plot.steps.len == 0) {
        const one = try arena.alloc(Step, 1);
        one[0] = .{ .start = 0, .end = @intCast(n) };
        assert(one[0].end == n);
        return one;
    }
    var at: u32 = 0;
    for (plot.steps) |st| {
        if (st.start != at or st.end < st.start) {
            return d.fail(.X011, .{}, "sweep steps do not partition the axis at point {d}", .{at});
        }
        at = st.end;
    }
    if (at != n) return d.fail(.X011, .{}, "sweep steps cover {d} of {d} points", .{ at, n });
    assert(plot.steps[plot.steps.len - 1].end == n);
    return plot.steps;
}

/// One evaluation's state: the program and plot, the value stack and one frame per open
/// `?:`/`&&`/`||` (the column condition when both arms run).
const Run = struct {
    p: *const Program,
    inputs: []const Value,
    plot: Plot,
    axes: *std.ArrayList(Axis),
    s: *Scratch,
    d: *Diag,
    vm: Vm = .{},
};

const Vm = struct {
    stack: std.ArrayList(CalcValue) = .empty,
    frames: std.ArrayList(?ColumnValue) = .empty,

    fn pop(vm: *Vm) CalcValue {
        assert(vm.stack.items.len > 0);
        const v = vm.stack.pop().?;
        if (v == .column) assert(v.column.kind == .complex or v.column.im.len == 0);
        return v;
    }
};

fn run(r: *Run, plugins: anytype) Error!CalcValue {
    const code = r.p.roots[0];
    assert(code.start < code.end);
    assert(r.axes.items.len > 0);
    var pc = code.start;
    while (pc < code.end) {
        const op = r.p.ops[pc];
        const next = if (op.kind == .plugin) pluginOp(r, op, pc, plugins) else step(r, pc);
        pc = next catch |e| {
            if (e == error.Expr) r.d.at(r.p.spans[pc]);
            return e;
        };
    }
    assert(pc == code.end);
    assert(r.vm.stack.items.len == 1);
    assert(r.vm.frames.items.len == 0);
    return r.vm.stack.items[0];
}

fn push(vm: *Vm, s: *Scratch, v: CalcValue) Error!void {
    if (v == .column) assert(v.column.kind == .complex or v.column.im.len == 0);
    try vm.stack.append(s.arena.allocator(), v);
    assert(vm.stack.items.len > 0);
}

/// The top `n` stack values, popped into the arena.
fn popArgs(r: *Run, n: usize) Error![]CalcValue {
    assert(n <= r.vm.stack.items.len);
    const base = r.vm.stack.items.len - n;
    const args = try r.s.arena.allocator().dupe(CalcValue, r.vm.stack.items[base..]);
    r.vm.stack.shrinkRetainingCapacity(base);
    assert(args.len == n);
    assert(r.vm.stack.items.len == base);
    return args;
}

fn pluginOp(r: *Run, op: program.Op, pc: u32, plugins: anytype) Error!u32 {
    assert(op.kind == .plugin);
    const args = try popArgs(r, op.sub);
    try push(&r.vm, r.s, try pluginCall(args, op.arg, plugins, r.axes.items, r.s, r.d));
    assert(args.len == op.sub);
    return pc + 1;
}

fn signalValue(r: *const Run, k: u32) CalcValue {
    const sig = r.plot.signals[k];
    assert(k < r.p.signals.len);
    if (r.p.signals[k].kind != .op) assert(sig.re.len == r.plot.x.len);
    if (r.p.signals[k].kind == .op) return .{ .scalar = .{ .num = sig.re[0] } };
    const kind: ColumnKind = if (sig.im.len == 0) .real else .complex;
    return .{ .column = .{ .kind = kind, .re = sig.re, .im = sig.im, .axis = 0, .owned = false } };
}

fn binaryOp(r: *Run, kind: program.OpKind) Error!CalcValue {
    const b = r.vm.pop();
    assert(kind != .neg);
    assert(kind != .not);
    const a = r.vm.pop();
    if (a == .scalar and b == .scalar) {
        return .{ .scalar = try kernel.binary(kind, a.scalar, b.scalar, r.s, r.d) };
    }
    return .{ .column = try column.columnBinary(kind, a, b, r.axes.items, r.s, r.d) };
}

fn step(r: *Run, pc: u32) Error!u32 {
    assert(pc < r.p.ops.len);
    assert(r.axes.items.len > 0);
    const op = r.p.ops[pc];
    const s = r.s;
    const d = r.d;
    const vm = &r.vm;
    switch (op.kind) {
        .const_ => try push(
            vm,
            s,
            .{ .scalar = try eval.loadConst(eval.View.of(r.p), op.arg, s, d) },
        ),
        .input => {
            assert(op.arg < r.inputs.len);
            try push(vm, s, .{ .scalar = try eval.loadValue(r.inputs[op.arg], s, d) });
        },
        .signal => try push(vm, s, signalValue(r, op.arg)),
        .axis => {
            try push(vm, s, .{ .column = column.realColumn(r.plot.x, 0, false) });
        },
        .neg, .not => try push(vm, s, try unaryOp(op.kind, vm.pop(), r.axes.items, s, d)),
        .add, .sub, .mul, .div, .rem, .pow, .eq, .ne, .lt, .le, .gt, .ge => {
            try push(vm, s, try binaryOp(r, op.kind));
        },
        .cond => return cond(vm, op, pc, s, d),
        .else_ => {
            const fr = vm.frames.items;
            if (fr.len == 0 or fr[fr.len - 1] == null) return op.arg;
        },
        .end_cond => if (vm.frames.pop().?) |c| {
            assert(c.kind == .bool); // `cond` pushed only bool columns as frames
            const e = vm.pop();
            const t = vm.pop();
            try push(vm, s, .{ .column = try column.select(c, t, e, r.axes.items, s, d) });
        },
        .and_, .or_ => return logic(vm, op, pc, s, d),
        .end_and, .end_or => try endLogic(vm, op.kind, r.axes.items, s, d),
        .call => {
            const args = try popArgs(r, op.arg);
            try push(vm, s, try measure.call(Builtin.fromId(op.sub), args, r.axes, s, d));
        },
        .plugin => unreachable, // run() routes it to pluginOp()
    }
    return pc + 1;
}

fn unaryOp(
    kind: program.OpKind,
    a: CalcValue,
    axes: []const Axis,
    s: *Scratch,
    d: *Diag,
) Error!CalcValue {
    switch (a) {
        .scalar => |v| return .{ .scalar = try kernel.unary(kind, v, d) },
        .column => |c| if (kind == .neg and c.kind != .bool) {
            const arena = s.arena.allocator();
            var r = c;
            r.re = try column.negated(c.re, c.owned, arena);
            r.im = try column.negated(c.im, c.owned, arena);
            r.owned = true;
            assert(r.re.len == c.re.len);
            assert(r.im.len == c.im.len);
            return .{ .column = r };
        },
    }
    const args = [1]CalcValue{a};
    return .{ .column = try column.elementwise(&args, axes, UnaryF{ .kind = kind }, s, d) };
}

const UnaryF = struct {
    kind: program.OpKind,
    pub fn call(f: UnaryF, vs: []const Scalar, s: *Scratch, d: *Diag) Error!Scalar {
        _ = s;
        assert(vs.len == 1);
        return kernel.unary(f.kind, vs[0], d);
    }
};

fn cond(vm: *Vm, op: program.Op, pc: u32, s: *Scratch, d: *Diag) Error!u32 {
    assert(op.kind == .cond);
    assert(op.arg > pc);
    const arena = s.arena.allocator();
    switch (vm.pop()) {
        .scalar => |v| if (v == .bool) {
            try vm.frames.append(arena, null);
            return if (v.bool) pc + 1 else op.arg;
        } else return kernel.notBool("condition", v, d),
        .column => |c| if (c.kind == .bool) {
            try vm.frames.append(arena, c);
            return pc + 1;
        } else return kernel.notBool("condition", column.representativeScalar(.{ .column = c }), d),
    }
}

fn logic(vm: *Vm, op: program.Op, pc: u32, s: *Scratch, d: *Diag) Error!u32 {
    assert(op.kind == .and_ or op.kind == .or_);
    assert(op.arg > pc);
    const arena = s.arena.allocator();
    const short = op.kind == .or_;
    const v = vm.pop();
    if (v == .scalar and v.scalar == .bool) {
        if (v.scalar.bool == short) {
            try push(vm, s, v);
            return op.arg;
        }
        try vm.frames.append(arena, null);
        return pc + 1;
    }
    if (v == .column and v.column.kind == .bool) {
        try vm.frames.append(arena, v.column);
        return pc + 1;
    }
    return kernel.notBool(kernel.opStr(op.kind), column.representativeScalar(v), d);
}

const LogicF = struct {
    is_and: bool,
    kind: program.OpKind,
    pub fn call(f: LogicF, vs: []const Scalar, s: *Scratch, d: *Diag) Error!Scalar {
        _ = s;
        assert(vs.len == 2);
        assert(f.kind == .end_and or f.kind == .end_or);
        if (vs[0] == .bool and vs[1] == .bool) {
            const a = vs[0].bool;
            const b = vs[1].bool;
            return .{ .bool = if (f.is_and) a and b else a or b };
        }
        return kernel.notBool(kernel.opStr(f.kind), vs[1], d);
    }
};

fn endLogic(vm: *Vm, kind: program.OpKind, axes: []const Axis, s: *Scratch, d: *Diag) Error!void {
    const frame = vm.frames.pop().?;
    assert(kind == .end_and or kind == .end_or);
    assert(vm.stack.items.len > 0);
    const lhs = frame orelse {
        const top = vm.stack.items[vm.stack.items.len - 1];
        const scalar_bool = top == .scalar and top.scalar == .bool;
        const ok = scalar_bool or (top == .column and top.column.kind == .bool);
        if (!ok) return kernel.notBool(kernel.opStr(kind), column.representativeScalar(top), d);
        return;
    };
    const rhs = vm.pop();
    const args = [2]CalcValue{ .{ .column = lhs }, rhs };
    const f: LogicF = .{ .is_and = kind == .end_and, .kind = kind };
    try push(vm, s, .{ .column = try column.elementwise(&args, axes, f, s, d) });
}

fn PluginF(comptime P: type) type {
    return struct {
        plugins: P,
        slot: u32,
        pub fn call(f: @This(), vs: []const Scalar, s: *Scratch, d: *Diag) Error!Scalar {
            const r = try eval.callPlugin(f.plugins, f.slot, vs, s.strings.items, d);
            assert(s.strings.items.len <= expr.max_scratch_str_bytes);
            assert(vs.len <= expr.max_plugin_args);
            return eval.loadValue(r, s, d);
        }
    };
}

fn pluginCall(
    args: []const CalcValue,
    slot: u32,
    plugins: anytype,
    axes: []const Axis,
    s: *Scratch,
    d: *Diag,
) Error!CalcValue {
    assert(args.len <= expr.max_plugin_args);
    var buf: [expr.max_plugin_args]Scalar = undefined;
    if (column.scalars(args, &buf)) |vs| {
        const r = try eval.callPlugin(plugins, slot, vs, s.strings.items, d);
        return .{ .scalar = try eval.loadValue(r, s, d) };
    }
    const f: PluginF(@TypeOf(plugins)) = .{ .plugins = plugins, .slot = slot };
    return .{ .column = try column.elementwise(args, axes, f, s, d) };
}
