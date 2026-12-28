//! `portBits`: the port bits of an elaboration's top cell in the order the netlister connects them.
//! Pure; texts are the elaboration's.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const elab = @import("../elab/elab.zig");
const NONE = elab.values.NONE;

/// The top cell's port bits: ordinary pins (not inherited, not aliases) in table order,
/// then inherited pins; a bus expands to its bits (`d[1]`, `d[0]`).
pub fn portBits(a: Allocator, e: *const elab.Elab) Allocator.Error![]const []const u8 {
    assert(e.cells.items.len > 0);
    const f = &e.cells.items[0];
    const n = f.pin_name.items.len;
    assert(f.pin_inherit.items.len == n);
    assert(f.pin_alias.items.len == n);
    var out: std.ArrayList([]const u8) = try .initCapacity(a, f.pin_bits.items.len);
    for ([_]bool{ false, true }) |inherited| {
        for (0..n) |p| {
            const inh = f.pin_inherit.items[p] != elab.names.NONE;
            if (inh != inherited) continue;
            if (!inh and f.pin_alias.items[p] != NONE) continue;
            for (f.bits(p)) |b| out.appendAssumeCapacity(e.names.get(b));
        }
    }
    assert(out.items.len >= f.bits_total); // every ordinary bit is a port
    return out.items;
}
