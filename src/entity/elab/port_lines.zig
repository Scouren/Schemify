//! One model of a cell in, what its instance line passes, whether its ports agree (`W040`) out.
//!
//! The symbol's pins are the definition of a cell's ports. What a model gets is decided by its
//! instance line: all pins in symbol order, inherited ones last, or what a `format` line names. So
//! the ports are compared with that line, not with the pins. Only a model written in the cell
//! (`body`) is read: elaboration reads no files.

// tidy: allow-file(allocation-in-loop) one line of one model, in an arena of its own

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const expr = @import("../expr/expr.zig");
const names_mod = @import("names.zig");
const cells = @import("cells.zig");
const iface_mod = @import("iface.zig");
const port_match = @import("port_match.zig");
const ports_mod = @import("ports.zig");
const tables = @import("tables.zig");
const violations = @import("violations.zig");
const Iface = iface_mod.Iface;
const Name = names_mod.Name;
const Names = names_mod.Names;
const Term = port_match.Term;
const NONE = names_mod.NONE;

/// A model: impl `impl` of the cell `iface` whose document is `doc`. `template` is its `format`
/// line (`NONE`: the default line), `dialect` the one it is used in (null: any).
pub const Model = struct {
    doc: *const doc.Document,
    iface: *const Iface,
    impl: u32,
    template: Name,
    dialect: ?tables.Dialect = null,
};

/// `W040` for every model of a cell that has a body, each with the `format` line of the dialect it
/// is most often used in.
pub fn cell(
    gpa: Allocator,
    d: *const doc.Document,
    f: *const Iface,
    names: *Names,
    out: *std.ArrayList(violations.Violation),
) Allocator.Error!void {
    assert(f.fmt_start.items.len == f.impl_name.items.len + 1);
    for (0..f.impl_name.items.len) |k| {
        const m: Model = .{
            .doc = d,
            .iface = f,
            .impl = @intCast(k),
            .template = usual(f, names, k),
        };
        if (try finding(gpa, m, names)) |v| try out.append(gpa, v);
    }
}

/// Impl `k`'s `format` line for ngspice, else for ESPice, else its default line.
fn usual(f: *const Iface, names: *const Names, k: usize) Name {
    for ([_][]const u8{ "spice", "espice" }) |word| {
        for (f.fmt_start.items[k]..f.fmt_start.items[k + 1]) |j| {
            const at = names.get(f.fmt_dialect.items[j]);
            if (std.mem.eql(u8, at, word)) return f.fmt_template.items[j];
        }
    }
    return NONE;
}

/// `W040` for one model, or null: its ports agree, or it has none that can be read.
pub fn finding(
    gpa: Allocator,
    m: Model,
    names: *Names,
) Allocator.Error!?violations.Violation {
    const f = m.iface;
    assert(m.impl < f.impl_name.items.len);
    if (f.impl_file.items[m.impl] != NONE) return null; // the file is the model, not the body
    const imp = names.get(f.impl_name.items[m.impl]);
    const word = names.get(f.impl_lang.items[m.impl]);
    const lang = std.meta.stringToEnum(port_match.Lang, word) orelse return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try bodyText(a, m.doc, imp) orelse return null;
    const line = try passed(a, m, names) orelse return null;
    const all = try ports_mod.modules(a, word, body);
    const said = try problem(a, m, names, .{ .lang = lang, .line = line, .modules = all }) orelse
        return null;
    return try violations.row(
        gpa,
        names,
        .{ .code = .W040, .cell = f.cell, .param = f.impl_name.items[m.impl] },
        "model `{s}`: {s}",
        .{ imp, said },
    );
}

/// The lines of the body of impl `name`.
fn bodyText(a: Allocator, d: *const doc.Document, name: []const u8) Allocator.Error!?[]const u8 {
    for (d.bodies.items(.fields), d.bodies.items(.verbatim)) |fields, span| {
        if (!std.mem.eql(u8, d.strings.get(fields[0]), name)) continue;
        var out: std.ArrayList(u8) = .empty;
        for (d.pool.lines.items[span.start..span.end()]) |l| {
            try out.appendSlice(a, d.strings.get(l));
            try out.append(a, '\n');
        }
        return out.items;
    }
    return null;
}

const Read = struct {
    lang: port_match.Lang,
    line: Line,
    modules: []const ports_mod.Module,
};

/// What differs, the worst first and how many more; null when nothing does.
fn problem(a: Allocator, m: Model, names: *const Names, r: Read) Allocator.Error!?[]const u8 {
    assert(m.impl < m.iface.impl_model.items.len);
    if (r.modules.len == 0) return null; // a model card, an include: its ports are elsewhere
    // Verilog-A and a SPICE default line go by the cell's name; a document of no project has none.
    const named = m.iface.row != NONE or !eql(names.get(m.iface.cell), cells.CellName.top.cell);
    const stem = if (named) names.get(m.iface.stem) else "";
    const model = m.iface.impl_model.items[m.impl];
    const picked = pick(r.modules, r.lang, switch (r.lang) {
        .spice => &.{if (r.line.master.len > 0) r.line.master else stem},
        .veriloga => &.{stem},
        .verilog => &.{ stem, if (model == NONE) "" else names.get(model) },
    });
    const by_stem = r.lang == .veriloga or (r.lang == .spice and m.template == NONE);
    const misnamed = by_stem and stem.len > 0 and picked == null;
    const mod = picked orelse if (r.modules.len == 1) &r.modules[0] else {
        if (!misnamed) return null;
        const f = "none of its modules is named `{s}`, as the cell";
        return try std.fmt.allocPrint(a, f, .{stem});
    };
    if (r.lang == .spice and r.line.master.len > 0 and picked == null) return null; // not this one
    const join: port_match.Join = if (r.lang != .verilog)
        .place
    else if (m.dialect == .verilog)
        .name
    else if (m.dialect == .espice) .place else .place_by_dir;
    const found = try port_match.compare(a, r.line.terms, mod.ports, r.lang, join) orelse
        return null;
    const total = found.differences() + @intFromBool(misnamed);
    if (total == 0) return null;
    const said = if (misnamed)
        try std.fmt.allocPrint(
            a,
            "line {d}: it is named `{s}`, but the simulator looks for the cell's name, `{s}`",
            .{ mod.line, mod.name, stem },
        )
    else
        try worst(a, m, names, r.line.terms, mod.ports, &found);
    if (total == 1) return said;
    return try std.fmt.allocPrint(a, "{s} (and {d} more)", .{ said, total - 1 });
}

/// The module with one of `wanted`'s names (as the language compares them), in that order.
fn pick(
    all: []const ports_mod.Module,
    lang: port_match.Lang,
    wanted: []const []const u8,
) ?*const ports_mod.Module {
    assert(all.len > 0);
    for (wanted) |w| for (all) |*x| {
        const own = if (x.name[0] == '\\') x.name[1..] else x.name;
        if (if (lang == .spice) std.ascii.eqlIgnoreCase(own, w) else eql(own, w)) return x;
    };
    return null;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

/// The wrong order, else the first row that differs, as a sentence.
fn worst(
    a: Allocator,
    m: Model,
    names: *const Names,
    terms: []const Term,
    ports: []const ports_mod.Port,
    found: *const port_match.Match,
) Allocator.Error![]const u8 {
    assert(found.differences() > 0);
    if (found.swapped) |s| {
        const p = &ports[s.port];
        return std.fmt.allocPrint(
            a,
            "line {d}: port `{s}` stands where the instance line passes `{s}`",
            .{ p.line, p.name, terms[s.term].bit },
        );
    }
    const r = for (found.rows) |r| {
        if (r.what != .ok) break r;
    } else unreachable; // `differences` counts one
    if (r.what == .missing) {
        return std.fmt.allocPrint(a, "it has no port for `{s}`", .{terms[r.term.?].bit});
    }
    const p = &ports[r.port.?];
    const t: ?Term = if (r.term) |t| terms[t] else null;
    const pin = if (t) |x| names.get(m.iface.pin_name.items[x.pin.?]) else "";
    const say = std.fmt.allocPrint;
    return switch (r.what) {
        .ok, .missing => unreachable,
        .extra => say(a, "line {d}: the instance line passes nothing to port `{s}`", .{
            p.line, p.name,
        }),
        .other_name => say(a, "line {d}: port `{s}` stands where the symbol has `{s}`", .{
            p.line, p.name, t.?.bit,
        }),
        .spelling, .width => say(a, "line {d}: port `{s}` is `{s}` in the symbol", .{
            p.line, p.name, pin,
        }),
        .direction => say(a, "line {d}: port `{s}` is an {s}, but an {s} in the symbol", .{
            p.line,
            p.name,
            if (p.dir == .in) "input" else "output",
            if (p.dir == .in) "output" else "input",
        }),
    };
}

/// An instance line: its terminals and what it instantiates ("" in a default line: the cell).
const Line = struct { terms: []const Term, master: []const u8 = "" };

/// What the model's instance line passes; null when that cannot be told from the line.
fn passed(a: Allocator, m: Model, names: *const Names) Allocator.Error!?Line {
    var b: Builder = .{ .a = a, .f = m.iface, .names = names, .impl = m.impl };
    assert(m.iface.pin_alias.items.len == m.iface.pin_name.items.len);
    if (m.template == NONE) {
        const bus = m.dialect orelse .ngspice;
        const split = std.mem.eql(u8, names.get(m.iface.impl_lang.items[m.impl]), "verilog") and
            bus == .ngspice;
        try b.pins(if (split) .in else .all);
        if (split) try b.pins(.out);
        return .{ .terms = b.terms.items };
    }
    if (m.dialect == .verilog) return null; // joined by name, in Verilog's own syntax
    var diag = expr.Diag.init(a);
    const t = expr.Template.parse(a, names.get(m.template), &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Expr => return null, // `E008` says it
    };
    for (0..t.segmentCount()) |k| switch (t.segment(k)) {
        .lit => |s| try b.literal(s),
        .hole => |i| if (!try b.hole(if (i) |x| t.program.identName(x) else "")) break,
    };
    return b.line();
}

/// Reads a `format` line word by word: the element's name, the nets, what it instantiates, then
/// params, which end it.
const Builder = struct {
    a: Allocator,
    f: *const Iface,
    names: *const Names,
    impl: u32,
    terms: std.ArrayList(Term) = .empty,
    /// The word being read, and whether one is.
    word: std.ArrayList(u8) = .empty,
    open: bool = false,
    /// Words read; the nets' own words since the last pin, which may hold the master last.
    words: usize = 0,
    tail: usize = 0,
    ended: bool = false,

    const Which = enum { all, in, out };

    fn pins(b: *Builder, which: Which) Allocator.Error!void {
        for ([_]bool{ false, true }) |inherited| {
            for (b.f.pin_inherit.items, b.f.pin_alias.items, 0..) |net, alias, p| {
                if ((net != NONE) != inherited or alias != NONE) continue;
                const input = b.f.pin_dir.items[p] == .in and !inherited;
                if (which == .all or (which == .in) == input) try b.pin(p);
            }
        }
    }

    fn pin(b: *Builder, p: usize) Allocator.Error!void {
        const bits = b.f.bits(p);
        const again = for (b.terms.items) |t| {
            if (t.pin == @as(u32, @intCast(p))) break true;
        } else false;
        try b.terms.ensureUnusedCapacity(b.a, bits.len);
        for (bits) |bit| b.terms.appendAssumeCapacity(.{
            .bit = b.names.get(bit),
            .pin = if (again) null else @intCast(p), // one net for two ports is meant
            .dir = b.f.pin_dir.items[p],
        });
        b.tail = 0;
    }

    fn literal(b: *Builder, s: []const u8) Allocator.Error!void {
        for (s) |ch| {
            if (b.ended) return;
            if (std.mem.indexOfScalar(u8, " \t\r\n[]()", ch) != null) {
                try b.close();
            } else {
                b.open = true;
                try b.word.append(b.a, ch);
            }
        }
    }

    /// One hole; false when nothing after it can be a net.
    fn hole(b: *Builder, id: []const u8) Allocator.Error!bool {
        assert(b.tail <= b.terms.items.len);
        if (b.ended) return false;
        if (b.open or b.words == 0) { // a part of a word, as `X{name}`
            b.open = true;
            try b.word.append(b.a, '?');
            return true;
        }
        if (eql(id, "params")) return false;
        if (eql(id, "pins")) {
            try b.pins(.all);
        } else if (eql(id, "in_pins")) {
            try b.pins(.in);
        } else if (eql(id, "out_pins")) {
            try b.pins(.out);
        } else if (b.pinNamed(id)) |p| {
            try b.pin(p);
        } else {
            const model = b.f.impl_model.items[b.impl];
            b.open = true;
            try b.word.appendSlice(b.a, if (eql(id, "cell"))
                b.names.get(b.f.stem)
            else if (eql(id, "model") and model != NONE) b.names.get(model) else "?");
        }
        return true;
    }

    fn pinNamed(b: *const Builder, id: []const u8) ?usize {
        for ([_][]const u8{ "name", "cell", "file" }) |w| if (eql(w, id)) return null;
        if (eql(id, "model") and b.f.impl_model.items[b.impl] != NONE) return null;
        for (b.f.pin_name.items, 0..) |n, p| {
            const text = b.names.get(n);
            const end = std.mem.indexOfScalar(u8, text, '[') orelse text.len;
            if (id.len > 0 and eql(text[0..end], id)) return p;
        }
        return null;
    }

    fn close(b: *Builder) Allocator.Error!void {
        if (!b.open) return;
        const w = try b.a.dupe(u8, b.word.items);
        b.word.clearRetainingCapacity();
        b.open = false;
        b.words += 1;
        if (b.words == 1) return; // the element's name
        if (eql(w, "/") or eql(w, "+")) return; // before CDL's subcircuit, on a new line
        if (std.mem.indexOfScalar(u8, w, '=') != null or std.ascii.eqlIgnoreCase(w, "params:")) {
            b.ended = true;
            // `m = 1`: the word before was the param's name.
            if (w[0] == '=' and b.tail > 0) b.drop();
            return;
        }
        try b.terms.append(b.a, .{ .bit = w, .pin = null });
        b.tail += 1;
    }

    fn drop(b: *Builder) void {
        assert(b.tail > 0);
        b.terms.items.len -= 1;
        b.tail -= 1;
    }

    fn line(b: *Builder) Allocator.Error!?Line {
        if (!b.ended) try b.close();
        var master: []const u8 = "";
        if (b.tail > 0) {
            master = b.terms.items[b.terms.items.len - 1].bit;
            b.drop();
        }
        for (b.terms.items) |t| {
            if (t.pin != null) break;
        } else return null; // it names no pin
        return .{ .terms = b.terms.items, .master = master };
    }
};
