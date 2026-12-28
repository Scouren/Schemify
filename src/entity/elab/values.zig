//! The value type every graph node holds (`Val`), its canonical and `cached` text, the plugin
//! registry and the evaluation scratch. The program table lives in `progs.zig` and is re-exported
//! here.
//!
//! Scope references are resolved once per program: a program's identifiers become `Ref`s into "the
//! params, then the vars" of its scope (`k`, or `VAR | v`). Plugin functions are the one runtime
//! dispatch (`Funcs`, the plugin boundary).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const expr = @import("../expr/expr.zig");
const names_mod = @import("names.zig");
const progs_mod = @import("progs.zig");
const Name = names_mod.Name;
const Names = names_mod.Names;

/// The compiled-program table (`progs.zig`), re-exported where its values live.
pub const Progs = progs_mod.Progs;
/// What one program is compiled from (`Progs.push`).
pub const Source = progs_mod.Source;
/// The memory and plugins one evaluation uses (`Progs.eval`).
pub const Run = progs_mod.Run;

/// A scope reference: param `k` is `k`, var `v` is `VAR | v`.
pub const Ref = u32;
/// Tag bit of a var reference.
pub const VAR: Ref = 1 << 31;
/// "No such index" in optional `u32` columns.
pub const NONE: u32 = std.math.maxInt(u32);

/// An expression error as a value: code, span and the message interned.
pub const XErr = struct {
    code: expr.Code,
    span: expr.Span = .{},
    msg: Name,
};

/// A value as elab stores it.
pub const Val = union(enum) {
    int: i64,
    num: f64,
    bool: bool,
    cnum: expr.Cnum,
    str: Name,
    /// This node's own expression failed (reported as `E008`).
    err: XErr,
    /// A node this one depends on failed; reported there, not here.
    upstream,

    /// Returns whether this is one of the two error states.
    pub fn isErr(v: Val) bool {
        return v == .err or v == .upstream;
    }

    /// Returns the value as an expression input (strings borrow `names` until it grows);
    /// null for the two error states.
    pub fn value(v: Val, names: *const Names) ?expr.Value {
        if (v == .str) assert(v.str < names.len());
        return switch (v) {
            .int => |i| .{ .int = i },
            .num => |x| .{ .num = x },
            .bool => |b| .{ .bool = b },
            .cnum => |c| .{ .cnum = c },
            .str => |s| .{ .str = names.get(s) },
            .err, .upstream => null,
        };
    }

    /// Returns the value as `f64` for gating (`int` promotes); null otherwise.
    pub fn asF64(v: Val) ?f64 {
        const x: ?f64 = switch (v) {
            .int => |i| @floatFromInt(i),
            .num => |x| x,
            else => null,
        };
        if (x) |f| assert(std.math.isFinite(f));
        return x;
    }

    /// The `PartialEq`: floats by value, errors by content.
    pub fn eql(a: Val, b: Val) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .int => |x| x == b.int,
            .num => |x| x == b.num,
            .bool => |x| x == b.bool,
            .cnum => |x| x.re == b.cnum.re and x.im == b.cnum.im,
            .str => |x| x == b.str,
            .err => |x| x.code == b.err.code and x.msg == b.err.msg and
                x.span.start == b.err.span.start and x.span.end == b.err.span.end,
            .upstream => true,
        };
    }

    /// Appends the canonical text. Asserts `v` is not an error state.
    pub fn writeText(
        v: Val,
        gpa: Allocator,
        names: *const Names,
        out: *std.ArrayList(u8),
    ) Allocator.Error!void {
        const start = out.items.len;
        assert(!v.isErr()); // an error has no text
        switch (v) {
            .int => |i| try expr.num_text.appendInt(out, gpa, i),
            .num => |x| try expr.num_text.appendNum(out, gpa, x),
            .bool => |b| try out.appendSlice(gpa, if (b) "true" else "false"),
            .str => |s| try out.appendSlice(gpa, names.get(s)),
            .cnum => |c| {
                try expr.num_text.appendNum(out, gpa, c.re);
                if (c.im >= 0.0) try out.append(gpa, '+');
                try expr.num_text.appendNum(out, gpa, c.im);
                try out.append(gpa, 'i');
            },
            .err, .upstream => unreachable, // an error has no text
        }
        assert(out.items.len > start or v == .str);
    }

    /// Parses a `cached <value>` attribute: a quoted string, `true`/`false`, a number (integral and
    /// below 9e15: `int`), else the text itself.
    pub fn parseCached(gpa: Allocator, names: *Names, text: []const u8) Allocator.Error!Val {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        if (try unquote(gpa, text, &buf)) {
            assert(buf.items.len < text.len); // the quotes went
            return .{ .str = try names.intern(gpa, buf.items) };
        }
        if (std.mem.eql(u8, text, "true")) return .{ .bool = true };
        if (std.mem.eql(u8, text, "false")) return .{ .bool = false };
        const v: Val = switch (expr.num_text.parseNum(text)) {
            .ok => |x| if (x - @trunc(x) == 0 and @abs(x) < 9.0e15)
                .{ .int = @intFromFloat(x) }
            else
                .{ .num = x },
            .err => .{ .str = try names.intern(gpa, text) },
        };
        assert(!v.isErr());
        return v;
    }
};

comptime {
    assert(@sizeOf(Val) == 24);
}

/// What a plugin function call returns: a value (its strings borrowed until the call
/// returns) or its error.
pub const FuncResult = union(enum) {
    value: expr.Value,
    err: struct { code: expr.Code, span: expr.Span = .{}, msg: []const u8 },
};

/// The plugin function registry: `call` returns null when `"ns.f"` is not loaded. Must be pure.
pub const Funcs = struct {
    ctx: ?*anyopaque = null,
    callFn: *const fn (ctx: ?*anyopaque, name: []const u8, args: []const expr.Value) ?FuncResult,

    /// Calls `name` with `args`.
    pub fn call(f: Funcs, name: []const u8, args: []const expr.Value) ?FuncResult {
        assert(name.len > 0);
        assert(args.len <= expr.max_plugin_args);
        return f.callFn(f.ctx, name, args);
    }
};

/// A registry with no plugin functions loaded: every `ns.f(...)` falls back to its record's
/// `cached` value (unverified) or fails with `X006`.
pub const no_funcs: Funcs = .{ .callFn = noCall };

fn noCall(ctx: ?*anyopaque, name: []const u8, args: []const expr.Value) ?FuncResult {
    _ = .{ ctx, args };
    assert(std.mem.indexOfScalar(u8, name, '.') != null);
    return null;
}

/// How a program's text is read.
pub const Syntax = enum(u8) { expr, template };

/// One compiled program.
pub const Code = union(enum) {
    expr: expr.Program,
    tmpl: expr.Template,
    /// Compile error, or `X004` from scope resolution.
    bad: XErr,
};

/// One evaluation's result.
pub const Evaluated = struct {
    val: Val,
    /// A plugin function was missing and the record's `cached` value stands in.
    unverified: bool = false,
};

/// Reusable evaluation memory: expr's scratch, the diagnostics arena and template text.
/// One per owner; not shared between threads.
pub const Ev = struct {
    scratch: expr.Scratch,
    arena: std.heap.ArenaAllocator,
    text: std.ArrayList(u8) = .empty,

    /// Empty scratch over `gpa`.
    pub fn init(gpa: Allocator) Ev {
        return .{ .scratch = .init(gpa), .arena = .init(gpa) };
    }

    /// Frees everything.
    pub fn deinit(e: *Ev, gpa: Allocator) void {
        e.scratch.deinit();
        e.arena.deinit();
        e.text.deinit(gpa);
        e.* = undefined;
    }

    /// A fresh diagnostics sink; resets the arena (earlier diagnostics die).
    pub fn diag(e: *Ev) expr.Diag {
        _ = e.arena.reset(.retain_capacity);
        return .init(e.arena.allocator());
    }
};

/// Copies an evaluation result out of the scratch it borrows.
pub fn fromValue(gpa: Allocator, names: *Names, v: expr.Value) Allocator.Error!Val {
    const out: Val = switch (v) {
        .int => |i| .{ .int = i },
        .num => |x| .{ .num = x },
        .bool => |b| .{ .bool = b },
        .cnum => |c| .{ .cnum = c },
        .str => |s| .{ .str = try names.intern(gpa, s) },
    };
    assert(!out.isErr());
    if (out == .num) assert(!std.math.isNan(out.num)); // expr values are never NaN
    return out;
}

/// Appends the `cached` text of `v`: canonical text, a string quoted with the escapes. Asserts `v`
/// is neither an error state nor a `cnum`.
pub fn cachedText(
    v: Val,
    gpa: Allocator,
    names: *const Names,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    const start = out.items.len;
    switch (v) {
        .str => |s| {
            const text = names.get(s);
            // At most two bytes per byte, plus the quotes.
            try out.ensureUnusedCapacity(gpa, 2 * text.len + 2);
            out.appendAssumeCapacity('"');
            for (text) |c| switch (c) {
                '"' => out.appendSliceAssumeCapacity("\\\""),
                '\\' => out.appendSliceAssumeCapacity("\\\\"),
                '\n' => out.appendSliceAssumeCapacity("\\n"),
                '\t' => out.appendSliceAssumeCapacity("\\t"),
                else => out.appendAssumeCapacity(c),
            };
            out.appendAssumeCapacity('"');
            assert(out.items.len <= start + 2 * text.len + 2);
        },
        .cnum => unreachable, // a cnum is not cached
        else => try v.writeText(gpa, names, out),
    }
    assert(out.items.len > start);
}

/// Writes the unquoted text of a quoted `cached` string into `out`; false when `t` is not one.
fn unquote(gpa: Allocator, t: []const u8, out: *std.ArrayList(u8)) Allocator.Error!bool {
    if (t.len < 2 or t[0] != '"' or t[t.len - 1] != '"') return false;
    const body = t[1 .. t.len - 1];
    assert(out.items.len == 0);
    try out.ensureUnusedCapacity(gpa, body.len); // an escape only shrinks the text
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        if (body[i] != '\\') {
            out.appendAssumeCapacity(body[i]);
            continue;
        }
        i += 1;
        if (i == body.len) return false;
        switch (body[i]) {
            'n' => out.appendAssumeCapacity('\n'),
            't' => out.appendAssumeCapacity('\t'),
            '"', '\\' => out.appendAssumeCapacity(body[i]),
            else => return false,
        }
    }
    assert(out.items.len <= body.len);
    return true;
}

const testing = std.testing;

const TestScope = struct {
    pub fn lookup(_: TestScope, name: []const u8) ?Ref {
        if (std.mem.eql(u8, name, "w")) return 0;
        if (std.mem.eql(u8, name, "k")) return VAR | 2;
        return null;
    }
};

const Fix = struct {
    names: Names = .{},
    progs: Progs = .{},
    ev: Ev,

    fn init() Fix {
        return .{ .ev = .init(testing.allocator) };
    }
    fn deinit(f: *Fix) void {
        f.names.deinit(testing.allocator);
        f.progs.deinit(testing.allocator);
        f.ev.deinit(testing.allocator);
    }
    fn push(f: *Fix, text: []const u8, syntax: Syntax, cached: ?Val) !u32 {
        const src: Source = .{ .text = text, .syntax = syntax, .cached = cached };
        return f.progs.push(testing.allocator, &f.ev, &f.names, src, TestScope{});
    }
    fn eval(f: *Fix, at: u32, inputs: []const expr.Value, funcs: Funcs) !Evaluated {
        const run: Run = .{
            .gpa = testing.allocator,
            .funcs = funcs,
            .ev = &f.ev,
            .names = &f.names,
        };
        return f.progs.eval(at, inputs, run);
    }
};

test "programs resolve scope once and report unknowns" {
    var f: Fix = .init();
    defer f.deinit();
    const a = try f.push("2*w + k", .expr, null);
    const b = try f.push("w + nope", .expr, null);
    const c = try f.push("M{w}", .template, null);
    const d = try f.push("1 +", .expr, null);
    try testing.expectEqualSlices(Ref, &.{ 0, VAR | 2 }, f.progs.refsOf(a));
    try testing.expectEqual(expr.Code.X004, f.progs.code.items[b].bad.code);
    try testing.expectEqual(@as(usize, 0), f.progs.refsOf(b).len);
    try testing.expectEqualSlices(Ref, &.{0}, f.progs.refsOf(c));
    try testing.expectEqual(expr.Code.X009, f.progs.code.items[d].bad.code);
    const r = try f.eval(a, &.{ .{ .num = 0.5 }, .{ .int = 1 } }, no_funcs);
    try testing.expect(r.val.eql(.{ .num = 2.0 }));
    try testing.expect(!r.unverified);
    const r2 = try f.eval(c, &.{.{ .int = 3 }}, no_funcs);
    try testing.expectEqualStrings("M3", f.names.get(r2.val.str));
}

fn loadedWidth(ctx: ?*anyopaque, name: []const u8, args: []const expr.Value) ?FuncResult {
    _ = ctx;
    assert(std.mem.eql(u8, name, "gmid.width"));
    return .{ .value = .{ .num = args[0].num * 3.0 } };
}

test "missing plugin uses cached value and flags it" {
    var f: Fix = .init();
    defer f.deinit();
    const with = try f.push("gmid.width(w)", .expr, .{ .num = 2.5 });
    const without = try f.push("gmid.width(w)", .expr, null);
    const inputs = [_]expr.Value{.{ .num = 1.0 }};
    const r = try f.eval(with, &inputs, no_funcs);
    try testing.expect(r.val.eql(.{ .num = 2.5 }));
    try testing.expect(r.unverified);
    const r2 = try f.eval(without, &inputs, no_funcs);
    try testing.expectEqual(expr.Code.X006, r2.val.err.code);
    try testing.expect(!r2.unverified);
    const r3 = try f.eval(with, &inputs, .{ .callFn = loadedWidth });
    try testing.expect(r3.val.eql(.{ .num = 3.0 }));
    try testing.expect(!r3.unverified);
}

fn corner(ctx: ?*anyopaque, name: []const u8, args: []const expr.Value) ?FuncResult {
    _ = .{ ctx, args };
    assert(std.mem.eql(u8, name, "pdk.corner"));
    return .{ .value = .{ .str = "12" } };
}

test "plugin strings are owned and cached quoted" {
    const gpa = testing.allocator;
    var f: Fix = .init();
    defer f.deinit();
    const a = try f.push("pdk.corner(w) + \"!\"", .expr, null);
    const inputs = [_]expr.Value{.{ .num = 1.0 }};
    const r = try f.eval(a, &inputs, .{ .callFn = corner });
    try testing.expectEqualStrings("12!", f.names.get(r.val.str));
    try testing.expect(!r.unverified);
    const odd: Val = .{ .str = try f.names.intern(gpa, "12 \"x\"\\\n") };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try cachedText(odd, gpa, &f.names, &text);
    try testing.expectEqualStrings("\"12 \\\"x\\\"\\\\\\n\"", text.items);
    try testing.expect((try Val.parseCached(gpa, &f.names, text.items)).eql(odd));
    const twelve = try Val.parseCached(gpa, &f.names, "\"12\"");
    try testing.expectEqualStrings("12", f.names.get(twelve.str));
    try testing.expect((try Val.parseCached(gpa, &f.names, "12")).eql(.{ .int = 12 }));
    const c = try Val.parseCached(gpa, &f.names, "\"tt\"");
    const b = try f.push("pdk.corner(w)", .expr, c);
    const r2 = try f.eval(b, &inputs, no_funcs);
    try testing.expectEqualStrings("tt", f.names.get(r2.val.str));
    try testing.expect(r2.unverified);
}

test "cached text parses by shape and canonical text round trips" {
    const gpa = testing.allocator;
    var names: Names = .{};
    defer names.deinit(gpa);
    try testing.expect((try Val.parseCached(gpa, &names, "2")).eql(.{ .int = 2 }));
    try testing.expect((try Val.parseCached(gpa, &names, "2.5u")).eql(.{ .num = 2.5e-6 }));
    try testing.expect((try Val.parseCached(gpa, &names, "true")).eql(.{ .bool = true }));
    const nfet = try Val.parseCached(gpa, &names, "nfet");
    try testing.expectEqualStrings("nfet", names.get(nfet.str));
    var s: std.ArrayList(u8) = .empty;
    defer s.deinit(gpa);
    try (Val{ .num = 2.5e-12 }).writeText(gpa, &names, &s);
    try testing.expectEqualStrings("2.5e-12", s.items);
}
