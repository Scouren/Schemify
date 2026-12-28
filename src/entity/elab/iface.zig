//! One cell document in, its interface digest out (`Iface`): pins with their bit expansion, the
//! param schema with compiled defaults/computed/bounds, the cell's vars, and its impls.
//!
//! Built once per reached cell from whatever `doc` holds for it (the open document, else the
//! indexed ranks 0-1). Pins <= 2^12, params <= 2^8, impls <= 2^4, vars <= 2^12 (doc capacities).
//! Immutable afterwards except `progs.cached`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const names_mod = @import("names.zig");
const netexpr = @import("netexpr.zig");
const nets = @import("nets.zig");
const values = @import("values.zig");
const Name = names_mod.Name;
const Names = names_mod.Names;
const NO_NAME = names_mod.NONE;
const NONE = values.NONE;
const Ref = values.Ref;
const VAR = values.VAR;
const Val = values.Val;
const Document = doc.Document;

/// Signal domain of a pin.
pub const Domain = enum(u8) { analog, digital, real };

/// Value kind of a param.
const ParamKind = enum(u8) {
    number,
    int,
    bool,
    str,
    choice,

    /// Template for strings and choices, else expression.
    pub fn syntax(k: ParamKind) values.Syntax {
        return if (k == .str or k == .choice) .template else .expr;
    }
};

/// Who a digest is for: display name, stem, project row (`NONE`: no project cell), and
/// how much of the document is at hand.
pub const Named = struct { cell: []const u8, stem: []const u8, row: u32, held: Held };

/// How much of a cell's document `fromDoc` reads.
pub const Held = enum(u8) { open, indexed };

/// Index of a bound in `Iface.param_bound`: `min max step grid valid`.
pub const MIN = 0;
pub const MAX = 1;
pub const STEP = 2;
pub const GRID = 3;
/// A param's legality rule (`valid <bool expr>`).
pub const VALID = 4;
/// Bounds per param.
pub const BOUNDS = 5;

/// One cell's interface digest. Pins keep file order (= port order).
pub const Iface = struct {
    /// Display name (`lib:cell`, or the cell path for project cells).
    cell: Name = NO_NAME,
    /// The file stem: the subckt / module base name.
    stem: Name = NO_NAME,
    /// Project cell row, or `NONE` for an unindexed top document.
    row: u32 = NONE,
    /// Whether the full document was available, not only the indexed interface.
    open: bool = false,
    pin_name: std.ArrayList(Name) = .empty,
    pin_x: std.ArrayList(i32) = .empty,
    pin_y: std.ArrayList(i32) = .empty,
    pin_dir: std.ArrayList(doc.PinDir) = .empty,
    pin_domain: std.ArrayList(Domain) = .empty,
    /// Default net of an inherited pin, or `NONE`.
    pin_inherit: std.ArrayList(Name) = .empty,
    /// CSR offsets (`pins + 1`) into `pin_bits`.
    pin_bit_start: std.ArrayList(u32) = .empty,
    pin_bits: std.ArrayList(Name) = .empty,
    /// Offset of each ordinary pin's first bit among the ordinary bits; `NONE` for
    /// inherited pins; an alias pin shares its target's.
    pin_off: std.ArrayList(u32) = .empty,
    /// For an alias pin the index of its earlier target pin, else `NONE`.
    pin_alias: std.ArrayList(u32) = .empty,
    /// Bits of all ordinary non-alias pins (one element's connection row width).
    bits_total: u32 = 0,
    param_name: std.ArrayList(Name) = .empty,
    param_kind: std.ArrayList(ParamKind) = .empty,
    param_computed: std.ArrayList(bool) = .empty,
    /// `choices` as a CSR (offsets `params + 1`) into `choices`.
    choice_start: std.ArrayList(u32) = .empty,
    choices: std.ArrayList(Name) = .empty,
    /// Program (in `progs`) of the default, or of the computed expression.
    param_prog: std.ArrayList(u32) = .empty,
    /// Programs of `min max step grid valid`, `NONE` where absent.
    param_bound: std.ArrayList([BOUNDS]u32) = .empty,
    param_vderived: std.ArrayList(bool) = .empty,
    /// The params a `vderived` value depends on (header `vinputs`), in digest order.
    vinputs: std.ArrayList(Name) = .empty,
    var_name: std.ArrayList(Name) = .empty,
    var_prog: std.ArrayList(u32) = .empty,
    impl_name: std.ArrayList(Name) = .empty,
    impl_lang: std.ArrayList(Name) = .empty,
    impl_model: std.ArrayList(Name) = .empty,
    impl_file: std.ArrayList(Name) = .empty,
    /// CSR offsets (`impls + 1`) into the format columns.
    fmt_start: std.ArrayList(u32) = .empty,
    fmt_dialect: std.ArrayList(Name) = .empty,
    fmt_template: std.ArrayList(Name) = .empty,
    impl_ignore: std.ArrayList(nets.Ignore) = .empty,
    /// The default impl (`default` header attr, else the only impl), or `NONE`.
    default_impl: u32 = NONE,
    /// Bus pin names that expand past `netexpr.WIDTH_MAX` bits.
    too_wide: std.ArrayList(Name) = .empty,
    progs: values.Progs = .{},

    /// Frees every column.
    pub fn deinit(f: *Iface, gpa: Allocator) void {
        assert(f.pin_name.items.len == f.pin_x.items.len);
        assert(f.pin_inherit.items.len == f.pin_name.items.len);
        inline for (@typeInfo(Iface).@"struct".field_names) |n| {
            const T = @TypeOf(@field(f, n));
            if (T != Name and T != bool) @field(f, n).deinit(gpa);
        }
        f.* = undefined;
    }

    /// Digests `d`: `cell` the display name, `stem` the subckt base name, `row` the
    /// project cell row or `NONE`. One compile per default, bound and var.
    pub fn fromDoc(
        gpa: Allocator,
        ev: *values.Ev,
        d: *const Document,
        cn: Named,
        names: *Names,
    ) Allocator.Error!Iface {
        assert(cn.cell.len > 0);
        var f: Iface = .{ .row = cn.row, .open = cn.held == .open };
        errdefer f.deinit(gpa);
        f.cell = try names.intern(gpa, cn.cell);
        f.stem = try names.intern(gpa, cn.stem);
        try f.readPins(gpa, d, names);
        try f.readParams(gpa, ev, d, names);
        try f.readImpls(gpa, d, names);
        const vinputs = d.headerValues("vinputs");
        try f.vinputs.ensureTotalCapacity(gpa, vinputs.len);
        for (vinputs) |v| f.vinputs.appendAssumeCapacity(try names.intern(gpa, d.strings.get(v)));
        f.default_impl = if (d.headerValue("default")) |dv| blk: {
            for (f.impl_name.items, 0..) |n, i| {
                if (std.mem.eql(u8, names.get(n), dv)) break :blk @intCast(i);
            }
            break :blk NONE;
        } else if (f.impl_name.items.len == 1) 0 else NONE;
        assert(f.pin_bit_start.items.len == f.pin_name.items.len + 1);
        assert(f.fmt_start.items.len == f.impl_name.items.len + 1);
        return f;
    }

    /// Returns the bit names of pin `p`.
    pub fn bits(f: *const Iface, p: usize) []const Name {
        assert(f.pin_bit_start.items.len == f.pin_name.items.len + 1);
        return nets.csr(Name, f.pin_bit_start.items, f.pin_bits.items, p);
    }

    /// Returns the index of param `name`. O(params).
    pub fn param(f: *const Iface, name: Name) ?u32 {
        assert(f.param_prog.items.len == f.param_name.items.len);
        const i = std.mem.indexOfScalar(Name, f.param_name.items, name) orelse return null;
        return @intCast(i);
    }

    /// Returns the index of the schematic impl, if the cell has one.
    pub fn schematicImpl(f: *const Iface, names: *const Names) ?u32 {
        assert(f.impl_lang.items.len == f.impl_name.items.len);
        for (f.impl_lang.items, 0..) |l, i| {
            if (std.mem.eql(u8, names.get(l), "schematic")) return @intCast(i);
        }
        return null;
    }

    /// The value of bound `w` of param `k` when it reads nothing; null when absent or not
    /// constant.
    pub fn boundKonst(f: *const Iface, k: usize, w: usize) ?Val {
        assert(w < BOUNDS);
        assert(k < f.param_bound.items.len);
        const b = f.param_bound.items[k][w];
        if (b == NONE) return null;
        return f.progs.konst.items[b];
    }

    /// Returns the choices of param `k`.
    pub fn choicesOf(f: *const Iface, k: usize) []const Name {
        assert(f.choice_start.items.len == f.param_name.items.len + 1);
        return nets.csr(Name, f.choice_start.items, f.choices.items, k);
    }

    fn readPins(f: *Iface, gpa: Allocator, d: *const Document, names: *Names) Allocator.Error!void {
        const s = &d.strings;
        const pins = d.pins.slice();
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        assert(f.pin_bit_start.items.len == 0);
        try nets.reserveEach(gpa, pins.len, .{
            &f.pin_name,    &f.pin_x,     &f.pin_y,   &f.pin_dir, &f.pin_domain,
            &f.pin_inherit, &f.pin_alias, &f.pin_off,
        });
        try f.pin_bit_start.ensureUnusedCapacity(gpa, pins.len + 1);
        f.pin_bit_start.appendAssumeCapacity(0);
        var bits_total = f.bits_total;
        for (0..pins.len) |p| {
            const text = s.get(pins.items(.name)[p]);
            const span = pins.items(.attrs)[p];
            f.pin_name.appendAssumeCapacity(try names.intern(gpa, text));
            f.pin_x.appendAssumeCapacity(pins.items(.x)[p]);
            f.pin_y.appendAssumeCapacity(pins.items(.y)[p]);
            f.pin_dir.appendAssumeCapacity(pins.items(.dir)[p]);
            const dom = std.meta.stringToEnum(Domain, attrOne(d, span, "domain") orelse "");
            f.pin_domain.appendAssumeCapacity(dom orelse .analog);
            const inherit = if (attrOne(
                d,
                span,
                "inherit",
            )) |n| try names.intern(gpa, n) else NO_NAME;
            f.pin_inherit.appendAssumeCapacity(inherit);
            const alias = if (inherit != NO_NAME) null else f.aliasOf(
                names,
                attrOne(d, span, "alias"),
                p,
            );
            f.pin_alias.appendAssumeCapacity(alias orelse NONE);
            if (alias) |q| {
                const a = f.pin_bit_start.items[q];
                const b = f.pin_bit_start.items[q + 1];
                try f.pin_bits.ensureUnusedCapacity(gpa, b - a);
                f.pin_bits.appendSliceAssumeCapacity(f.pin_bits.items[a..b]);
                f.pin_bit_start.appendAssumeCapacity(@intCast(f.pin_bits.items.len));
                f.pin_off.appendAssumeCapacity(f.pin_off.items[q]);
                continue;
            }
            _ = netexpr.expand(gpa, text, names, &f.pin_bits, &buf) catch |e| switch (e) {
                // tidy: allow(allocation-in-loop) only an over-wide bus pin (an error) lands here
                error.TooWide => try f.too_wide.append(gpa, f.pin_name.items[p]),
                error.OutOfMemory => return error.OutOfMemory,
            };
            f.pin_bit_start.appendAssumeCapacity(@intCast(f.pin_bits.items.len));
            const w = f.pin_bit_start.items[p + 1] - f.pin_bit_start.items[p];
            if (inherit == NO_NAME) {
                f.pin_off.appendAssumeCapacity(bits_total);
                bits_total += w;
            } else f.pin_off.appendAssumeCapacity(NONE);
        }
        f.bits_total = bits_total;
        assert(f.pin_off.items.len == f.pin_name.items.len);
        assert(f.pin_alias.items.len == f.pin_name.items.len);
    }

    /// An alias names an earlier ordinary pin; anything else is an ordinary pin.
    fn aliasOf(f: *const Iface, names: *const Names, alias: ?[]const u8, p: usize) ?u32 {
        assert(p == f.pin_name.items.len - 1);
        assert(p <= f.pin_inherit.items.len);
        const a = names.find(alias orelse return null) orelse return null;
        for (0..p) |q| {
            if (f.pin_name.items[q] == a and f.pin_inherit.items[q] == NO_NAME) return @intCast(q);
        }
        return null;
    }

    fn readParams(
        f: *Iface,
        gpa: Allocator,
        ev: *values.Ev,
        d: *const Document,
        names: *Names,
    ) Allocator.Error!void {
        const s = &d.strings;
        const params = d.params.slice();
        const blocks = d.doc_blocks.slice();
        assert(f.param_name.items.len == 0);
        try nets.reserveEach(gpa, params.len, .{
            &f.param_name, &f.param_kind,  &f.param_computed, &f.param_vderived,
            &f.param_prog, &f.param_bound,
        });
        try f.choice_start.ensureUnusedCapacity(gpa, params.len + 1);
        // At most one var per block.
        try nets.reserveEach(gpa, blocks.len, .{ &f.var_name, &f.var_prog });
        for (0..params.len) |r| {
            const t = s.get(params.items(.fields)[r][0]);
            f.param_name.appendAssumeCapacity(try names.intern(gpa, t));
        }
        for (0..blocks.len) |r| {
            if (blocks.items(.kind)[r] != .@"var") continue;
            const t = s.get(blocks.items(.fields)[r][0]);
            f.var_name.appendAssumeCapacity(try names.intern(gpa, t));
        }
        const scope: OwnScope = .{
            .names = names,
            .params = f.param_name.items,
            .vars = f.var_name.items,
        };
        f.choice_start.appendAssumeCapacity(0);
        const cx: ReadCx = .{ .gpa = gpa, .ev = ev, .d = d, .names = names };
        for (0..params.len) |r| try f.readParam(cx, scope, r);
        for (0..blocks.len) |r| {
            if (blocks.items(.kind)[r] != .@"var") continue;
            const c = try cached(gpa, d, blocks.items(.attrs)[r], names);
            const text = s.get(blocks.items(.fields)[r][1]);
            const src: values.Source = .{ .text = text, .cached = c };
            f.var_prog.appendAssumeCapacity(try f.progs.push(gpa, ev, names, src, scope));
        }
        var k: usize = 0;
        for (0..params.len) |r| {
            const cs = d.pool.findAttr(s, params.items(.attrs)[r], "choices") orelse &.{};
            for (cs) |c| {
                if (f.choices.items[k] == NO_NAME) f.choices.items[k] = try names.intern(
                    gpa,
                    s.get(c),
                );
                k += 1;
            }
        }
        assert(k == f.choices.items.len);
        assert(f.var_prog.items.len == f.var_name.items.len);
        assert(f.choice_start.items.len == f.param_name.items.len + 1);
    }

    /// Reads param row `r`; `readParams` reserved one row in every param column.
    fn readParam(f: *Iface, cx: ReadCx, scope: OwnScope, r: usize) Allocator.Error!void {
        const gpa = cx.gpa;
        const ev = cx.ev;
        const d = cx.d;
        const names = cx.names;
        assert(r < d.params.len);
        assert(f.param_kind.items.len == r);
        const s = &d.strings;
        const span = d.params.items(.attrs)[r];
        const kw = attrOne(d, span, "kind") orelse "";
        const kind: ParamKind = if (std.mem.eql(
            u8,
            kw,
            "int",
        )) .int else if (std.mem.eql(u8, kw, "bool"))
            .bool
        else if (std.mem.eql(u8, kw, "string")) .str else if (std.mem.eql(u8, kw, "choice"))
            .choice
        else
            .number;
        const computed = attrOne(d, span, "computed");
        const text = computed orelse s.get(d.params.items(.fields)[r][1]);
        const syntax: values.Syntax = if (computed != null) .expr else kind.syntax();
        f.param_kind.appendAssumeCapacity(kind);
        f.param_computed.appendAssumeCapacity(computed != null);
        const vd = attrOne(d, span, "vderived") orelse "";
        f.param_vderived.appendAssumeCapacity(std.mem.eql(u8, vd, "true"));
        const c = try cached(gpa, d, span, names);
        const src: values.Source = .{ .text = text, .syntax = syntax, .cached = c };
        f.param_prog.appendAssumeCapacity(try f.progs.push(gpa, ev, names, src, scope));
        var bound: [BOUNDS]u32 = @splat(NONE);
        const keys = [BOUNDS][]const u8{ "min", "max", "step", "grid", "valid" };
        for (keys, 0..) |key, slot| {
            const v = attrOne(d, span, key) orelse continue;
            bound[slot] = try f.progs.push(gpa, ev, names, .{ .text = v }, scope);
        }
        f.param_bound.appendAssumeCapacity(bound);
        const cs = d.pool.findAttr(s, span, "choices") orelse &.{};
        try f.choices.ensureUnusedCapacity(gpa, cs.len);
        for (cs) |ch| f.choices.appendAssumeCapacity(names.find(s.get(ch)) orelse NO_NAME);
        f.choice_start.appendAssumeCapacity(@intCast(f.choices.items.len));
        assert(f.param_bound.items.len == f.param_kind.items.len);
    }

    fn readImpls(
        f: *Iface,
        gpa: Allocator,
        d: *const Document,
        names: *Names,
    ) Allocator.Error!void {
        const s = &d.strings;
        const impls = d.impls.slice();
        assert(f.fmt_start.items.len == 0);
        try nets.reserveEach(gpa, impls.len, .{
            &f.impl_name, &f.impl_lang, &f.impl_model, &f.impl_file, &f.impl_ignore,
        });
        try f.fmt_start.ensureUnusedCapacity(gpa, impls.len + 1);
        f.fmt_start.appendAssumeCapacity(0);
        for (0..impls.len) |r| {
            const span = impls.items(.attrs)[r];
            const fields = impls.items(.fields)[r];
            f.impl_name.appendAssumeCapacity(try names.intern(gpa, s.get(fields[0])));
            f.impl_lang.appendAssumeCapacity(try names.intern(gpa, s.get(fields[1])));
            const model = attrOne(d, span, "model");
            f.impl_model.appendAssumeCapacity(if (model) |m| try names.intern(gpa, m) else NO_NAME);
            const file = attrOne(d, span, "file");
            f.impl_file.appendAssumeCapacity(if (file) |m| try names.intern(gpa, m) else NO_NAME);
            f.impl_ignore.appendAssumeCapacity(nets.Ignore.parse(attrOne(d, span, "ignore")));
            // At most one format per attribute.
            const nattrs = span.end() - span.start;
            try nets.reserveEach(gpa, nattrs, .{ &f.fmt_dialect, &f.fmt_template });
            for (span.start..span.end()) |a| {
                if (!std.mem.eql(u8, s.get(d.pool.attr_key.items[a]), "format")) continue;
                const vals = d.pool.values(@intCast(a));
                if (vals.len != 2) continue;
                f.fmt_dialect.appendAssumeCapacity(try names.intern(gpa, s.get(vals[0])));
                f.fmt_template.appendAssumeCapacity(try names.intern(gpa, s.get(vals[1])));
            }
            f.fmt_start.appendAssumeCapacity(@intCast(f.fmt_dialect.items.len));
        }
        assert(f.impl_ignore.items.len == f.impl_name.items.len);
        assert(f.fmt_template.items.len == f.fmt_dialect.items.len);
    }
};

/// What reading one param row needs besides the digest being built.
const ReadCx = struct { gpa: Allocator, ev: *values.Ev, d: *const Document, names: *Names };

/// A cell's own scope: params first, then vars.
pub const OwnScope = struct {
    names: *const Names,
    params: []const Name,
    vars: []const Name,

    /// Resolves `name` to its `Ref`.
    pub fn lookup(o: OwnScope, name: []const u8) ?Ref {
        assert(o.params.len < VAR);
        assert(o.vars.len < VAR);
        const n = o.names.find(name) orelse return null;
        if (std.mem.indexOfScalar(Name, o.params, n)) |k| return @intCast(k);
        const v = std.mem.indexOfScalar(Name, o.vars, n) orelse return null;
        return VAR | @as(Ref, @intCast(v));
    }
};

/// The first value of attribute `key` in `span` of `d`.
pub fn attrOne(d: *const Document, span: doc.Span, key: []const u8) ?[]const u8 {
    assert(key.len > 0);
    const v = d.pool.findAttr(&d.strings, span, key) orelse return null;
    if (v.len == 0) return null;
    assert(v[0] != .none);
    return d.strings.get(v[0]);
}

/// The `cached` value of the record whose attributes are `span`, parsed.
pub fn cached(
    gpa: Allocator,
    d: *const Document,
    span: doc.Span,
    names: *Names,
) Allocator.Error!?Val {
    const t = attrOne(d, span, "cached") orelse return null;
    return try Val.parseCached(gpa, names, t);
}
