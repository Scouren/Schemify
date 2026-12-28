//! Template plans: elab's leaf impls and cells in, one `Plan` per leaf impl row and per cell's
//! schematic impl out.
//!
//! A plan resolves each template identifier once to where its value lives (`Source`), so a
//! row binds by index, not by name. Templates whose holes are all bare identifiers with a
//! source are `fast`: rows copy the canonical texts elab already wrote (inst.zig). Every
//! plan lives in the caller's per-emit arena; a template that does not parse is `bad`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const elab = @import("../../entity/elab/elab.zig");
const expr = @import("../../entity/expr/expr.zig");
const dialect = @import("dialect.zig");
const Dialect = dialect.Dialect;
const Name = dialect.Name;
const NONE = dialect.NONE;
const Elab = elab.Elab;
const Iface = elab.Iface;

/// Where a template identifier's value comes from.
pub const Source = union(enum) {
    /// `name`: the instance name as emitted.
    name,
    /// `cell`: the definition name of a schematic target, the stem of a leaf.
    cell,
    /// Text fixed per impl (`model` and `file` attrs), verbatim.
    text: Name,
    /// `pins`: every connection, space-joined.
    pins,
    /// `in_pins`: connections of ordinary `in` pins.
    in_pins,
    /// `out_pins`: connections of every other pin.
    out_pins,
    /// `params`: `k=v` of the non-computed params that differ from the default.
    params,
    /// A pin, by index into the cell's pins.
    pin: u32,
    /// A param, by index into the cell's param schema.
    param: u32,
    /// An identifier nothing defines (rendering fails with `X004`).
    missing,

    fn eql(a: Source, b: Source) bool {
        return std.meta.eql(a, b);
    }
};

/// Impl langs with a default template. The tag names are Rust Debug words, which the `E013` message
/// prints.
const Lang = enum(u8) {
    Schematic,
    Spice,
    VerilogA,
    Verilog,
    Other,
};

/// One step of a fast template: literal text, or the source of a bare-identifier hole.
pub const Op = union(enum) { lit: []const u8, src: Source };

/// A parsed `format` template and its sources.
pub const Tmpl = struct {
    template: expr.Template,
    /// Per template identifier (program ident order): its source.
    sources: []Source,
    /// Every hole is a bare identifier with a source: rows may copy texts.
    fast: bool,
    /// The segments resolved once (empty unless `fast`): what a fast row writes, in order.
    ops: []Op,
};

/// How a plan writes a row.
pub const Form = union(enum) {
    /// The lang's default template.
    default,
    /// A `format` template.
    template: Tmpl,
    /// The template does not parse: every line using it is this error.
    bad: []const u8,
};

/// Where one pin's bits sit in a row's connections.
pub const Slot = struct {
    first: u32,
    width: u32,

    /// The slot's bits of `conn`; empty when the row is short of them (`E012`).
    pub fn of(s: Slot, conn: []const Name) []const Name {
        assert(s.width < std.math.maxInt(u32) - s.first);
        const end = @as(usize, s.first) + s.width;
        if (end > conn.len) return &.{};
        assert(s.first <= end);
        return conn[s.first..end];
    }
};

/// How the instance lines of one impl are written; `slots` and `vector` have one entry per
/// pin of the cell.
pub const Plan = struct {
    lang: Lang,
    form: Form,
    slots: []Slot,
    /// The model for default templates: `model` attr, else the `model` param, else the cell.
    model: Source,
    /// Per pin: written inside an XSPICE port vector.
    vector: []bool,

    /// `model_name` of the default templates for instance row `index`: the `model` attr, else the
    /// `model` param's text, else `cell` (the row's cell name).
    pub fn modelName(p: *const Plan, e: *const Elab, index: usize, cell: Name) Name {
        assert(p.slots.len == p.vector.len);
        const n = switch (p.model) {
            .text => |t| t,
            .param => |k| e.insts.param_text.items[e.paramsOf(index)[0] + k],
            else => cell,
        };
        assert(n != NONE);
        return n;
    }
};

/// Plans for every leaf impl row (`leaf`) and every cell's schematic impl (`def`, by cell).
pub const Plans = struct {
    leaf: []Plan,
    def: []Plan,

    /// Builds the plans for `d` in `a` (an arena: plans are never freed one by one).
    /// Cost: one template parse per leaf impl row and per cell with a schematic `format`.
    pub fn init(a: Allocator, e: *const Elab, d: Dialect) Allocator.Error!Plans {
        const impls = &e.impls;
        assert(impls.cell.items.len == impls.template.items.len);
        assert(impls.cell.items.len == impls.index.items.len);
        const leaf = try a.alloc(Plan, impls.cell.items.len);
        for (leaf, 0..) |*p, l| {
            p.* = try plan(
                a,
                e,
                impls.cell.items[l],
                impls.index.items[l],
                impls.template.items[l],
            );
        }
        const def = try a.alloc(Plan, e.cells.items.len);
        for (def, 0..) |*p, c| {
            const iface = &e.cells.items[c];
            const cell: u32 = @intCast(c);
            const k = iface.schematicImpl(&e.names) orelse {
                p.* = try plan(a, e, cell, NONE, NONE);
                continue;
            };
            p.* = try plan(a, e, cell, k, schematicTemplate(e, iface, k, d));
        }
        assert(def.len == e.cells.items.len);
        return .{ .leaf = leaf, .def = def };
    }

    /// The plan that writes instance row `row`.
    pub fn ofRow(ps: *const Plans, e: *const Elab, row: usize) *const Plan {
        assert(row < e.insts.target.items.len);
        const p = switch (e.insts.target.items[row]) {
            .def => |d| &ps.def[e.defs.cell.items[d]],
            .leaf => |l| &ps.leaf[l],
        };
        assert(p.slots.len == p.vector.len);
        return p;
    }
};

/// The first of `d`'s format words impl `k` of `iface` has a template for, or `NONE`.
fn schematicTemplate(e: *const Elab, iface: *const Iface, k: u32, d: Dialect) Name {
    assert(k < iface.impl_name.items.len);
    const from = iface.fmt_start.items[k];
    const to = iface.fmt_start.items[k + 1];
    assert(from <= to);
    for (d.formatWords()) |word| {
        for (from..to) |j| {
            if (std.mem.eql(u8, e.names.get(iface.fmt_dialect.items[j]), word)) {
                return iface.fmt_template.items[j];
            }
        }
    }
    return NONE;
}

/// Whether pin `pin` of `iface` is an input for `in_pins` (an ordinary `in` pin).
pub fn isInput(iface: *const Iface, pin: usize) bool {
    assert(pin < iface.pin_dir.items.len);
    assert(iface.pin_dir.items.len == iface.pin_inherit.items.len);
    return iface.pin_dir.items[pin] == .in and iface.pin_inherit.items[pin] == NONE;
}

fn langOf(e: *const Elab, iface: *const Iface, impl_index: u32) Lang {
    assert(iface.impl_lang.items.len == iface.impl_name.items.len);
    if (impl_index == NONE) return .Schematic;
    assert(impl_index < iface.impl_lang.items.len);
    const word = e.names.get(iface.impl_lang.items[impl_index]);
    const map = [_]struct { []const u8, Lang }{
        .{ "schematic", .Schematic },
        .{ "spice", .Spice },
        .{ "veriloga", .VerilogA },
        .{ "verilog", .Verilog },
    };
    for (map) |m| if (std.mem.eql(u8, m[0], word)) return m[1];
    return .Other;
}

/// Builds the plan of impl `impl_index` of cell `cell` (`NONE`: a cell without one).
fn plan(a: Allocator, e: *const Elab, cell: u32, impl_index: u32, template: Name) !Plan {
    assert(template == NONE or template < e.names.len());
    assert(cell < e.cells.items.len);
    const iface = &e.cells.items[cell];
    const pins = iface.pin_name.items.len;
    assert(iface.pin_off.items.len == pins);
    assert(iface.pin_inherit.items.len == pins);
    const slots = try a.alloc(Slot, pins);
    var inherited = iface.bits_total;
    for (slots, 0..) |*s, p| {
        const width: u32 = @intCast(iface.bits(p).len);
        if (iface.pin_inherit.items[p] == NONE) {
            s.* = .{ .first = iface.pin_off.items[p], .width = width };
            assert(s.first + width <= iface.bits_total);
        } else {
            s.* = .{ .first = inherited, .width = width };
            inherited += width;
        }
    }
    const model: Source = if (attr(iface.impl_model.items, impl_index)) |m|
        .{ .text = m }
    else if (param(e, iface, "model")) |k| .{ .param = k } else .cell;
    const lang = langOf(e, iface, impl_index);
    var out: Plan = .{
        .lang = lang,
        .form = .default,
        .slots = slots,
        .model = model,
        .vector = undefined,
    };
    if (template == NONE) {
        out.vector = try a.alloc(bool, pins);
        // The default `verilog` template writes `[{in_pins}] [{out_pins}]`: every pin.
        @memset(out.vector, lang == .Verilog);
        return out;
    }
    var diag = expr.Diag.init(a);
    const parsed = expr.Template.parse(a, e.names.get(template), &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Expr => {
            out.vector = try a.alloc(bool, pins);
            @memset(out.vector, false);
            out.form = .{ .bad = try std.fmt.allocPrint(a, "{f}", .{diag}) };
            return out;
        },
    };
    try templateForm(a, e, iface, impl_index, parsed, &out);
    assert(out.vector.len == pins);
    return out;
}

/// Fills `out.form` and `out.vector` from a parsed `format` template.
fn templateForm(
    a: Allocator,
    e: *const Elab,
    iface: *const Iface,
    impl_index: u32,
    t: expr.Template,
    out: *Plan,
) !void {
    const pins = iface.pin_name.items.len;
    const n = t.program.identCount();
    const sources = try a.alloc(Source, n);
    // Builtins shadow pins, pins shadow params.
    for (sources, 0..) |*s, k| s.* = source(
        e,
        iface,
        impl_index,
        out.model,
        t.program.identName(k),
    );
    // Bare-identifier holes inside `[ … ]` of the literal text (an XSPICE port vector); any
    // other hole is an expression, which has no fast form.
    var in_vector: std.ArrayList([]const u8) = .empty;
    var depth: u32 = 0;
    var fast = true;
    for (0..t.segmentCount()) |k| switch (t.segment(k)) {
        .lit => |s| for (s) |c| {
            if (c == '[') depth += 1;
            if (c == ']') depth -|= 1;
        },
        .hole => |ident| if (ident) |i| {
            assert(i < n);
            if (depth > 0) try in_vector.append(a, t.program.identName(i));
        } else {
            fast = false;
        },
    };
    out.vector = try a.alloc(bool, pins);
    for (out.vector, 0..) |*v, p| {
        v.* = false;
        for (in_vector.items) |id| {
            const hit = if (std.mem.eql(u8, id, "pins"))
                true
            else if (std.mem.eql(u8, id, "in_pins"))
                isInput(iface, p)
            else if (std.mem.eql(u8, id, "out_pins"))
                !isInput(iface, p)
            else
                std.mem.eql(u8, base(e, iface, p), id);
            v.* = v.* or hit;
        }
    }
    var missing = false;
    for (sources) |s| missing = missing or s == .missing;
    const is_fast = fast and !missing;
    const ops = try a.alloc(Op, if (is_fast) t.segmentCount() else 0);
    for (ops, 0..) |*op, k| op.* = switch (t.segment(k)) {
        .lit => |lit| .{ .lit = lit },
        .hole => |i| .{ .src = sources[i.?] },
    };
    out.form = .{ .template = .{ .template = t, .sources = sources, .fast = is_fast, .ops = ops } };
    assert(out.vector.len == pins);
}

fn source(
    e: *const Elab,
    iface: *const Iface,
    impl_index: u32,
    model: Source,
    id: []const u8,
) Source {
    assert(id.len > 0);
    assert(impl_index == NONE or impl_index < iface.impl_lang.items.len);
    const eql = std.mem.eql;
    const builtins = [_]struct { []const u8, Source }{
        .{ "name", .name },       .{ "cell", .cell },         .{ "pins", .pins },
        .{ "in_pins", .in_pins }, .{ "out_pins", .out_pins }, .{ "params", .params },
    };
    for (builtins) |b| if (eql(u8, b[0], id)) return b[1];
    if (eql(u8, id, "model") and !model.eql(.cell)) return model;
    if (eql(u8, id, "file")) {
        return if (attr(iface.impl_file.items, impl_index)) |f| .{ .text = f } else .missing;
    }
    for (0..iface.pin_name.items.len) |p| {
        if (eql(u8, base(e, iface, p), id)) return .{ .pin = @intCast(p) };
    }
    if (param(e, iface, id)) |k| return .{ .param = k };
    return .missing;
}

/// Impl `impl_index`'s value in the attr column `column`, unless unset.
fn attr(column: []const Name, impl_index: u32) ?Name {
    assert(column.len < NONE);
    if (impl_index == NONE or impl_index >= column.len) return null;
    const v = column[impl_index];
    return if (v == NONE) null else v;
}

/// The schema index of `iface`'s param named `name`.
fn param(e: *const Elab, iface: *const Iface, name: []const u8) ?u32 {
    assert(name.len > 0);
    for (iface.param_name.items, 0..) |p, k| {
        if (std.mem.eql(u8, e.names.get(p), name)) return @intCast(k);
    }
    return null;
}

/// Pin `pin`'s base name: a template names a pin by it (`D` for `D[3:0]`).
fn base(e: *const Elab, iface: *const Iface, pin: usize) []const u8 {
    assert(pin < iface.pin_name.items.len);
    const t = e.names.get(iface.pin_name.items[pin]);
    const end = std.mem.indexOfScalar(u8, t, '[') orelse t.len;
    return t[0..end];
}
