//! The bench top in, its header data (`Bench`) out: bench vars after corner `set` and overrides,
//! corner lines with `${NAME}` expanded (`E034`), evaluated `temp`, and the dialect's code blocks
//! (`E033` for `.control` where nothing runs it). Nothing is executed.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const expr = @import("../expr/expr.zig");
const names_mod = @import("names.zig");
const values = @import("values.zig");
const violations = @import("violations.zig");
const eval = @import("eval.zig");
const tables = @import("tables.zig");
const prepare = @import("prepare.zig");
const Name = names_mod.Name;
const Elaborator = prepare.Elaborator;

/// Bound on nested `${NAME}` expansion; deeper (or cyclic) definitions are `E034`.
const EXPAND_DEPTH_MAX = 16;

/// The header data of bench `d` (the top, cell 0) under corner row `corner`, into
/// `e.out.bench`.
pub fn benchLines(e: *Elaborator, d: *const doc.Document, corner: ?usize) Allocator.Error!void {
    const gpa = e.gpa;
    const b = &e.out.bench;
    try vars(e);
    try b.corner_start.append(gpa, 0);
    if (corner) |r| {
        const span = d.corners.items(.attrs)[r];
        for (span.start..span.end()) |a| try cornerLine(e, d, @intCast(a));
    }
    var rows: std.ArrayList(usize) = .empty;
    defer rows.deinit(gpa);
    const top = e.out.cells.items[0].cell;
    try codeRows(e, d, top, &rows);
    try b.code_start.append(gpa, 0);
    for (rows.items) |r| {
        const f = d.codes.items(.fields)[r];
        try b.code_name.append(gpa, try e.intern(d.strings.get(f[0])));
        try b.code_lang.append(gpa, try e.intern(d.strings.get(f[1])));
        const span = d.codes.items(.verbatim)[r];
        for (d.pool.lines.items[span.start..span.end()]) |l| try b.code_lines.append(
            gpa,
            try expandVars(e, top, d.strings.get(l)),
        );
        try b.code_start.append(gpa, @intCast(b.code_lines.items.len));
    }
    assert(b.corner_start.items.len == b.corner_kind.items.len + 1);
    assert(b.code_start.items.len == b.code_name.items.len + 1);
}

/// Bench vars: the top graph's own nodes in the default context, sorted by name.
fn vars(e: *Elaborator) Allocator.Error!void {
    const gpa = e.gpa;
    const g = &e.data.items[0].graph;
    var vals: std.ArrayList(values.Val) = .empty;
    defer vals.deinit(gpa);
    var unv: std.ArrayList(bool) = .empty;
    defer unv.deinit(gpa);
    try eval.evalOwn(g, e.env(), &e.work, .{ .vals = &vals, .unv = &unv });
    var rows: std.ArrayList(names_mod.NameTag) = .empty;
    defer rows.deinit(gpa);
    var texts: std.ArrayList(Name) = .empty;
    defer texts.deinit(gpa);
    var t: std.ArrayList(u8) = .empty;
    defer t.deinit(gpa);
    for (0..g.vars) |v| {
        const val = vals.items[g.params + v];
        if (val.isErr()) continue;
        t.clearRetainingCapacity();
        try val.writeText(gpa, &e.out.names, &t);
        try rows.append(gpa, .{ .name = g.var_name.items[v], .tag = @intCast(texts.items.len) });
        try texts.append(gpa, try e.intern(t.items));
    }
    assert(rows.items.len == texts.items.len);
    e.out.names.sortByText(rows.items);
    for (rows.items) |r| {
        try e.out.bench.var_name.append(gpa, r.name);
        try e.out.bench.var_text.append(gpa, texts.items[r.tag]);
    }
    assert(e.out.bench.var_name.items.len == e.out.bench.var_text.items.len);
}

fn cornerLine(e: *Elaborator, d: *const doc.Document, a: u32) Allocator.Error!void {
    const gpa = e.gpa;
    const b = &e.out.bench;
    const s = &d.strings;
    assert(a < d.pool.attr_key.items.len);
    assert(b.corner_start.items.len == b.corner_kind.items.len + 1);
    const key = s.get(d.pool.attr_key.items[a]);
    const v = d.pool.values(a);
    const kind: tables.CornerLine = std.meta.stringToEnum(tables.CornerLine, key) orelse return;
    if (kind == .temp) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var dg = expr.Diag.init(arena.allocator());
        const text = evalInBench(e, arena.allocator(), s.get(v[0]), &dg) catch |er| switch (er) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Expr => {
                const row: violations.Violation = .{
                    .code = .E008,
                    .cell = e.out.cells.items[0].cell,
                    .param = try e.intern("temp"),
                };
                return e.push(row, "{s}: {s}", .{ dg.code.asStr(), dg.msg });
            },
        };
        try b.corner_args.append(gpa, try e.intern(text));
        try b.corner_project.append(gpa, false);
    } else {
        var from_project = false;
        for (v, 0..) |x, j| {
            const raw = s.get(x);
            if (j == 0) {
                from_project = projectVar(e, raw);
                try b.corner_args.append(gpa, try expandVars(e, e.out.cells.items[0].cell, raw));
            } else try b.corner_args.append(gpa, try e.intern(raw));
        }
        try b.corner_project.append(gpa, from_project);
    }
    try b.corner_kind.append(gpa, kind);
    try b.corner_start.append(gpa, @intCast(b.corner_args.items.len));
}

/// Whether `raw` starts with `${NAME}` naming a project `set` entry.
fn projectVar(e: *const Elaborator, raw: []const u8) bool {
    if (!std.mem.startsWith(u8, raw, "${")) return false;
    const end = std.mem.indexOfScalar(u8, raw[2..], '}') orelse return false;
    const name = raw[2..][0..end];
    for (e.project.manifest.sets) |a| if (std.mem.eql(u8, a.name, name)) return true;
    return false;
}

/// Rows of `d`'s `code` table the dialect takes, sorted by name, into `out`. A block holding
/// `.control` is left out for xyce, hspice and ltspice and reported as `E033` on `cell`.
pub fn codeRows(
    e: *Elaborator,
    d: *const doc.Document,
    cell: Name,
    out: *std.ArrayList(usize),
) Allocator.Error!void {
    const gpa = e.gpa;
    const s = &d.strings;
    const f = d.codes.items(.fields);
    var rows: std.ArrayList(usize) = .empty;
    defer rows.deinit(gpa);
    for (f, 0..) |x, r| if (e.req.dialect.takesCode(s.get(x[1]))) try rows.append(gpa, r);
    assert(rows.items.len <= f.len);
    std.mem.sort(usize, rows.items, d, struct {
        fn less(dd: *const doc.Document, a: usize, b: usize) bool {
            const ff = dd.codes.items(.fields);
            return std.mem.order(u8, dd.strings.get(ff[a][0]), dd.strings.get(ff[b][0])) == .lt;
        }
    }.less);
    const dl = e.req.dialect;
    for (rows.items) |r| {
        const control = (dl == .xyce or dl == .hspice or dl == .ltspice) and hasControl(d, r);
        if (!control) {
            try out.append(gpa, r);
            continue;
        }
        const row: violations.Violation = .{
            .code = .E033,
            .cell = cell,
            .param = try e.intern(s.get(f[r][0])),
        };
        try e.push(row, "{s} has no .control blocks", .{dl.asStr()});
    }
    assert(out.items.len <= f.len);
}

fn hasControl(d: *const doc.Document, r: usize) bool {
    assert(r < d.codes.len);
    const span = d.codes.items(.verbatim)[r];
    for (d.pool.lines.items[span.start..span.end()]) |l| {
        const t = std.mem.trimStart(u8, d.strings.get(l), " \t\r\n");
        if (t.len >= 8 and std.ascii.eqlIgnoreCase(t[0..8], ".control")) return true;
    }
    return false;
}

/// Expands `${NAME}` in `text` (project `set` entries, then `Request.env`; `$$` is `$`) and
/// interns the result; an undefined or unclosed name is `E034` on `cell`, text kept.
pub fn expandVars(e: *Elaborator, cell: Name, text: []const u8) Allocator.Error!Name {
    if (std.mem.indexOfScalar(u8, text, '$') == null) return e.intern(text);
    assert(text.len > 0);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(e.gpa);
    const look: Lookup = .{ .sets = e.project.manifest.sets, .env = e.req.env };
    if (try expandDollars(e.gpa, text, look, 0, &out)) |bad| {
        const row: violations.Violation = .{
            .code = .E034,
            .cell = cell,
            .param = try e.intern(bad),
        };
        try e.push(row, "`${{{s}}}` is not defined or expands cyclically", .{bad});
        return e.intern(text);
    }
    return e.intern(out.items);
}

/// Where `${NAME}` values come from: project `set` entries, then the environment.
pub const Lookup = struct {
    sets: []const doc.Assignment,
    env: []const doc.Assignment,

    fn get(l: Lookup, name: []const u8) ?[]const u8 {
        for (l.sets) |a| if (std.mem.eql(u8, a.name, name)) return a.value;
        for (l.env) |a| if (std.mem.eql(u8, a.name, name)) return a.value;
        return null;
    }
};

/// `${NAME}` expansion of `text` appended to `out`, recursively expanding the values it
/// substitutes. Returns null, or the failing text: the first undefined name, an unclosed `${...`
/// tail, or the name at which nesting passes `EXPAND_DEPTH_MAX`. Recursion is bounded by that
/// constant (16), not by the input.
// tidy: allow-fn(recursion) the depth is bounded by the constant EXPAND_DEPTH_MAX = 16, not
// by the input
fn expandDollars(
    gpa: Allocator,
    text: []const u8,
    look: Lookup,
    depth: u8,
    out: *std.ArrayList(u8),
) Allocator.Error!?[]const u8 {
    assert(depth <= EXPAND_DEPTH_MAX);
    var rest = text;
    while (std.mem.indexOfScalar(u8, rest, '$')) |at| {
        try out.appendSlice(gpa, rest[0..at]);
        const tail = rest[at..];
        if (std.mem.startsWith(u8, tail, "$$")) {
            try out.append(gpa, '$');
            rest = tail[2..];
        } else if (std.mem.startsWith(u8, tail, "${")) {
            const after = tail[2..];
            const end = std.mem.indexOfScalar(u8, after, '}') orelse return tail;
            const name = after[0..end];
            const value = look.get(name) orelse return name;
            if (depth >= EXPAND_DEPTH_MAX) return name;
            if (try expandDollars(gpa, value, look, depth + 1, out)) |bad| return bad;
            rest = after[end + 1 ..];
        } else {
            try out.append(gpa, '$');
            rest = tail[1..];
        }
    }
    assert(rest.len <= text.len);
    try out.appendSlice(gpa, rest);
    return null;
}

/// Evaluates a corner `temp` expression with the bench vars (read back with the cached
/// shapes) in scope; the canonical text in `arena`.
fn evalInBench(
    e: *Elaborator,
    arena: Allocator,
    text: []const u8,
    d: *expr.Diag,
) expr.Error![]const u8 {
    var p = try expr.Program.compile(e.gpa, text, .scalar, d);
    defer p.deinit(e.gpa);
    const b = &e.out.bench;
    assert(b.var_name.items.len == b.var_text.items.len);
    const vals = try arena.alloc(values.Val, b.var_text.items.len);
    for (vals, b.var_text.items) |*v, t| v.* = try values.Val.parseCached(
        e.gpa,
        &e.out.names,
        e.out.names.get(t),
    );
    const Ctx = struct {
        e: *Elaborator,
        vals: []const values.Val,
        pub fn lookup(c: @This(), n: []const u8) ?expr.Value {
            const vn = c.e.out.bench.var_name.items;
            for (vn, 0..) |v, i| if (std.mem.eql(
                u8,
                c.e.out.names.get(v),
                n,
            )) return c.vals[i].value(&c.e.out.names);
            return null;
        }
    };
    const inputs = try arena.alloc(expr.Value, p.identCount());
    try p.bind(inputs, Ctx{ .e = e, .vals = vals }, d);
    var scratch = expr.Scratch.init(e.gpa);
    defer scratch.deinit();
    const v = try p.eval(inputs, &scratch, d);
    var out: std.ArrayList(u8) = .empty;
    try (try values.fromValue(e.gpa, &e.out.names, v)).writeText(arena, &e.out.names, &out);
    return out.items;
}

test "expand dollars follows the spec" {
    const gpa = std.testing.allocator;
    const sets = [_]doc.Assignment{
        .{ .name = "A", .value = "a" },
        .{ .name = "ROOT", .value = "/pdk" },
        .{ .name = "LIB", .value = "${ROOT}/lib" },
        .{ .name = "X", .value = "${Y}" },
        .{ .name = "Y", .value = "${X}" },
    };
    const look: Lookup = .{ .sets = &sets, .env = &.{} };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const cases = [_]struct { []const u8, ?[]const u8, []const u8 }{
        .{ "plain", null, "plain" },
        .{ "$$A ${A} $A", null, "$A a $A" },
        .{ "${LIB}/models", null, "/pdk/lib/models" },
        .{ "${NOPE}", "NOPE", "" },
        .{ "x ${A", "${A", "" },
    };
    for (cases) |c| {
        out.clearRetainingCapacity();
        const bad = try expandDollars(gpa, c[0], look, 0, &out);
        if (c[1]) |want| try std.testing.expectEqualStrings(want, bad.?) else {
            try std.testing.expectEqual(@as(?[]const u8, null), bad);
            try std.testing.expectEqualStrings(c[2], out.items);
        }
    }
    out.clearRetainingCapacity();
    try std.testing.expect(try expandDollars(gpa, "${X}", look, 0, &out) != null);
    comptime assert(EXPAND_DEPTH_MAX > 2);
}
