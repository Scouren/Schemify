//! The compiled-program table: expression text in, programs with their scope references already
//! resolved out (CSR `ref_start`/`refs`), and the one evaluation step. Split from `values.zig`,
//! which re-exports `Progs`.
//!
//! Invariant: `ref_start.len == code.len + 1` once the first program is pushed, and
//! `code`, `cached`, `konst` stay in step. A bad expression is a `Code.bad` row, never an
//! error; only allocation failure is returned.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const expr = @import("../expr/expr.zig");
const names_mod = @import("names.zig");
const values = @import("values.zig");
const Names = names_mod.Names;
const Ref = values.Ref;
const Val = values.Val;
const Ev = values.Ev;
const Funcs = values.Funcs;
const Code = values.Code;
const Syntax = values.Syntax;
const Evaluated = values.Evaluated;
const no_funcs = values.no_funcs;
const fromValue = values.fromValue;

/// What one program is compiled from: its text, how the text is read, and the `cached` value of the
/// record it came from (the stand-in when a plugin function is missing).
pub const Source = struct {
    text: []const u8,
    syntax: Syntax = .expr,
    cached: ?Val = null,
};

/// The memory and plugin registry one evaluation uses; strings are interned in `names`.
pub const Run = struct {
    gpa: Allocator,
    funcs: Funcs = no_funcs,
    ev: *Ev,
    names: *Names,
};

/// A table of compiled programs with resolved scope references (CSR) and the `cached` value of the
/// record each came from. Rows only append.
pub const Progs = struct {
    code: std.ArrayList(Code) = .empty,
    /// CSR offsets (`programs + 1`) into `refs`; empty before the first push.
    ref_start: std.ArrayList(u32) = .empty,
    refs: std.ArrayList(Ref) = .empty,
    cached: std.ArrayList(?Val) = .empty,
    /// The value of a pure input-free program, computed once at compile.
    konst: std.ArrayList(?Val) = .empty,

    /// Frees every program.
    pub fn deinit(p: *Progs, gpa: Allocator) void {
        assert(p.konst.items.len == p.code.items.len);
        assert(p.cached.items.len == p.code.items.len);
        for (p.code.items) |*c| switch (c.*) {
            .expr => |*x| x.deinit(gpa),
            .tmpl => |*t| t.deinit(gpa),
            .bad => {},
        };
        p.code.deinit(gpa);
        p.ref_start.deinit(gpa);
        p.refs.deinit(gpa);
        p.cached.deinit(gpa);
        p.konst.deinit(gpa);
        p.* = undefined;
    }

    /// Returns the number of programs.
    pub fn len(p: *const Progs) u32 {
        assert(p.konst.items.len == p.code.items.len);
        return @intCast(p.code.items.len);
    }

    /// Compiles `src.text` and resolves its identifiers with `scope.lookup(name) ?Ref`.
    /// Returns the program index. A bad expression is stored as `Code.bad`, never returned.
    pub fn push(
        p: *Progs,
        gpa: Allocator,
        ev: *Ev,
        names: *Names,
        src: Source,
        scope: anytype,
    ) Allocator.Error!u32 {
        try p.reserveOne(gpa);
        const ref0 = p.refs.items.len;
        const code = try p.compile(gpa, ev, names, src, scope);
        assert(p.refs.items.len >= ref0); // compile only appends, or rolls back to ref0
        return p.commit(.{ .gpa = gpa, .ev = ev, .names = names }, code, ref0, src.cached);
    }

    /// Reserves one row in every column, starting the CSR offsets on the first push.
    fn reserveOne(p: *Progs, gpa: Allocator) Allocator.Error!void {
        if (p.ref_start.items.len == 0) try p.ref_start.append(gpa, 0);
        assert(p.code.items.len + 1 == p.ref_start.items.len);
        try p.code.ensureUnusedCapacity(gpa, 1);
        try p.ref_start.ensureUnusedCapacity(gpa, 1);
        try p.cached.ensureUnusedCapacity(gpa, 1);
        try p.konst.ensureUnusedCapacity(gpa, 1);
        assert(p.konst.items.len == p.code.items.len);
    }

    /// Appends compiled `code` (its refs from `ref0` on) and folds a pure input-free
    /// program to its constant.
    fn commit(p: *Progs, run: Run, code: Code, ref0: usize, cached: ?Val) Allocator.Error!u32 {
        assert(ref0 <= p.refs.items.len);
        assert(p.code.items.len + 1 == p.ref_start.items.len);
        const pure = code == .expr and code.expr.pluginCount() == 0;
        const inputs = p.refs.items.len - ref0;
        p.code.appendAssumeCapacity(code);
        p.ref_start.appendAssumeCapacity(@intCast(p.refs.items.len));
        p.cached.appendAssumeCapacity(cached);
        p.konst.appendAssumeCapacity(null);
        const at: u32 = @intCast(p.code.items.len - 1);
        if (pure and inputs == 0) {
            const r = try p.eval(at, &.{}, .{ .gpa = run.gpa, .ev = run.ev, .names = run.names });
            assert(!r.unverified);
            if (!r.val.isErr()) p.konst.items[at] = r.val;
        }
        assert(p.code.items.len + 1 == p.ref_start.items.len);
        return at;
    }

    /// The generic shell: parse (non-generic), then bind through `scope`.
    fn compile(
        p: *Progs,
        gpa: Allocator,
        ev: *Ev,
        names: *Names,
        src: Source,
        scope: anytype,
    ) Allocator.Error!Code {
        var d = ev.diag();
        var code = try parse(gpa, names, src, &d);
        if (code == .bad) return code;
        const prog = program(&code);
        const ref0 = p.refs.items.len;
        const out = try ev.arena.allocator().alloc(expr.Value, prog.identCount());
        var binder: Binder(@TypeOf(scope)) = .{ .scope = scope, .gpa = gpa, .refs = &p.refs };
        prog.bind(out, &binder, &d) catch |e| {
            p.refs.shrinkRetainingCapacity(ref0);
            try replaceBad(gpa, names, e, &d, &code);
        };
        if (binder.oom) return error.OutOfMemory;
        assert(p.refs.items.len >= ref0);
        return code;
    }

    /// Returns the scope references of program `at`.
    pub fn refsOf(p: *const Progs, at: u32) []const Ref {
        assert(at + 1 < p.ref_start.items.len);
        const s = p.ref_start.items[at];
        const e = p.ref_start.items[at + 1];
        assert(s <= e);
        return p.refs.items[s..e];
    }

    /// Evaluates program `at` on `inputs` (one per ref, in ref order).
    pub fn eval(
        p: *const Progs,
        at: u32,
        inputs: []const expr.Value,
        run: Run,
    ) Allocator.Error!Evaluated {
        const gpa = run.gpa;
        const funcs = run.funcs;
        const ev = run.ev;
        const names = run.names;
        assert(at < p.code.items.len);
        assert(inputs.len == p.refsOf(at).len);
        assert(p.konst.items.len == p.code.items.len);
        if (p.konst.items[at]) |v| return .{ .val = v };
        var missing = false;
        var d = ev.diag();
        const result: expr.Error!Val = switch (p.code.items[at]) {
            .bad => |e| return .{ .val = .{ .err = e } },
            .expr => |*prog| blk: {
                const ctx: Plugin = .{ .prog = prog, .funcs = funcs, .missing = &missing };
                const v = prog.evalWith(inputs, ctx, &ev.scratch, &d) catch |e| break :blk e;
                break :blk try fromValue(gpa, names, v);
            },
            .tmpl => |*t| blk: {
                const ctx: Plugin = .{ .prog = &t.program, .funcs = funcs, .missing = &missing };
                ev.text.clearRetainingCapacity();
                const out: expr.TemplateOut = .{ .gpa = gpa, .list = &ev.text };
                t.renderWith(inputs, ctx, &ev.scratch, out, &d) catch |e| break :blk e;
                break :blk .{ .str = try names.intern(gpa, ev.text.items) };
            },
        };
        const val = result catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Expr => {
                if (missing) if (p.cached.items[at]) |c| return .{ .val = c, .unverified = true };
                return .{
                    .val = .{
                        .err = .{
                            .code = d.code,
                            .span = d.span,
                            .msg = try names.intern(gpa, d.msg),
                        },
                    },
                };
            },
        };
        return .{ .val = val };
    }
};

/// Compiles (expression) or parses (template) `src.text`; a syntax error is `Code.bad`.
fn parse(gpa: Allocator, names: *Names, src: Source, d: *expr.Diag) Allocator.Error!Code {
    assert(d.msg.len == 0);
    const code: Code = switch (src.syntax) {
        .expr => .{ .expr = expr.Program.compile(gpa, src.text, .scalar, d) catch |e|
            return bad(gpa, names, e, d) },
        .template => .{ .tmpl = expr.Template.parse(gpa, src.text, d) catch |e|
            return bad(gpa, names, e, d) },
    };
    assert(code != .bad);
    return code;
}

/// The program inside a compiled (not bad) `code`.
fn program(code: *Code) *expr.Program {
    assert(code.* != .bad);
    return switch (code.*) {
        .expr => |*x| x,
        .tmpl => |*t| &t.program,
        .bad => unreachable,
    };
}

/// Frees the compiled `code` and replaces it with the bind error `e`.
fn replaceBad(
    gpa: Allocator,
    names: *Names,
    e: expr.Error,
    d: *const expr.Diag,
    code: *Code,
) Allocator.Error!void {
    assert(code.* != .bad);
    const b = try bad(gpa, names, e, d);
    switch (code.*) {
        .expr => |*x| x.deinit(gpa),
        .tmpl => |*t| t.deinit(gpa),
        .bad => unreachable,
    }
    code.* = b;
    assert(code.* == .bad);
}

fn bad(gpa: Allocator, names: *Names, e: expr.Error, d: *const expr.Diag) Allocator.Error!Code {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    assert(d.msg.len > 0);
    return .{ .bad = .{ .code = d.code, .span = d.span, .msg = try names.intern(gpa, d.msg) } };
}

fn Binder(comptime Scope: type) type {
    return struct {
        scope: Scope,
        gpa: Allocator,
        refs: *std.ArrayList(Ref),
        oom: bool = false,

        pub fn lookup(b: *@This(), name: []const u8) ?expr.Value {
            const r: Ref = b.scope.lookup(name) orelse return null;
            b.refs.append(b.gpa, r) catch {
                b.oom = true;
                return null;
            };
            return .{ .bool = false };
        }
    };
}

const Plugin = struct {
    prog: *const expr.Program,
    funcs: Funcs,
    missing: *bool,

    pub fn call(
        c: Plugin,
        slot: u32,
        args: []const expr.Value,
        d: *expr.Diag,
    ) expr.Error!expr.Value {
        assert(slot < c.prog.pluginCount());
        const f = c.prog.pluginFn(slot);
        const name = try std.fmt.allocPrint(d.arena, "{f}", .{f});
        assert(std.mem.indexOfScalar(u8, name, '.') != null);
        const r = c.funcs.call(name, args) orelse {
            c.missing.* = true;
            return d.fail(.X006, .{}, "plugin function `{s}` is not loaded", .{name});
        };
        return switch (r) {
            .value => |v| v,
            .err => |e| d.fail(e.code, e.span, "{s}", .{e.msg}),
        };
    }
};
