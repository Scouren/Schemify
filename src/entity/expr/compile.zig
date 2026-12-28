//! Compile: a parsed `Ast` → `Program` bytecode, once per expression, so evaluation does no name
//! lookup, arity check or constant work: identifiers become input slots (first-occurrence order),
//! `v() i() op()` signal slots, `ns.f()` plugin slots; names, arity and mode are checked (X006,
//! X008); every constant subtree is folded by running the scalar evaluator on it. A folding error
//! in a subtree that always runs is reported here; under a lazy arm it is left for runtime. Code
//! generation is an explicit work stack: a 65 536-node chain never recurses.

const std = @import("std");
const assert = std.debug.assert;
const text = @import("../text/text.zig");
const expr = @import("expr.zig");
const parse = @import("parse.zig");
const program = @import("program.zig");
const eval = @import("eval.zig");
const builtin = @import("builtin.zig");

const Span = expr.Span;
const Diag = expr.Diag;
const Error = expr.Error;
const Ast = parse.Ast;
const Op = program.Op;
const OpKind = program.OpKind;
const Name = program.Name;
const Scalar = eval.Scalar;
const Builtin = builtin.Builtin;

/// Work item of the iterative code generator: `phase` counts children done.
const Frame = struct {
    node: u32,
    phase: u32,
    /// Code index where this node's code starts (for folding).
    start: u32,
    /// Pending jump to patch (lazy operators).
    jump: u32 = 0,
    /// Under a lazy arm: folding errors are deferred to runtime.
    lazy: bool,
};

const Arm = enum { always, lazy };
const Fold = enum { allowed, never };

/// Never called: folded code holds no plugin op (plugin calls are never constant).
const Unreachable = struct {
    pub fn call(_: Unreachable, slot: u32, args: []const expr.Value, d: *Diag) Error!expr.Value {
        _ = .{ slot, args, d };
        unreachable; // folding never reaches a plugin op
    }
};

/// Builds one `Program` from one or more roots (a template adds one per hole).
pub const Compiler = struct {
    gpa: std.mem.Allocator,
    mode: expr.Mode,
    ops: std.ArrayList(Op) = .empty,
    spans: std.ArrayList(Span) = .empty,
    consts: std.ArrayList(Scalar) = .empty,
    pool: std.ArrayList(u8) = .empty,
    idents: std.ArrayList(Name) = .empty,
    ident_spans: std.ArrayList(Span) = .empty,
    signals: std.ArrayList(program.Signal) = .empty,
    signal_spans: std.ArrayList(Span) = .empty,
    plugins: std.ArrayList(program.PluginFn) = .empty,
    roots: std.ArrayList(program.CodeRange) = .empty,
    /// Map keys (copies of names), freed with the compiler.
    keys: std.heap.ArenaAllocator,
    ident_map: std.StringHashMapUnmanaged(u32) = .empty,
    signal_map: std.StringHashMapUnmanaged(u32) = .empty,
    plugin_map: std.StringHashMapUnmanaged(u32) = .empty,
    work: std.ArrayList(Frame) = .empty,
    /// Per finished node on the work path: is it a constant?
    done: std.ArrayList(bool) = .empty,
    /// The folding evaluator's memory.
    scratch: eval.Scratch,

    /// An empty compiler for `mode`.
    pub fn init(gpa: std.mem.Allocator, mode: expr.Mode) Compiler {
        const c: Compiler = .{
            .gpa = gpa,
            .mode = mode,
            .keys = .init(gpa),
            .scratch = .init(gpa),
        };
        assert(c.ops.items.len == 0);
        assert(c.roots.items.len == 0);
        return c;
    }

    /// Frees what `finish` did not hand over.
    pub fn deinit(c: *Compiler) void {
        const g = c.gpa;
        assert(c.idents.items.len == c.ident_spans.items.len);
        assert(c.ops.items.len == c.spans.items.len);
        inline for (.{
            "ops",
            "spans",
            "consts",
            "pool",
            "idents",
            "ident_spans",
            "signals",
            "signal_spans",
            "plugins",
            "roots",
            "work",
            "done",
        }) |f| {
            @field(c, f).deinit(g);
        }
        c.ident_map.deinit(g);
        c.signal_map.deinit(g);
        c.plugin_map.deinit(g);
        c.keys.deinit();
        c.scratch.deinit();
        c.* = undefined;
    }

    /// Roots compiled so far: the index the next `addRoot` gets.
    pub fn rootsLen(c: *const Compiler) u32 {
        assert(c.roots.items.len == 0 or c.roots.items[c.roots.items.len - 1].end == c.here());
        return @intCast(c.roots.items.len);
    }

    /// Parses and compiles `src[start..end]` as one more root (spans absolute in `src`).
    pub fn addRoot(c: *Compiler, src: []const u8, start: usize, end: usize, d: *Diag) Error!void {
        var ast_arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer ast_arena.deinit();
        const ast = try parse.parse(ast_arena.allocator(), src, start, end, d);
        const code_start = c.here();
        c.work.clearRetainingCapacity();
        c.done.clearRetainingCapacity();
        try c.work.append(
            c.gpa,
            .{ .node = ast.root, .phase = 0, .start = code_start, .lazy = false },
        );
        while (c.work.pop()) |f| try c.step(&ast, src, f, d);
        assert(c.done.items.len == 1);
        assert(c.here() > code_start);
        try c.roots.append(c.gpa, .{ .start = code_start, .end = c.here() });
    }

    /// The finished program (the compiler keeps nothing).
    pub fn finish(c: *Compiler) Error!program.Program {
        const g = c.gpa;
        assert(c.ops.items.len == c.spans.items.len);
        assert(c.idents.items.len == c.ident_map.count());
        assert(c.plugins.items.len == c.plugin_map.count());
        var p: program.Program = undefined;
        p.mode = c.mode;
        inline for (.{
            "ops",
            "spans",
            "consts",
            "pool",
            "idents",
            "ident_spans",
            "signals",
            "signal_spans",
            "plugins",
            "roots",
        }) |f| {
            @field(p, f) = try @field(c, f).toOwnedSlice(g);
        }
        return p;
    }

    fn here(c: *const Compiler) u32 {
        assert(c.ops.items.len < std.math.maxInt(u32));
        return @intCast(c.ops.items.len);
    }

    fn emit(c: *Compiler, kind: OpKind, sub: u8, arg: u32, span: Span) Error!u32 {
        assert(c.ops.items.len == c.spans.items.len);
        assert(c.ops.items.len < std.math.maxInt(u32));
        try c.ops.append(c.gpa, .{ .kind = kind, .sub = sub, .arg = arg });
        try c.spans.append(c.gpa, span);
        assert(c.ops.items.len == c.spans.items.len);
        return c.here() - 1;
    }

    fn intern(c: *Compiler, s: []const u8) Error!Name {
        assert(s.len <= std.math.maxInt(u32));
        const start = c.pool.items.len;
        try c.pool.appendSlice(c.gpa, s);
        assert(c.pool.items.len <= std.math.maxInt(u32));
        return .{ .start = @intCast(start), .len = @intCast(s.len) };
    }

    fn leafConst(c: *Compiler, v: Scalar, span: Span) Error!void {
        if (v == .str) assert(v.str.start + v.str.len <= c.pool.items.len);
        const k: u32 = @intCast(c.consts.items.len);
        try c.consts.append(c.gpa, v);
        assert(c.consts.items.len == k + 1);
        _ = try c.emit(.const_, 0, k, span);
        try c.done.append(c.gpa, true);
        assert(c.done.items.len <= c.ops.items.len);
    }

    /// The slot of `key` in `map` and whether this call added it (first use).
    fn slot(
        c: *Compiler,
        map: *std.StringHashMapUnmanaged(u32),
        key: []const u8,
        next: usize,
    ) Error!struct { u32, bool } {
        const gop = try map.getOrPut(c.gpa, key);
        if (gop.found_existing) {
            assert(gop.value_ptr.* < next);
            return .{ gop.value_ptr.*, false };
        }
        assert(map.count() == next + 1);
        gop.key_ptr.* = try c.keys.allocator().dupe(u8, key);
        gop.value_ptr.* = @intCast(next);
        return .{ @intCast(next), true };
    }

    fn input(c: *Compiler, name: []const u8, span: Span) Error!void {
        const s = try c.slot(&c.ident_map, name, c.idents.items.len);
        if (s[1]) {
            try c.idents.append(c.gpa, try c.intern(name));
            try c.ident_spans.append(c.gpa, span);
        }
        assert(s[0] < c.idents.items.len);
        _ = try c.emit(.input, 0, s[0], span);
        assert(c.idents.items.len == c.ident_spans.items.len);
        try c.done.append(c.gpa, false);
    }

    fn signal(c: *Compiler, kind: expr.SignalKind, name: []const u8, span: Span) Error!void {
        var kb: std.ArrayList(u8) = .empty;
        defer kb.deinit(c.gpa);
        try kb.append(c.gpa, @backingInt(kind));
        try kb.appendSlice(c.gpa, name);
        const s = try c.slot(&c.signal_map, kb.items, c.signals.items.len);
        if (s[1]) {
            try c.signals.append(c.gpa, .{ .kind = kind, .name = try c.intern(name) });
            try c.signal_spans.append(c.gpa, span);
        }
        assert(s[0] < c.signals.items.len);
        _ = try c.emit(.signal, 0, s[0], span);
        assert(c.signals.items.len == c.signal_spans.items.len);
        try c.done.append(c.gpa, false);
    }

    /// Re-queues `parent` at `next_phase`, then compiles `child` first.
    fn child(c: *Compiler, parent: Frame, next_phase: u32, kid: u32, arm: Arm) Error!void {
        assert(next_phase > parent.phase);
        assert(kid < parent.node);
        var p = parent;
        p.phase = next_phase;
        try c.work.append(c.gpa, p);
        try c.work.append(
            c.gpa,
            .{ .node = kid, .phase = 0, .start = c.here(), .lazy = parent.lazy or arm == .lazy },
        );
    }

    fn step(c: *Compiler, ast: *const Ast, src: []const u8, frame: Frame, d: *Diag) Error!void {
        var f = frame;
        const n = f.node;
        assert(n < ast.kind.items.len);
        const span = ast.span.items[n];
        const a = ast.a.items[n];
        const b = ast.b.items[n];
        if (f.phase == 0) f.start = c.here();
        assert(f.start <= c.here());
        switch (ast.kind.items[n]) {
            .int => try c.leafConst(.{ .int = ast.ints.items[a] }, span),
            .num => try c.leafConst(.{ .num = ast.nums.items[a] }, span),
            .true_ => try c.leafConst(.{ .bool = true }, span),
            .false_ => try c.leafConst(.{ .bool = false }, span),
            .pi => try c.leafConst(.{ .num = @bitCast(@as(u64, 0x400921FB54442D18)) }, span),
            .str => {
                const name = try c.intern(ast.strLit(n));
                try c.leafConst(.{ .str = .{ .start = name.start, .len = name.len } }, span);
            },
            .ident => try c.input(ast.text(src, n), span),
            .ns_ident => try c.nsIdent(ast.text(src, n), span, d),
            .neg, .not => if (f.phase == 0) try c.child(f, 1, a, .always) else {
                _ = try c.emit(if (ast.kind.items[n] == .neg) .neg else .not, 0, 0, span);
                try c.finishNode(f, 1, .allowed, d);
            },
            .and_, .or_ => try c.logic(f, ast.kind.items[n] == .and_, .{ a, b }, span, d),
            .ternary => try c.ternary(
                f,
                .{ a, ast.extra.items[b], ast.extra.items[b + 1] },
                span,
                d,
            ),
            .call => try c.call(ast, src, f, span, d),
            .ns_call => try c.pluginCall(ast, src, f, span, d),
            else => |k| switch (f.phase) {
                0 => try c.child(f, 1, a, .always),
                1 => try c.child(f, 2, b, .always),
                else => {
                    _ = try c.emit(binOp(k), 0, 0, span);
                    try c.finishNode(f, 2, .allowed, d);
                },
            },
        }
    }

    fn nsIdent(c: *Compiler, txt: []const u8, span: Span, d: *Diag) Error!void {
        const dot = std.mem.indexOfScalar(u8, txt, '.') orelse unreachable; // the lexer's dot
        assert(dot > 0);
        if (!std.mem.eql(u8, txt[0..dot], "phys")) return c.input(txt, span);
        const v = builtin.phys(txt[dot + 1 ..]) orelse
            return d.fail(
                .X004,
                span,
                "unknown constant `{s}` (phys.k q h c eps0 kelvin0)",
                .{txt},
            );
        assert(v > 0);
        try c.leafConst(.{ .num = v }, span);
    }

    fn logic(
        c: *Compiler,
        frame: Frame,
        is_and: bool,
        kids: [2]u32,
        span: Span,
        d: *Diag,
    ) Error!void {
        var f = frame;
        const open: OpKind = if (is_and) .and_ else .or_;
        assert(f.phase <= 2);
        switch (f.phase) {
            0 => try c.child(f, 1, kids[0], .always),
            1 => {
                f.jump = try c.emit(open, 0, 0, span);
                try c.child(f, 2, kids[1], .lazy);
            },
            else => {
                _ = try c.emit(if (is_and) .end_and else .end_or, 0, 0, span);
                assert(c.ops.items[f.jump].kind == open);
                c.ops.items[f.jump].arg = c.here();
                try c.finishNode(f, 2, .allowed, d);
            },
        }
    }

    /// `c ? t : e` and `if(c, t, e)`: both arms are lazy.
    fn ternary(c: *Compiler, frame: Frame, kids: [3]u32, span: Span, d: *Diag) Error!void {
        var f = frame;
        switch (f.phase) {
            0 => try c.child(f, 1, kids[0], .always),
            1 => {
                f.jump = try c.emit(.cond, 0, 0, span);
                try c.child(f, 2, kids[1], .lazy);
            },
            2 => {
                const else_op = try c.emit(.else_, 0, 0, span);
                assert(c.ops.items[f.jump].kind == .cond);
                c.ops.items[f.jump].arg = c.here();
                f.jump = else_op;
                try c.child(f, 3, kids[2], .lazy);
            },
            else => {
                const end = try c.emit(.end_cond, 0, 0, span);
                assert(c.ops.items[f.jump].kind == .else_);
                c.ops.items[f.jump].arg = end;
                try c.finishNode(f, 3, .allowed, d);
            },
        }
    }

    fn call(
        c: *Compiler,
        ast: *const Ast,
        src: []const u8,
        f: Frame,
        span: Span,
        d: *Diag,
    ) Error!void {
        const x = ast.a.items[f.node];
        const argc = ast.b.items[f.node];
        const args = ast.extra.items[x + 1 ..][0..argc];
        assert(ast.kind.items[f.node] == .call);
        assert(ast.extra.items[x] <= span.end);
        const name = src[span.start..ast.extra.items[x]];
        const row = Builtin.lookup(name) orelse return d.fail(
            .X006,
            span,
            "unknown function `{s}`",
            .{name},
        );
        if (f.phase == 0) try row.checkCall(c.mode, name, argc, span, d);
        assert(argc >= row.min_args);
        const b = row.builtin;
        switch (b) {
            .@"if" => return c.ternary(f, .{ args[0], args[1], args[2] }, span, d),
            .v, .i => {
                const arg = args[0];
                const net = switch (ast.kind.items[arg]) {
                    .str => ast.strLit(arg),
                    .ident, .ns_ident => ast.text(src, arg),
                    else => return d.fail(
                        .X003,
                        ast.span.items[arg],
                        "`{s}` takes a signal name (identifier or string)",
                        .{name},
                    ),
                };
                try c.signal(if (b == .v) .v else .i, net, span);
            },
            .op => try c.opSignal(ast, src, args, span, d),
            .x => {
                _ = try c.emit(.axis, 0, 0, span);
                try c.done.append(c.gpa, false);
            },
            else => if (f.phase < argc) try c.child(f, f.phase + 1, args[f.phase], .always) else {
                _ = try c.emit(.call, @backingInt(b), argc, span);
                try c.finishNode(f, argc, if (b.calcOnly()) .never else .allowed, d);
            },
        }
    }

    fn opSignal(
        c: *Compiler,
        ast: *const Ast,
        src: []const u8,
        args: []const u32,
        span: Span,
        d: *Diag,
    ) Error!void {
        assert(args.len == 2);
        const inst = opText(ast, src, args[0]);
        const param = opText(ast, src, args[1]);
        const inst_ok = if (inst) |i| i.len > 0 and !text.unicode.hasWhitespace(i) and
            std.mem.indexOfScalar(u8, i, ']') == null else false;
        const param_ok = if (param) |p| p.len > 0 and for (p) |ch| {
            if (!(ch == '_' or std.ascii.isAlphanumeric(ch))) break false;
        } else true else false;
        if (!inst_ok or !param_ok) {
            return d.fail(
                .X003,
                span,
                "`op` takes an instance path and a parameter name (`op(\"x1/m2\", \"gm\")`)",
                .{},
            );
        }
        var nb: std.ArrayList(u8) = .empty;
        defer nb.deinit(c.gpa);
        try nb.print(c.gpa, "{s}[{s}]", .{ inst.?, param.? });
        assert(nb.items.len >= 4); // `i[p]`: both parts non-empty
        try c.signal(.op, nb.items, span);
    }

    fn pluginCall(
        c: *Compiler,
        ast: *const Ast,
        src: []const u8,
        f: Frame,
        span: Span,
        d: *Diag,
    ) Error!void {
        const x = ast.a.items[f.node];
        const argc = ast.b.items[f.node];
        const full = src[span.start..ast.extra.items[x]];
        const dot = std.mem.indexOfScalar(u8, full, '.') orelse unreachable; // the lexer's dot
        if (f.phase == 0) {
            if (std.mem.eql(u8, full[0..dot], "phys")) {
                return d.fail(.X006, span, "`{s}` is a constant, not a function", .{full});
            }
            if (argc > expr.max_plugin_args) {
                return d.fail(
                    .X008,
                    span,
                    "plugin calls take at most {d} arguments, got {d}",
                    .{ expr.max_plugin_args, argc },
                );
            }
        }
        if (f.phase < argc) return c.child(
            f,
            f.phase + 1,
            ast.extra.items[x + 1 + f.phase],
            .always,
        );
        assert(argc <= expr.max_plugin_args);
        const s = try c.slot(&c.plugin_map, full, c.plugins.items.len);
        if (s[1]) {
            const ns = try c.intern(full[0..dot]);
            const func = try c.intern(full[dot + 1 ..]);
            try c.plugins.append(c.gpa, .{ .namespace = ns, .function = func });
        }
        assert(s[0] < c.plugins.items.len);
        _ = try c.emit(.plugin, @intCast(argc), s[0], span);
        try c.finishNode(f, argc, .never, d);
    }

    /// Pops the children's constness; folds the node when all are constant and allowed.
    fn finishNode(c: *Compiler, f: Frame, child_count: usize, fold: Fold, d: *Diag) Error!void {
        assert(c.done.items.len >= child_count);
        const base = c.done.items.len - child_count;
        const all_const = std.mem.allEqual(bool, c.done.items[base..], true);
        c.done.shrinkRetainingCapacity(base);
        if (!all_const or fold == .never) return c.done.append(c.gpa, false);
        const end = c.here();
        assert(f.start < end);
        const span = c.spans.items[end - 1];
        const view: eval.View = .{
            .ops = c.ops.items,
            .spans = c.spans.items,
            .consts = c.consts.items,
            .pool = c.pool.items,
        };
        const code: program.CodeRange = .{ .start = f.start, .end = end };
        const folded = eval.run(view, code, &.{}, Unreachable{}, &c.scratch, d) catch |e| {
            if (e != error.Expr or !f.lazy) return e;
            return c.done.append(c.gpa, false);
        };
        c.ops.shrinkRetainingCapacity(f.start);
        c.spans.shrinkRetainingCapacity(f.start);
        const v: Scalar = if (folded == .str) blk: {
            const name = try c.intern(c.scratch.str(folded.str));
            break :blk .{ .str = .{ .start = name.start, .len = name.len } };
        } else folded;
        try c.leafConst(v, span);
        assert(c.here() == f.start + 1);
    }
};

fn opText(ast: *const Ast, src: []const u8, n: u32) ?[]const u8 {
    assert(n < ast.kind.items.len);
    return switch (ast.kind.items[n]) {
        .str => ast.strLit(n),
        .ident => ast.text(src, n),
        else => null,
    };
}

fn binOp(k: parse.Kind) OpKind {
    return switch (k) {
        .eq => .eq,
        .ne => .ne,
        .lt => .lt,
        .le => .le,
        .gt => .gt,
        .ge => .ge,
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .div => .div,
        .rem => .rem,
        .pow => .pow,
        else => unreachable, // only the arithmetic and comparison kinds reach here
    };
}

test "folding keeps one constant" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var d: Diag = .init(arena.allocator());
    var p = try program.Program.compile(std.testing.allocator, "1 + 2 * 3", .scalar, &d);
    defer p.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), p.ops.len);
}
