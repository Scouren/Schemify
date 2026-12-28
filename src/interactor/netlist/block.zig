//! Blocks: one emitted definition in; its `layout.Block` (ports, CDL tuple, component code, rows as
//! packed lines, Verilog wires) and its name-map rows out. A failed row becomes an error comment
//! with no name-map row; a row that renders nothing is no line.
//!
//! ponytail: serial; split rows into ≤ 4 parts on std.Thread if the budget fails (the text is
//! defined by row order anyway).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const elab = @import("../../entity/elab/elab.zig");
const dialect = @import("dialect.zig");
const layout = @import("layout.zig");
const inst = @import("inst.zig");
const deck = @import("deck.zig");
const Builder = @import("name_map_build.zig").Builder;
const NameMap = @import("name_map.zig").NameMap;
const Name = dialect.Name;
const NONE = dialect.NONE;
const List = dialect.List;
const Elab = elab.Elab;

/// One rendered line's row.
const Kept = struct {
    row: u32,
    /// The template rendered; a failed row is an error comment line with no name-map row.
    rendered: bool,
};

/// The lowering state of one `lower` call. Blocks must be written in name-map order (the
/// top, then `order`), the order `init` numbers them in.
pub const Writer = struct {
    ctx: inst.Context,
    a: Allocator,
    scratch: inst.RowScratch,
    /// Elab definition → name-map definition (`NONE` when not emitted).
    def_map: []u32,
    map: Builder,
    kept: std.ArrayList(Kept) = .empty,

    /// Numbers the emitted definitions (the top first when there is one, then `order`) and
    /// starts `map` for their rows. `a` is the per-emit arena.
    pub fn init(
        gpa: Allocator,
        a: Allocator,
        ctx: inst.Context,
        order: []const u32,
        map: *NameMap,
    ) !Writer {
        const e = ctx.elab;
        const def_map = try a.alloc(u32, e.defs.cell.items.len);
        @memset(def_map, NONE);
        var rows: usize = 0;
        var conns: usize = 0;
        var defs: u32 = 0;
        const top: []const u32 = if (e.top == NONE) &.{} else &.{e.top};
        for ([_][]const u32{ top, order }) |list| for (list) |d| {
            assert(def_map[d] == NONE); // listed once
            def_map[d] = defs;
            defs += 1;
            const r = e.instsOf(d);
            rows += r[1] - r[0];
            const cs = e.insts.conn_start.items;
            conns += cs[r[1]] - cs[r[0]] + e.ports(d).len;
        };
        assert(defs == order.len + top.len);
        if (e.top != NONE) assert(def_map[e.top] == 0);
        const resp = try deck.xspiceSpellings(a, e, ctx.plans, ctx.dialect);
        return .{
            .ctx = ctx,
            .a = a,
            .scratch = try .init(a, e),
            .def_map = def_map,
            .map = try .init(
                gpa,
                a,
                map,
                e,
                ctx.dialect,
                .{ .defs = defs, .rows = rows, .conns = conns, .respellings = resp },
            ),
        };
    }

    /// Definition `def`: its block (rows as lines, in row order; the writer sorts them).
    pub fn defBlock(w: *Writer, def: u32) !layout.Block {
        const e = w.ctx.elab;
        const d = w.ctx.dialect;
        assert(w.def_map[def] != NONE);
        try w.map.def(e, def, w.def_map);
        var lines: layout.Lines = .{};
        const r = e.instsOf(def);
        try render(w, r[0], r[1], &lines);
        lines.sorted = try w.recordNames(&lines);
        const rows = try w.a.alloc(u32, w.kept.items.len);
        for (rows, w.kept.items) |*x, k| x.* = k.row;
        const cs = e.defs.code_start.items;
        const code = e.defs.code.items[cs[def]..cs[def + 1]];
        const raw = try w.a.alloc([]const u8, code.len);
        for (raw, code) |*l, n| l.* = e.names.get(n);
        const b: layout.Block = .{
            .name = e.names.get(e.defs.name.items[def]),
            .ports = try deck.ports(w.a, e, def, w.map.respellings),
            .params = if (d == .cdl) try deck.cdlParams(w.a, e, def) else &.{},
            .raw = raw,
            .lines = lines,
            .rows = rows,
            .nets = if (d == .verilog) try wires(w.a, e, def) else &.{},
        };
        assert(b.ports.len == e.ports(def).len);
        return b;
    }

    /// Closes the name map; returns what the emitted rows used.
    pub fn finish(w: *Writer) !*const inst.Uses {
        assert(w.def_map.len == w.ctx.elab.defs.cell.items.len);
        assert(w.scratch.uses.impl_used.len == w.ctx.elab.impls.cell.items.len);
        try w.map.finish();
        w.map.deinit();
        return &w.scratch.uses;
    }

    /// Records the name-map row of every rendered line under the element name the deck
    /// writes; returns whether those names are in order.
    fn recordNames(w: *Writer, lines: *const layout.Lines) !bool {
        const e = w.ctx.elab;
        assert(w.kept.items.len == lines.len());
        var sorted = true;
        var prev: []const u8 = "";
        for (w.kept.items, 0..) |k, i| {
            const name = dialect.elementName(lines.get(i), w.ctx.dialect);
            sorted = sorted and std.mem.order(u8, prev, name) != .gt;
            prev = name;
            if (!k.rendered) continue;
            const child = switch (e.insts.target.items[k.row]) {
                .def => |c| w.def_map[c],
                .leaf => NONE,
            };
            try w.map.row(e, k.row, name, child);
        }
        assert(w.kept.items.len == lines.len());
        return sorted;
    }
};

/// Renders rows `from..to` of one block into `lines`; `w.kept` gets one entry per line.
fn render(w: *Writer, from: usize, to: usize, lines: *layout.Lines) !void {
    const e = w.ctx.elab;
    const a = w.a;
    assert(to <= e.insts.name.items.len);
    assert(to <= std.math.maxInt(u32)); // `Kept.row` narrows a row index
    w.kept.clearRetainingCapacity();
    try lines.text.ensureTotalCapacity(a, 48 * (to - from));
    try lines.ends.ensureTotalCapacity(a, to - from);
    try w.kept.ensureTotalCapacity(a, to - from);
    const nets: inst.Nets = .{ .hier = .{ .elab = e, .respellings = w.map.respellings } };
    for (from..to) |r| {
        if (e.insts.ignore.items[r] != .no) continue;
        const local = e.names.get(e.insts.name.items[r]);
        const start = lines.text.items.len;
        const failed = try inst.line(w.ctx, r, local, nets, &lines.text, &w.scratch);
        if (failed) |msg| {
            lines.text.shrinkRetainingCapacity(start);
            try pushError(a, &lines.text, w.ctx.dialect, local, msg);
        } else if (lines.text.items.len == start) continue; // renders nothing
        // The deck copies a block's lines whole, newlines included.
        if (lines.text.items[lines.text.items.len - 1] != '\n') try lines.text.append(a, '\n');
        try lines.endLine(a);
        try w.kept.append(a, .{ .row = @intCast(r), .rendered = failed == null });
    }
    assert(w.kept.items.len == lines.len());
}

/// Appends the comment a failed row is written as: `* error in <name>: <message>`.
fn pushError(
    a: Allocator,
    out: *List,
    d: dialect.Dialect,
    local: []const u8,
    msg: []const u8,
) !void {
    const start = out.items.len;
    try out.print(a, "{s} error in {s}: ", .{ dialect.comment(d), local });
    for (msg) |c| try out.append(a, if (c == '\n') ' ' else c);
    assert(out.items.len > start);
    assert(std.mem.indexOfScalar(u8, out.items[start..], '\n') == null);
}

/// Verilog: every net of definition `def`'s emitted rows that is not a port, by name.
fn wires(a: Allocator, e: *const Elab, def: u32) ![]const []const u8 {
    assert(def < e.defs.cell.items.len);
    assert(e.insts.conn_start.items.len == e.insts.name.items.len + 1);
    var ws: std.ArrayList(Name) = .empty;
    const r = e.instsOf(def);
    for (r[0]..r[1]) |row| {
        if (e.insts.ignore.items[row] != .no) continue;
        for (e.conns(row)) |n| if (n != NONE) try ws.append(a, n);
    }
    std.mem.sort(Name, ws.items, {}, std.sort.asc(Name));
    const ports = try a.dupe(Name, e.ports(def));
    std.mem.sort(Name, ports, {}, std.sort.asc(Name));
    // Both sides sorted by handle: one binary search per wire.
    var n: usize = 0;
    for (ws.items, 0..) |x, i| {
        if (i > 0 and x == ws.items[i - 1]) continue;
        if (std.sort.binarySearch(Name, ports, x, dialect.orderName) != null) continue;
        ws.items[n] = x;
        n += 1;
    }
    const kept = ws.items[0..n];
    e.names.sort(kept);
    const out = try a.alloc([]const u8, n);
    for (out, kept) |*t, x| t.* = e.names.get(x);
    assert(out.len == kept.len);
    return out;
}
