//! Instance lines: one instance row and its `Plan` in, its element text out, plus the impls and
//! models it uses.
//!
//! A `fast` template copies the canonical texts elab already wrote; any other goes through
//! `expr.Template`, the general path and the oracle of the fast one (test/metamorphic.zig).
//! Default templates are default_line.zig. A failed row returns its message (in the row
//! scratch); `out` is then unspecified past its length at entry (the caller truncates).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const elab = @import("../../entity/elab/elab.zig");
const expr = @import("../../entity/expr/expr.zig");
const dialect = @import("dialect.zig");
const plan_mod = @import("plan.zig");
const default_line = @import("default_line.zig");
const Dialect = dialect.Dialect;
const Name = dialect.Name;
const NONE = dialect.NONE;
const List = dialect.List;
const Elab = elab.Elab;
const Plan = plan_mod.Plan;
const Plans = plan_mod.Plans;
const Source = plan_mod.Source;
const COMPUTED = elab.tables.COMPUTED;
const DEFAULT = elab.tables.DEFAULT;

/// What every row of one lowering reads.
pub const Context = struct {
    elab: *const Elab,
    dialect: Dialect,
    /// Built from `elab` for `dialect`.
    plans: *const Plans,
};

/// One `.model` a row needs.
pub const ModelUse = struct {
    model: Name,
    /// The leaf impl row the model belongs to; always a used one.
    leaf: u32,
};

/// What once-only text the emitted rows need.
pub const Uses = struct {
    /// Per leaf impl row: some emitted row instantiates it.
    impl_used: []bool,
    /// The models of Verilog-A and d_cosim rows, row order (folded when written).
    models: std.ArrayList(ModelUse) = .empty,
};

/// How a row's connection names become text.
pub const Nets = union(enum) {
    /// Hierarchical: elab's text under the XSPICE respellings.
    hier: struct { elab: *const Elab, respellings: []const dialect.Respelling },
    /// Flat: the row's own `(net, text)` pairs; `order` indexes them sorted by (net, index).
    flat: struct { names: []const Name, texts: []const []const u8, order: []const u32 },

    /// The text of connection `n` (never `NONE`); a flat row's first pair for `n`.
    pub fn text(ns: Nets, n: Name) []const u8 {
        assert(ns == .hier or ns.flat.names.len == ns.flat.texts.len);
        assert(n != NONE);
        switch (ns) {
            .hier => |h| return dialect.spelled(h.elab, h.respellings, n),
            .flat => |f| {
                const Ctx = struct { names: []const Name, n: Name };
                const at = std.sort.partitionPoint(u32, f.order, Ctx{
                    .names = f.names,
                    .n = n,
                }, struct {
                    fn below(c: Ctx, k: u32) bool {
                        return c.names[k] < c.n;
                    }
                }.below);
                if (at == f.order.len or f.names[f.order[at]] != n) return "?";
                return f.texts[f.order[at]];
            },
        }
    }
};

/// Per-line scratch, reused across the lines of one emit; lives in the emit arena.
pub const RowScratch = struct {
    a: Allocator,
    /// Identifier texts of the slow path, one range each in `ranges`.
    texts: List = .empty,
    ranges: std.ArrayList([2]u32) = .empty,
    values: std.ArrayList(expr.Value) = .empty,
    template: expr.Scratch,
    /// The last failed row's message.
    err: List = .empty,
    uses: Uses,

    /// Empty scratch for the rows of `e`, allocating in the arena `a`.
    pub fn init(a: Allocator, e: *const Elab) Allocator.Error!RowScratch {
        assert(e.impls.cell.items.len == e.impls.index.items.len);
        const used = try a.alloc(bool, e.impls.cell.items.len);
        @memset(used, false);
        const s: RowScratch = .{ .a = a, .template = .init(a), .uses = .{ .impl_used = used } };
        assert(s.uses.impl_used.len == e.impls.index.items.len);
        return s;
    }

    /// Sets the failure message and returns it.
    pub fn fail(
        s: *RowScratch,
        comptime fmt: []const u8,
        args: anytype,
    ) Allocator.Error![]const u8 {
        assert(s.err.capacity >= s.err.items.len);
        s.err.clearRetainingCapacity();
        try s.err.print(s.a, fmt, args);
        assert(s.err.items.len > 0);
        return s.err.items;
    }
};

/// One row as the renderers see it.
pub const Row = struct {
    elab: *const Elab,
    dialect: Dialect,
    plan: *const Plan,
    /// The instance row.
    index: usize,
    /// The instance name before dialect escaping.
    name: []const u8,
    /// `cell` (definition name or leaf stem).
    cell: Name,
    iface: *const elab.Iface,
    conn: []const Name,
    nets: Nets,

    /// The connection bits of pin `pin` (empty when the row is short of them, `E012`).
    pub fn pinBits(row: *const Row, pin: usize) []const Name {
        assert(row.plan.slots.len == row.iface.pin_name.items.len);
        assert(pin < row.plan.slots.len);
        return row.plan.slots[pin].of(row.conn);
    }

    /// The param range of the row.
    pub fn params(row: *const Row) struct { usize, usize } {
        assert(row.index < row.elab.insts.name.items.len);
        const r = row.elab.paramsOf(row.index);
        assert(r[0] <= r[1]);
        return r;
    }
};

/// Appends instance row `index`'s text to `out` (no final newline unless the template writes
/// one; nothing when the template renders nothing); `name` is the instance name before
/// escaping. Returns null, or the failure message (`X0xx` from the template, `E008` for a
/// param without a value, `E013` for a lang without a default template).
pub fn line(
    ctx: Context,
    index: usize,
    name: []const u8,
    nets: Nets,
    out: *List,
    s: *RowScratch,
) Allocator.Error!?[]const u8 {
    const e = ctx.elab;
    assert(index < e.insts.name.items.len);
    assert(e.insts.param_start.items.len == e.insts.name.items.len + 1);
    const cell: Name, const iface: *const elab.Iface, const leaf: u32 =
        switch (e.insts.target.items[index]) {
            .def => |d| .{ e.defs.name.items[d], &e.cells.items[e.defs.cell.items[d]], NONE },
            .leaf => |l| blk: {
                s.uses.impl_used[l] = true;
                const f = &e.cells.items[e.impls.cell.items[l]];
                break :blk .{ f.stem, f, l };
            },
        };
    const row: Row = .{
        .elab = e,
        .dialect = ctx.dialect,
        .plan = ctx.plans.ofRow(e, index),
        .index = index,
        .name = name,
        .cell = cell,
        .iface = iface,
        .conn = e.conns(index),
        .nets = nets,
    };
    assert(row.plan.slots.len == iface.pin_name.items.len);
    switch (row.plan.form) {
        .bad => |msg| return try s.fail("{s}", .{msg}),
        .default => return default_line.defaultLine(&row, leaf, s, out),
        .template => |*t| {
            if (!(t.fast and fastOk(&row, t.sources))) return slowLine(&row, t, out, s);
            assert(t.ops.len == t.template.segmentCount());
            for (t.ops) |op| switch (op) {
                .lit => |lit| try out.appendSlice(s.a, lit),
                .src => |src| try writeSource(&row, src, s.a, out),
            };
            return null;
        },
    }
}

/// The fast form copies param texts; a `cnum` or failed value must go through the template
/// so it reports the same error.
fn fastOk(row: *const Row, sources: []const Source) bool {
    assert(sources.len == row.plan.form.template.sources.len);
    const r = row.params();
    // Elab writes one param entry per schema param, so `param` indexes stay in range.
    assert(r[1] - r[0] == row.iface.param_name.items.len);
    for (sources) |src| switch (src) {
        .param => |k| switch (row.elab.insts.param_val.items[r[0] + k]) {
            .cnum, .err, .upstream => return false,
            else => {},
        },
        else => {},
    };
    return true;
}

/// Appends the text of one identifier source (`param` copies the canonical text; `missing`
/// is the slow path's).
pub fn writeSource(row: *const Row, src: Source, a: Allocator, out: *List) Allocator.Error!void {
    const e = row.elab;
    assert(row.index < e.insts.name.items.len);
    switch (src) {
        .name => try dialect.pushIdent(a, out, row.name, row.dialect),
        .cell => try dialect.pushIdent(a, out, e.names.get(row.cell), row.dialect),
        .text => |n| try out.appendSlice(a, e.names.get(n)),
        .pins => try pushNets(row, a, out, row.conn),
        .in_pins => try dirNets(row, a, out, true),
        .out_pins => try dirNets(row, a, out, false),
        .params => {
            // A specialized subckt takes no params.
            if (e.insts.target.items[row.index] == .def) return;
            const start = out.items.len;
            const r = row.params();
            for (r[0]..r[1]) |k| {
                if (e.insts.param_flags.items[k] & (COMPUTED | DEFAULT) != 0) continue;
                if (out.items.len > start) try out.append(a, ' ');
                try out.appendSlice(a, e.names.get(e.insts.param_name.items[k]));
                try out.append(a, '=');
                try out.appendSlice(a, e.names.get(e.insts.param_text.items[k]));
            }
        },
        .pin => |p| try pushNets(row, a, out, row.pinBits(p)),
        .param => |k| {
            const r = row.params();
            assert(r[0] + k < r[1]);
            try out.appendSlice(a, e.names.get(e.insts.param_text.items[r[0] + k]));
        },
        .missing => unreachable, // plans with unknown identifiers take the slow path
    }
}

/// Renders through `expr.Template` (any hole expression).
fn slowLine(row: *const Row, t: *const plan_mod.Tmpl, out: *List, s: *RowScratch) !?[]const u8 {
    const e = row.elab;
    const n = t.sources.len;
    assert(n == t.template.program.identCount());
    // The texts of every non-param source, written once into `texts`.
    s.texts.clearRetainingCapacity();
    s.ranges.clearRetainingCapacity();
    for (t.sources) |src| {
        const start: u32 = @intCast(s.texts.items.len);
        if (src != .param and src != .missing) try writeSource(row, src, s.a, &s.texts);
        try s.ranges.append(s.a, .{ start, @intCast(s.texts.items.len) });
    }
    assert(s.texts.items.len < std.math.maxInt(u32));
    try s.values.resize(s.a, n);
    const r = row.params();
    for (t.sources, 0..) |src, i| {
        s.values.items[i] = switch (src) {
            .param => |k| e.insts.param_val.items[r[0] + k].value(&e.names) orelse {
                const pname = e.names.get(e.insts.param_name.items[r[0] + k]);
                return try s.fail("E008: param `{s}` has no value", .{pname});
            },
            .missing => {
                const id = t.template.program.identName(i);
                return try s.fail("X004: unknown identifier `{s}`", .{id});
            },
            else => .{ .str = s.texts.items[s.ranges.items[i][0]..s.ranges.items[i][1]] },
        };
    }
    var diag = expr.Diag.init(s.a);
    const o: expr.TemplateOut = .{ .gpa = s.a, .list = out };
    t.template.render(s.values.items, &s.template, o, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Expr => return try s.fail("{f}", .{diag}),
    };
    return null;
}

/// Appends `nets` space-separated in the row's dialect; an unconnected bit is `?`.
pub fn pushNets(row: *const Row, a: Allocator, out: *List, nets: []const Name) !void {
    const start = out.items.len;
    for (nets, 0..) |net, i| {
        if (i > 0) try out.append(a, ' ');
        if (net == NONE) {
            try out.append(a, '?');
        } else {
            try dialect.pushIdent(a, out, row.nets.text(net), row.dialect);
        }
    }
    assert(nets.len == 0 or out.items.len >= start + 2 * nets.len - 1);
}

/// Appends the connections of the cell's pins in the input group (`inputs`) or the other
/// one, in pin order, space-separated; alias pins are skipped (listed once, as their target).
pub fn dirNets(row: *const Row, a: Allocator, out: *List, inputs: bool) !void {
    const f = row.iface;
    assert(f.pin_alias.items.len == f.pin_name.items.len);
    const start = out.items.len;
    for (0..f.pin_name.items.len) |p| {
        if (plan_mod.isInput(f, p) != inputs or f.pin_alias.items[p] != NONE) continue;
        const bits = row.pinBits(p);
        if (bits.len > 0 and out.items.len > start) try out.append(a, ' ');
        try pushNets(row, a, out, bits);
    }
    assert(out.items.len >= start);
}
