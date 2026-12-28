//! Lowering: one `elab.Elab` and a dialect in, the `layout.Deck` out: the title, globals, bench
//! params, corner lines, bench code, the top block, the used definitions by subckt name and the
//! once-only text, every row rendered as a packed element line. The name map is built from the
//! element names the deck writes. Nothing here writes text: `emit` (`netlist.zig`) hands the deck
//! to `layout.write`, `script.zig` reads its rows itself. Allocation failure is the only error.
//!
//! Contents: `lower(gpa, scratch, e, d, map) !Deck`,
//! `lowerWith(gpa, scratch, e, d, map, plans) !Deck`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const elab = @import("../../entity/elab/elab.zig");
const dialect = @import("dialect.zig");
const layout = @import("layout.zig");
const plan = @import("plan.zig");
const inst = @import("inst.zig");
const deck = @import("deck.zig");
const once_only = @import("once_only.zig");
const block = @import("block.zig");
const NameMap = @import("name_map.zig").NameMap;
const Deck = layout.Deck;
const Elab = elab.Elab;
const Dialect = dialect.Dialect;
const NONE = dialect.NONE;

/// Lowers `e` for `d`: every row rendered as a packed element line, the name map built from the
/// element names the deck writes. The deck lives in `scratch`.
pub fn lower(
    gpa: Allocator,
    scratch: *std.heap.ArenaAllocator,
    e: *const Elab,
    d: Dialect,
    map: *NameMap,
) Allocator.Error!Deck {
    const a = scratch.allocator();
    const plans = try a.create(plan.Plans);
    plans.* = try .init(a, e, d);
    return lowerWith(gpa, scratch, e, d, map, plans);
}

/// `lower` over the plans of `e` for `d` (`plan.Plans.init(scratch, e, d)`) the caller built,
/// when it reads the rows itself afterwards.
pub fn lowerWith(
    gpa: Allocator,
    scratch: *std.heap.ArenaAllocator,
    e: *const Elab,
    d: Dialect,
    map: *NameMap,
    plans: *const plan.Plans,
) Allocator.Error!Deck {
    const a = scratch.allocator();
    const ndefs = e.defs.cell.items.len;
    assert(e.defs.inst_start.items.len == ndefs + 1);
    assert(e.defs.code_start.items.len == ndefs + 1);
    assert(e.insts.conn_start.items.len == e.insts.name.items.len + 1);
    assert(e.top == NONE or e.top < ndefs);
    const order = try defsByName(a, e);
    const ctx: inst.Context = .{ .elab = e, .dialect = d, .plans = plans };
    var w: block.Writer = try .init(gpa, a, ctx, order, map);
    var out = try deck.frame(a, e, d);
    // The top block: a bench's vars stay the top's parameters; CDL's top takes its tuple.
    if (e.top != NONE) {
        const vars = out.top.params;
        out.top = try w.defBlock(e.top);
        if (d != .cdl) out.top.params = vars;
    }
    const defs = try a.alloc(layout.Block, order.len);
    for (defs, order) |*b, def| b.* = try w.defBlock(def);
    out.defs = defs;
    const uses = try w.finish();
    try once_only.onceOnly(a, &out, e, d, uses);
    assert(out.defs.len == order.len);
    return out;
}

// ---- private ----

/// Used definitions other than the top, sorted by subckt name.
fn defsByName(a: Allocator, e: *const Elab) Allocator.Error![]u32 {
    assert(e.defs.used.items.len == e.defs.cell.items.len);
    assert(e.defs.name.items.len == e.defs.cell.items.len);
    var rows: std.ArrayList(elab.names.NameTag) = .empty;
    for (e.defs.used.items, 0..) |used, def| {
        if (!used or def == e.top) continue;
        try rows.append(a, .{ .name = e.defs.name.items[def], .tag = @intCast(def) });
    }
    e.names.sortByText(rows.items);
    const out = try a.alloc(u32, rows.items.len);
    for (out, rows.items) |*o, r| o.* = r.tag;
    assert(std.mem.indexOfScalar(u32, out, e.top) == null); // the top is written first
    return out;
}
