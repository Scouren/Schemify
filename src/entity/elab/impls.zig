//! Impl selection and leaf impl rows: a cell and an instance path in, the selected impl, its
//! `Impls` row with the dialect's template and `body` lines, and a component's `code` lines out;
//! `E013`, `E031`, `E008` (template errors) on the way.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const expr = @import("../expr/expr.zig");
const names_mod = @import("names.zig");
const values = @import("values.zig");
const violations = @import("violations.zig");
const tables = @import("tables.zig");
const prepare = @import("prepare.zig");
const bench = @import("bench.zig");
const port_lines = @import("port_lines.zig");
const Name = names_mod.Name;
const NO_NAME = names_mod.NONE;
const NONE = values.NONE;
const Elaborator = prepare.Elaborator;

fn byName(e: *const Elaborator, c: u32, name: []const u8) ?u32 {
    assert(c < e.out.cells.items.len);
    for (e.out.cells.items[c].impl_name.items, 0..) |n, k| {
        if (std.mem.eql(u8, e.out.names.get(n), name)) return @intCast(k);
    }
    return null;
}

/// Impl selection for the instance at `path` of cell `c`: an `inst` rule, a `cell` rule, the first
/// `order` name the cell has, else its default. `E031` for a rule naming an impl the cell lacks,
/// `E013` when nothing is selectable.
pub fn select(e: *Elaborator, path: []const u8, c: u32) Allocator.Error!?u32 {
    assert(c < e.out.cells.items.len);
    var finding: ?struct { []const u8, []const u8 } = null;
    var chosen: ?u32 = null;
    if (e.config.inst_by_path.get(path)) |r| {
        const rule = &e.config.inst.items[r];
        rule.hit = true;
        if (byName(e, c, rule.imp)) |k| chosen = k else finding = .{ rule.imp, "inst" };
    }
    const f = &e.out.cells.items[c];
    if (chosen) |k| assert(k < f.impl_name.items.len);
    if (chosen == null) for (e.config.cell.items) |rule| {
        if (rule.row != f.row) continue;
        if (byName(e, c, rule.imp)) |k| chosen = k else if (finding == null) {
            finding = .{ rule.imp, "cell" };
        }
        break;
    };
    if (chosen == null) for (e.config.order.items) |imp| {
        if (byName(e, c, imp)) |k| {
            chosen = k;
            break;
        }
    };
    if (chosen == null and f.default_impl != NONE) chosen = f.default_impl;
    if (finding) |fd| {
        const p = if (std.mem.eql(u8, fd[1], "inst")) try e.intern(path) else NO_NAME;
        try e.push(
            .{
                .code = .E031,
                .cell = f.cell,
                .path = p,
                .param = try e.intern(fd[0]),
            },
            "config `{s}` rule names impl `{s}`, which the cell lacks",
            .{ fd[1], fd[0] },
        );
    }
    if (chosen == null) {
        try e.viol.append(
            e.gpa,
            .{
                .code = .E013,
                .cell = f.cell,
                .detail = try e.intern("the cell has no selectable impl"),
            },
        );
    }
    if (chosen) |k| assert(k < f.impl_name.items.len);
    return chosen;
}

fn implKey(c: u32, k: u32) u64 {
    return (@as(u64, c) << 32) | k;
}

/// The leaf impl row for (cell `c`, impl `k`), checking dialect support (`E013`) and the
/// template (`E008`). Memoized.
pub fn leafImpl(e: *Elaborator, c: u32, k: u32) Allocator.Error!?u32 {
    const f = &e.out.cells.items[c];
    assert(k < f.impl_name.items.len);
    if (e.impl_ids.get(implKey(c, k))) |id| return if (id == NONE) null else id;
    const d = e.req.dialect;
    const lang = e.out.names.get(f.impl_lang.items[k]);
    const template = findTemplate(e, c, k, d);
    if (template == null and !tables.hasDefaultTemplate(lang, d)) {
        const imp = f.impl_name.items[k];
        try e.push(
            .{ .code = .E013, .cell = f.cell, .param = imp },
            "impl `{s}` ({s}) has no format for {s}",
            .{ e.out.names.get(imp), lang, d.asStr() },
        );
        try e.impl_ids.put(e.gpa, implKey(c, k), NONE);
        return null;
    }
    if (template) |t| if (try templateError(e, c, k, e.out.names.get(t))) |detail| {
        try e.viol.append(
            e.gpa,
            .{
                .code = .E008,
                .cell = f.cell,
                .param = f.impl_name.items[k],
                .detail = detail,
            },
        );
    };
    const ports: port_lines.Model = .{
        .doc = e.data.items[c].doc,
        .iface = f,
        .impl = k,
        .template = template orelse NO_NAME,
        .dialect = d,
    };
    if (try port_lines.finding(e.gpa, ports, &e.out.names)) |v| try e.viol.append(e.gpa, v);
    const id = try pushImpl(e, c, k, template orelse NO_NAME);
    try e.impl_ids.put(e.gpa, implKey(c, k), id);
    assert(id < e.out.impls.cell.items.len);
    return id;
}

fn findTemplate(e: *const Elaborator, c: u32, k: u32, d: tables.Dialect) ?Name {
    assert(c < e.out.cells.items.len);
    const f = &e.out.cells.items[c];
    const fs = f.fmt_start.items;
    assert(k + 1 < fs.len); // CSR: impls + 1 starts
    for (d.formatWords()) |word| {
        for (fs[k]..fs[k + 1]) |j| {
            if (std.mem.eql(
                u8,
                e.out.names.get(f.fmt_dialect.items[j]),
                word,
            )) return f.fmt_template.items[j];
        }
    }
    return null;
}

fn pushImpl(e: *Elaborator, c: u32, k: u32, template: Name) Allocator.Error!u32 {
    const im = &e.out.impls;
    assert(c < e.out.cells.items.len);
    const id: u32 = @intCast(im.cell.items.len);
    try im.cell.append(e.gpa, c);
    try im.index.append(e.gpa, k);
    try im.template.append(e.gpa, template);
    try pushBody(e, c, k);
    assert(im.template.items.len == im.cell.items.len);
    return id;
}

/// The `Impls` row carrying the body of cell `c`'s schematic impl, `NONE` when no
/// schematic impl has one. Memoized like leaf rows.
pub fn defBody(e: *Elaborator, c: u32) Allocator.Error!u32 {
    const f = &e.out.cells.items[c];
    const d = e.data.items[c].doc;
    const n = &e.out.names;
    const k: u32 = for (0..f.impl_name.items.len) |k| {
        if (!std.mem.eql(u8, n.get(f.impl_lang.items[k]), "schematic")) continue;
        if (bodyRow(d, n.get(f.impl_name.items[k])) != null) break @intCast(k);
    } else return NONE;
    assert(k < f.impl_name.items.len);
    if (e.impl_ids.get(implKey(c, k))) |id| return id;
    const id = try pushImpl(e, c, k, NO_NAME);
    try e.impl_ids.put(e.gpa, implKey(c, k), id);
    assert(id < e.out.impls.cell.items.len);
    return id;
}

fn bodyRow(d: anytype, name: []const u8) ?usize {
    for (d.bodies.items(
        .fields,
    ), 0..) |fl, r| if (std.mem.eql(u8, d.strings.get(fl[0]), name)) return r;
    return null;
}

/// Closes the next `Defs` row's range of `Defs.code` with cell `ci`'s `code` lines for the
/// dialect (only a `.shcomp` contributes).
pub fn pushDefCode(e: *Elaborator, ci: u32) Allocator.Error!void {
    const defs = &e.out.defs;
    assert(defs.code_start.items.len == defs.cell.items.len);
    assert(ci < e.data.items.len);
    const d = e.data.items[ci].doc;
    if (d.kind == .shcomp) {
        var rows: std.ArrayList(usize) = .empty;
        defer rows.deinit(e.gpa);
        try bench.codeRows(e, d, e.out.cells.items[ci].cell, &rows);
        for (rows.items) |r| {
            const span = d.codes.items(.verbatim)[r];
            for (d.pool.lines.items[span.start..span.end()]) |l| {
                const line = try bench.expandVars(e, e.out.cells.items[ci].cell, d.strings.get(l));
                try defs.code.append(e.gpa, line);
            }
        }
    }
    try defs.code_start.append(e.gpa, @intCast(defs.code.items.len));
    assert(defs.code_start.items.len == defs.cell.items.len + 1);
}

/// Why impl `k` of cell `c` cannot render template `src`: its parse error, or the first
/// identifier no builtin, pin or param provides. Null when every row can render.
fn templateError(e: *Elaborator, c: u32, k: u32, src: []const u8) Allocator.Error!?Name {
    assert(c < e.out.cells.items.len);
    assert(k < e.out.cells.items[c].impl_name.items.len);
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    var d = expr.Diag.init(arena.allocator());
    var t = expr.Template.parse(e.gpa, src, &d) catch |er| switch (er) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Expr => return try violationsFmt(e, "{f}", .{d}),
    };
    defer t.deinit(e.gpa);
    assert(t.program.mode == .scalar);
    const f = &e.out.cells.items[c];
    const n = &e.out.names;
    for (0..t.program.identCount()) |i| {
        const id = t.program.identName(i);
        const builtins = [_][]const u8{ "name", "cell", "pins", "in_pins", "out_pins", "params" };
        const builtin = for (builtins) |b| {
            if (std.mem.eql(u8, b, id)) break true;
        } else false;
        if (builtin) continue;
        const param = for (f.param_name.items) |p| {
            if (std.mem.eql(u8, n.get(p), id)) break true;
        } else false;
        const pin = for (f.pin_name.items) |p| {
            const pt = n.get(p);
            const base = pt[0 .. std.mem.indexOfScalar(u8, pt, '[') orelse pt.len];
            if (std.mem.eql(u8, base, id)) break true;
        } else false;
        const ok = if (std.mem.eql(u8, id, "model"))
            f.impl_model.items[k] != NO_NAME or param or pin
        else if (std.mem.eql(u8, id, "file"))
            f.impl_file.items[k] != NO_NAME
        else
            pin or param;
        if (!ok) return try violationsFmt(
            e,
            "X004: unknown identifier `{s}` in the template",
            .{id},
        );
    }
    return null;
}

fn violationsFmt(e: *Elaborator, comptime fmt: []const u8, args: anytype) Allocator.Error!Name {
    return violations.fmt(e.gpa, &e.out.names, fmt, args);
}

/// Appends impl `k`'s `body` lines of cell `c` (`${}` expanded) and closes its range.
fn pushBody(e: *Elaborator, c: u32, k: u32) Allocator.Error!void {
    const im = &e.out.impls;
    assert(im.body_start.items.len == im.cell.items.len);
    assert(k < e.out.cells.items[c].impl_name.items.len);
    const d = e.data.items[c].doc;
    const f = &e.out.cells.items[c];
    if (bodyRow(d, e.out.names.get(f.impl_name.items[k]))) |r| {
        const span = d.bodies.items(.verbatim)[r];
        for (d.pool.lines.items[span.start..span.end()]) |l| {
            try im.body.append(e.gpa, try bench.expandVars(e, f.cell, d.strings.get(l)));
        }
    }
    try im.body_start.append(e.gpa, @intCast(im.body.items.len));
    assert(im.body_start.items.len == im.cell.items.len + 1);
}
