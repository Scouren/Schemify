//! Scalar evaluation: a program and one `Value` per identifier → one `Value`. The stack machine
//! over the bytecode; operator and builtin kernels live in `kernel`, shared with folding and the
//! calculator. `Scratch` is the per-thread memory: after warm-up a scalar evaluation allocates
//! nothing except new strings (≤ 64 MiB per evaluation).

const std = @import("std");
const assert = std.debug.assert;
const expr = @import("expr.zig");
const program = @import("program.zig");
const kernel = @import("kernel.zig");
const Builtin = @import("builtin.zig").Builtin;

const Value = expr.Value;
const Diag = expr.Diag;
const Span = expr.Span;
const Program = program.Program;
const Op = program.Op;
const CodeRange = program.CodeRange;

/// Internal scalar; `str` is a byte range of `Scratch.strings` (in `Program.consts`: of the
/// program's pool).
pub const Scalar = union(enum) {
    int: i64,
    num: f64,
    bool: bool,
    cnum: [2]f64,
    str: Str,

    /// A string range.
    pub const Str = struct { start: u32, len: u32 };
};

comptime {
    assert(@sizeOf(Scalar) == 24);
}

/// Reusable evaluation memory: the value stack, the strings of one evaluation, and the
/// calculator's per-evaluation arena (columns, axes, result). Results that borrow from it
/// are invalidated by its next evaluation. One per thread.
pub const Scratch = struct {
    gpa: std.mem.Allocator,
    stack: std.ArrayList(Scalar) = .empty,
    strings: std.ArrayList(u8) = .empty,
    arena: std.heap.ArenaAllocator,

    /// Empty scratch over `gpa`.
    pub fn init(gpa: std.mem.Allocator) Scratch {
        const s: Scratch = .{ .gpa = gpa, .arena = .init(gpa) };
        assert(s.stack.items.len == 0);
        assert(s.strings.items.len == 0);
        return s;
    }

    /// Frees everything.
    pub fn deinit(s: *Scratch) void {
        assert(s.stack.items.len <= s.stack.capacity);
        assert(s.strings.items.len <= expr.max_scratch_str_bytes);
        s.stack.deinit(s.gpa);
        s.strings.deinit(s.gpa);
        s.arena.deinit();
        s.* = undefined;
    }

    /// The string `r` of this evaluation.
    pub fn str(s: *const Scratch, r: Scalar.Str) []const u8 {
        assert(r.start + r.len <= s.strings.items.len);
        assert(r.len <= expr.max_str_bytes);
        return s.strings.items[r.start..][0..r.len];
    }
};

/// The code tables `run` reads (a whole program, or one being compiled).
pub const View = struct {
    ops: []const Op,
    spans: []const Span,
    consts: []const Scalar,
    pool: []const u8,

    /// The view of a finished program.
    pub fn of(p: *const Program) View {
        assert(p.ops.len == p.spans.len);
        assert(p.roots.len > 0);
        return .{ .ops = p.ops, .spans = p.spans, .consts = p.consts, .pool = p.pool };
    }
};

/// The plugin context of `eval`: every call is a missing plugin (X006).
pub const NoPlugins = struct {
    prog: *const Program,

    /// X006 naming `ns.f`.
    pub fn call(n: NoPlugins, slot: u32, args: []const Value, d: *Diag) expr.Error!Value {
        assert(args.len <= expr.max_plugin_args);
        const f = n.prog.pluginFn(slot);
        assert(slot < n.prog.pluginCount());
        return d.fail(.X006, .{}, "plugin function `{f}` is not loaded", .{f});
    }
};

/// Evaluates a scalar-mode single-root program; plugin calls fail X006. `inputs` holds one
/// value per identifier (`bind`). Errors: runtime X001 X002 X003 X006 X010, spanned at the
/// failing operator or call. Asserts mode, root count and input count.
pub fn eval(p: *const Program, inputs: []const Value, s: *Scratch, d: *Diag) expr.Error!Value {
    return evalWith(p, inputs, NoPlugins{ .prog = p }, s, d);
}

/// `eval` with plugin functions: `plugins.call(slot, args, d) Error!Value` per `ns.f(…)`,
/// `slot` indexing `pluginFn`; it must be pure; its result is copied in at once.
pub fn evalWith(
    p: *const Program,
    inputs: []const Value,
    plugins: anytype,
    s: *Scratch,
    d: *Diag,
) expr.Error!Value {
    assert(p.mode == .scalar);
    assert(p.roots.len == 1);
    assert(inputs.len == p.idents.len);
    const v = try run(View.of(p), p.roots[0], inputs, plugins, s, d);
    assert(s.strings.items.len <= expr.max_scratch_str_bytes);
    return toValue(v, s.strings.items);
}

/// Runs `view.ops[code]` to one value; clears the stack and strings first.
pub fn run(
    view: View,
    code: CodeRange,
    inputs: []const Value,
    plugins: anytype,
    s: *Scratch,
    d: *Diag,
) expr.Error!Scalar {
    assert(code.start < code.end);
    assert(code.end <= view.ops.len);
    s.stack.clearRetainingCapacity();
    s.strings.clearRetainingCapacity();
    var pc = code.start;
    while (pc < code.end) {
        const next = if (view.ops[pc].kind == .plugin)
            plugin(view.ops[pc], pc, plugins, s, d)
        else
            step(view, pc, inputs, s, d);
        pc = next catch |e| {
            if (e == error.Expr) d.at(view.spans[pc]);
            return e;
        };
    }
    assert(pc == code.end);
    assert(s.stack.items.len == 1);
    return s.stack.items[0];
}

/// The plugin op: the only generic step.
fn plugin(op: Op, pc: u32, plugins: anytype, s: *Scratch, d: *Diag) expr.Error!u32 {
    const st = &s.stack;
    assert(op.kind == .plugin);
    assert(op.sub <= st.items.len);
    const base = st.items.len - op.sub;
    const r = try callPlugin(plugins, op.arg, st.items[base..], s.strings.items, d);
    const v = try loadValue(r, s, d);
    st.items.len = base;
    try st.append(s.gpa, v);
    return pc + 1;
}

fn pop(s: *Scratch) Scalar {
    assert(s.stack.items.len > 0);
    const v = s.stack.pop().?;
    if (v == .num) assert(!std.math.isNan(v.num)); // scalars never hold NaN (`finite`)
    return v;
}

// tidy: hot
fn step(view: View, pc: u32, inputs: []const Value, s: *Scratch, d: *Diag) expr.Error!u32 {
    const op = view.ops[pc];
    const st = &s.stack;
    switch (op.kind) {
        .const_ => try st.append(s.gpa, try loadConst(view, op.arg, s, d)),
        .input => {
            const v = inputs[op.arg];
            assert(op.arg < inputs.len);
            if (v == .num and std.math.isFinite(v.num)) {
                try st.append(s.gpa, .{ .num = v.num });
            } else try st.append(s.gpa, try loadValue(v, s, d));
        },
        .add, .sub, .mul, .div => {
            const n = st.items.len;
            assert(n >= 2);
            if (st.items[n - 2] != .num or st.items[n - 1] != .num) return binop(op, s, d, pc);
            const x = st.items[n - 2].num;
            const y = st.items[n - 1].num;
            const r = switch (op.kind) {
                .add => x + y,
                .sub => x - y,
                .mul => x * y,
                else => x / y,
            };
            if (!std.math.isFinite(r)) return kernel.nonFinite(r, kernel.opStr(op.kind), d);
            st.items.len = n - 1;
            st.items[n - 2] = .{ .num = r };
        },
        .signal, .axis => return d.fail(.X006, .{}, "signals need calculator evaluation", .{}),
        .neg, .not => try st.append(s.gpa, try kernel.unary(op.kind, pop(s), d)),
        .rem, .pow, .eq, .ne, .lt, .le, .gt, .ge => return binop(op, s, d, pc),
        .cond => switch (pop(s)) {
            .bool => |b| if (!b) return op.arg,
            else => |v| return kernel.notBool("condition", v, d),
        },
        .else_ => {
            assert(op.arg > pc);
            return op.arg;
        },
        .end_cond => {},
        .and_, .or_ => switch (pop(s)) {
            .bool => |b| if (b == (op.kind == .or_)) {
                try st.append(s.gpa, .{ .bool = b });
                return op.arg;
            },
            else => |v| return kernel.notBool(kernel.opStr(op.kind), v, d),
        },
        .end_and, .end_or => {
            const top = st.items[st.items.len - 1];
            if (top != .bool) return kernel.notBool(kernel.opStr(op.kind), top, d);
        },
        .call => {
            assert(op.arg <= st.items.len);
            const base = st.items.len - op.arg;
            const v = try kernel.call(Builtin.fromId(op.sub), st.items[base..], s, d);
            st.items.len = base;
            try st.append(s.gpa, v);
        },
        .plugin => unreachable, // run() routes it to plugin()
    }
    return pc + 1;
}

fn binop(op: Op, s: *Scratch, d: *Diag, pc: u32) expr.Error!u32 {
    const b = pop(s);
    const a = pop(s);
    const v = try kernel.binary(op.kind, a, b, s, d);
    assert(op.kind != .neg);
    try s.stack.append(s.gpa, v);
    assert(s.stack.items.len > 0);
    return pc + 1;
}

/// Calls plugin slot `slot` with `args` as `Value`s (≤ 16, checked at compile time).
pub fn callPlugin(
    plugins: anytype,
    slot: u32,
    args: []const Scalar,
    strings: []const u8,
    d: *Diag,
) expr.Error!Value {
    assert(args.len <= expr.max_plugin_args);
    var values: [expr.max_plugin_args]Value = undefined;
    for (args, 0..) |a, k| values[k] = toValue(a, strings);
    return plugins.call(slot, values[0..args.len], d);
}

/// Constant `k`, its string (if any) copied into the scratch strings.
pub fn loadConst(view: View, k: u32, s: *Scratch, d: *Diag) expr.Error!Scalar {
    assert(k < view.consts.len);
    return switch (view.consts[k]) {
        .str => |r| blk: {
            assert(r.start + r.len <= view.pool.len);
            break :blk pushStr(s, view.pool[r.start..][0..r.len], d);
        },
        else => |v| v,
    };
}

/// A caller value (input or plugin result) as a scalar; NaN/inf are X010.
pub fn loadValue(v: Value, s: *Scratch, d: *Diag) expr.Error!Scalar {
    assert(s.strings.items.len <= expr.max_scratch_str_bytes);
    return switch (v) {
        .int => |x| .{ .int = x },
        .num => |x| kernel.finite(x, "input", d),
        .bool => |b| .{ .bool = b },
        .cnum => |z| kernel.complexFinite(z, "input", d),
        .str => |t| pushStr(s, t, d),
    };
}

/// The caller's view of `v`, its string borrowed from `strings`.
pub fn toValue(v: Scalar, strings: []const u8) Value {
    if (v == .str) assert(v.str.start + v.str.len <= strings.len);
    return switch (v) {
        .int => |x| .{ .int = x },
        .num => |x| .{ .num = x },
        .bool => |b| .{ .bool = b },
        .cnum => |z| .{ .cnum = .{ .re = z[0], .im = z[1] } },
        .str => |r| .{ .str = strings[r.start..][0..r.len] },
    };
}

/// X002 when a new string of `len` bytes is over 1 MiB or would pass the 64 MiB budget.
pub fn checkStrLen(have: usize, len: usize, d: *Diag) expr.Error!void {
    assert(have <= expr.max_scratch_str_bytes);
    if (len > expr.max_str_bytes) return d.fail(.X002, .{}, "string longer than 1 MiB", .{});
    if (have + len > expr.max_scratch_str_bytes) {
        return d.fail(.X002, .{}, "expression creates more than 64 MiB of strings", .{});
    }
    assert(have + len <= std.math.maxInt(u32));
}

/// Copies `t` (which may alias the strings themselves) into the scratch strings.
pub fn pushStr(s: *Scratch, t: []const u8, d: *Diag) expr.Error!Scalar {
    const have = s.strings.items.len;
    try checkStrLen(have, t.len, d);
    assert(have + t.len <= expr.max_scratch_str_bytes);
    const items = s.strings.items;
    const inside = t.len > 0 and @intFromPtr(t.ptr) >= @intFromPtr(items.ptr) and
        @intFromPtr(t.ptr) < @intFromPtr(items.ptr) + items.len;
    const off = if (inside) @intFromPtr(t.ptr) - @intFromPtr(items.ptr) else 0;
    try s.strings.ensureUnusedCapacity(s.gpa, t.len);
    const src = if (inside) s.strings.items[off..][0..t.len] else t;
    s.strings.appendSliceAssumeCapacity(src);
    assert(s.strings.items.len == have + t.len);
    return .{ .str = .{ .start = @intCast(have), .len = @intCast(t.len) } };
}
