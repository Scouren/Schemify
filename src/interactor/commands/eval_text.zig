//! What a text is worth in a cell: an expression or a template read in the scope of a cell's
//! elab state (its own params, then its vars, at their default-context values), and the value's
//! text. The plugins' `eval` (`plugin/bridge/eval.zig`), the docs page and the properties form
//! all read this one scope.
//!
//! Pure reads over a `*const CellState`; results and diagnostics in the caller's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const elab = @import("../../entity/elab/elab.zig");
const expr = @import("../../entity/expr/expr.zig");
const wave = @import("../../entity/wave/wave.zig");

/// Digits of a shown number (`shown`).
const DIGITS = 4;

/// The cell's own params, then its vars, by name, for `Program.bind`.
const Scope = struct {
    st: *const elab.CellState,

    /// The value of `name`; null when the cell has none or it is in error.
    pub fn lookup(c: Scope, name: []const u8) ?expr.Value {
        const st = c.st;
        const g = &st.graph;
        const n = st.names.find(name) orelse return null;
        const ifaces = st.ifaces.items;
        const own: []const elab.Name = if (ifaces.len > 0) ifaces[0].param_name.items else &.{};
        const params = own[0..@min(own.len, g.params)];
        const node = std.mem.indexOfScalar(elab.Name, params, n) orelse blk: {
            const v = std.mem.indexOfScalar(elab.Name, g.var_name.items, n) orelse return null;
            break :blk g.params + v;
        };
        if (node >= g.vals.items.len) return null;
        return g.vals.items[node].value(&st.names);
    }
};

/// Plugin calls go through the host's registry.
const Plugins = struct {
    prog: *const expr.Program,
    funcs: elab.Funcs,

    /// The value of plugin function `slot` on `args`.
    pub fn call(
        c: Plugins,
        slot: u32,
        args: []const expr.Value,
        d: *expr.Diag,
    ) expr.Error!expr.Value {
        assert(slot < c.prog.pluginCount());
        const name = try std.fmt.allocPrint(d.arena, "{f}", .{c.prog.pluginFn(slot)});
        const r = c.funcs.call(name, args) orelse
            return d.fail(.X006, .{}, "plugin function `{s}` is not loaded", .{name});
        return switch (r) {
            .value => |v| v,
            .err => |e| d.fail(e.code, e.span, "{s}", .{e.msg}),
        };
    }
};

/// The value of expression `src` in the scope of `st`, a string's bytes in `a`. `d` says why not.
pub fn eval(
    gpa: Allocator,
    a: Allocator,
    st: *const elab.CellState,
    src: []const u8,
    funcs: elab.Funcs,
    d: *expr.Diag,
) expr.Error!expr.Value {
    assert(src.len < 1 << 32);
    var prog = try expr.Program.compile(gpa, src, .scalar, d);
    defer prog.deinit(gpa);
    const inputs = try a.alloc(expr.Value, prog.identCount());
    try prog.bind(inputs, Scope{ .st = st }, d);
    var scratch = expr.Scratch.init(gpa);
    defer scratch.deinit();
    const v = try prog.evalWith(inputs, Plugins{ .prog = &prog, .funcs = funcs }, &scratch, d);
    return if (v == .str) .{ .str = try a.dupe(u8, v.str) } else v;
}

/// Whether template `src` parses and names only what the cell of `st` has; `d` says why not.
pub fn checkTemplate(
    gpa: Allocator,
    a: Allocator,
    st: *const elab.CellState,
    src: []const u8,
    d: *expr.Diag,
) expr.Error!void {
    assert(src.len < 1 << 32);
    var tmpl = try expr.Template.parse(gpa, src, d);
    defer tmpl.deinit(gpa);
    const inputs = try a.alloc(expr.Value, tmpl.program.identCount());
    try tmpl.program.bind(inputs, Scope{ .st = st }, d);
}

/// `src` without the unit at its end, when only that keeps it from being an expression (`4um` in
/// a field in `m`); null when it is one as it stands, or is none either way.
pub fn withoutUnit(a: Allocator, src: []const u8, unit: []const u8) Allocator.Error!?[]const u8 {
    if (unit.len == 0 or !std.mem.endsWith(u8, src, unit)) return null;
    const bare = std.mem.trimEnd(u8, src[0 .. src.len - unit.len], " ");
    if (bare.len == 0 or try compiles(a, src) or !try compiles(a, bare)) return null;
    assert(bare.len < src.len);
    return bare;
}

fn compiles(a: Allocator, src: []const u8) Allocator.Error!bool {
    var d: expr.Diag = .init(a);
    var prog = expr.Program.compile(a, src, .scalar, &d) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Expr => return false,
    };
    prog.deinit(a);
    return true;
}

/// The canonical text of `v`: a string as it is, a complex as `re+imi`.
pub fn plain(a: Allocator, v: expr.Value) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    switch (v) {
        .int => |i| try expr.num_text.appendInt(&out, a, i),
        .num => |x| try expr.num_text.appendNum(&out, a, x),
        .bool => |b| return if (b) "true" else "false",
        .cnum => |c| {
            try expr.num_text.appendNum(&out, a, c.re);
            if (c.im >= 0.0) try out.append(a, '+');
            try expr.num_text.appendNum(&out, a, c.im);
            try out.append(a, 'i');
        },
        .str => |s| return s,
    }
    assert(out.items.len > 0);
    return out.items;
}

/// Engineering text with the unit glued on (`5.2um`, `20uA`, `15`), anything but a real number in
/// its canonical text; the micro sign is `u` (the bundled font draws ASCII only).
pub fn shown(a: Allocator, v: expr.Value, unit: []const u8) Allocator.Error![]const u8 {
    if (v != .num) {
        const text = try plain(a, v);
        return if (unit.len == 0) text else std.fmt.allocPrint(a, "{s} {s}", .{ text, unit });
    }
    var buf: [wave.si_max]u8 = undefined;
    const text = try std.mem.concat(a, u8, &.{ wave.formatSi(&buf, v.num, DIGITS), unit });
    const at = std.mem.indexOf(u8, text, "\u{b5}") orelse return text;
    assert(at + 2 <= text.len); // the sign is two bytes
    return std.mem.concat(a, u8, &.{ text[0..at], "u", text[at + 2 ..] });
}

const t = std.testing;

const CELL = "schemify 1 shcomp\n\nparam w 4u\nimpl sch schematic\n\nvar k \"2*w\"\n";

test "eval_text: the cell's params and vars, a bad name, 4um in m, a template" {
    const doc = @import("../../entity/doc/doc.zig");
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: std.ArrayList(@import("../../entity/format/format.zig").Diagnostic) = .empty;
    defer diags.deinit(t.allocator);
    var p = try doc.project.Project.init(t.allocator, null, null, 7, &diags);
    defer p.deinit(t.allocator);
    const o = try p.open(t.allocator, "", "a.shcomp", CELL, null, &diags);
    t.allocator.free(o.diags);
    var passes: elab.Passes = .{};
    var st = (try elab.CellState.build(t.allocator, .{
        .project = &p,
        .h = o.handle,
        .funcs = elab.no_funcs,
        .passes = &passes,
    })).?;
    defer st.deinit(t.allocator);

    var d: expr.Diag = .init(a);
    const v = try eval(t.allocator, a, &st, "w + k", elab.no_funcs, &d);
    try t.expectEqualStrings("12um", try shown(a, v, "m"));
    try t.expectEqualStrings("7", try plain(a, try eval(a, a, &st, "3 + 4", elab.no_funcs, &d)));
    try t.expectError(error.Expr, eval(a, a, &st, "2*wunit", elab.no_funcs, &d));
    try t.expectEqual(expr.Code.X004, d.code);
    try t.expectError(error.Expr, eval(a, a, &st, "4q/", elab.no_funcs, &d));

    try t.expectEqualStrings("4u", (try withoutUnit(a, "4um", "m")).?);
    try t.expectEqualStrings("10k", (try withoutUnit(a, "10k Ohm", "Ohm")).?);
    try t.expectEqual(null, try withoutUnit(a, "4m", "m")); // four thousandths, as it stands
    try t.expectEqual(null, try withoutUnit(a, "4qm", "m"));

    try checkTemplate(a, a, &st, "lvt_{k}", &d);
    try t.expectError(error.Expr, checkTemplate(a, a, &st, "{k", &d));
    try t.expectError(error.Expr, checkTemplate(a, a, &st, "{nope}", &d));
}
