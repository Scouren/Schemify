//! Netlists: one `elab.Elab` in, out the netlist as a `sprack` Python script of builder calls only,
//! and the `NameMap` between hierarchical paths and emitted names. The xschem-layout text writer
//! stays as the oracle side and for `schemify netlist`: it is what tools/spicecmp compares SPRack's
//! output with.
//!
//! Spine: caller gates on `elab.violations` → `emit`: plan the templates → `lower` (title, globals,
//! bench params, corner lines, bench code, the top block, definitions by name, once-only text) →
//! `layout.write`. Reads elab's tables only, so every dialect sees the same values. No I/O, no
//! clock, no globals; byte-identical output on every platform. Scratch lives in a caller
//! arena reset per call; the text and the map are the caller's. Never fails but for memory: a
//! failed row is a comment line.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const elab = @import("../../entity/elab/elab.zig");
pub const dialect = @import("dialect.zig");
pub const layout = @import("layout.zig");
pub const plan = @import("plan.zig");
pub const inst = @import("inst.zig");
pub const default_line = @import("default_line.zig");
pub const deck = @import("deck.zig");
pub const once_only = @import("once_only.zig");
pub const name_map = @import("name_map.zig");
pub const name_map_walk = @import("name_map_walk.zig");
pub const name_map_build = @import("name_map_build.zig");
pub const block = @import("block.zig");
pub const flat = @import("flat.zig");
pub const py = @import("py.zig");
pub const spice_read = @import("spice_read.zig");
pub const spice_cards = @import("spice_cards.zig");
pub const script = @import("script.zig");
pub const script_rows = @import("script_rows.zig");
const lowering = @import("lower.zig");

/// See `dialect.Dialect`.
pub const Dialect = dialect.Dialect;
/// See `name_map.NameMap`.
pub const NameMap = name_map.NameMap;
/// See `layout.Lines`.
pub const Lines = layout.Lines;
/// See `layout.Deck`: a lowered elaboration.
pub const Deck = layout.Deck;
/// See `deck.compiledSource`.
pub const compiledSource = deck.compiledSource;
/// See `deck.verilogExt`.
pub const verilogExt = deck.verilogExt;
/// See `flat.emitFlat`.
pub const emitFlat = flat.emitFlat;
/// See `script.emitScript`.
pub const emitScript = script.emitScript;
/// See `script.Script`.
pub const Script = script.Script;
/// See `script.Kit`.
pub const Kit = script.Kit;
/// See `lower.lower`.
pub const lower = lowering.lower;
/// See `lower.lowerWith`.
pub const lowerWith = lowering.lowerWith;

const Elab = elab.Elab;

/// Appends the netlist of `e` in `d` to `text` and fills `map` (empty on entry; `gpa`-owned,
/// `map.deinit(gpa)`; call `map.buildIndex` before a reverse lookup). `scratch` is reset by the
/// caller after the call. Precondition: the caller gated on `e.violations`; a design with errors
/// still yields text (failed rows are comments, unconnected bits `?`). Cost: O(emitted rows +
/// connections) plus a sort of a block whose names are out of order; the hierarchy is never
/// flattened.
pub fn emit(
    gpa: Allocator,
    scratch: *std.heap.ArenaAllocator,
    e: *const Elab,
    d: Dialect,
    text: *std.ArrayList(u8),
    map: *NameMap,
) Allocator.Error!void {
    const start = text.items.len;
    const lowered = try lower(gpa, scratch, e, d, map);
    try layout.write(gpa, scratch.allocator(), &lowered, d, text);
    // The title `frame` wrote is the deck's first line.
    assert(std.mem.startsWith(u8, text.items[start..], dialect.comment(d)));
    assert(text.items[text.items.len - 1] == '\n');
}

test {
    std.testing.refAllDecls(@This());
    inline for (.{
        dialect,     layout,        plan,           inst,     default_line, deck, once_only,
        name_map,    name_map_walk, name_map_build, block,    flat,         py,   spice_read,
        spice_cards, script,        script_rows,    lowering,
    }) |m| std.testing.refAllDecls(m);
    _ = @import("test/emit.zig");
    _ = @import("test/golden.zig");
    _ = @import("test/name_map.zig");
    _ = @import("test/core.zig");
    _ = @import("test/espice.zig");
    _ = @import("test/layout.zig");
    _ = @import("test/script.zig");
    _ = @import("test/metamorphic.zig");
    _ = @import("test/perf.zig");
    _ = @import("test/oracle.zig");
}
