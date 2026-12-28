//! The undo stack's byte budget: an estimate of what each entry holds (`entryBytes`), the running
//! sum kept in step with the stack (`recount`), and the trim that drops the oldest entries past
//! `UNDO_MAX` or the budget (`admit`; the newest always stays). The estimate uses Rust x86_64 sizes
//! (`String` 24, `Op` 136, `Entry` 88), so a user keeps the same depth (calibrated by golden
//! tests/fixtures/doc/entry_bytes).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const open_mod = @import("open.zig");
const project_mod = @import("project.zig");
const ops_mod = @import("ops.zig");
const record = @import("record.zig");
const Open = open_mod.Open;
const Entry = ops_mod.Entry;
const Op = ops_mod.Op;

/// Default undo byte budget per document.
pub const UNDO_BYTES_MAX: usize = 256 << 20;

/// Rust's `size_of::<String>()` on x86_64.
const STRING_BYTES = 24;
/// Rust's `size_of::<Op>()` on x86_64.
const OP_BYTES = 136;
/// Rust's `size_of::<Entry>()` on x86_64.
const ENTRY_BYTES = 88;

/// Returns the estimated bytes of `e`.
pub fn entryBytes(e: *const Entry) usize {
    assert(e.forward.len == e.inverse.len or e.inverse.len == 0);
    var n: usize = ENTRY_BYTES + string(e.label);
    for (e.forward) |*op| n += opBytes(op);
    for (e.inverse) |*op| n += opBytes(op);
    assert(n >= ENTRY_BYTES);
    return n;
}

/// Recomputes the running sum after the stack was replaced wholesale.
pub fn recount(o: *Open) void {
    var n: usize = 0;
    assert(o.undo.len <= open_mod.UNDO_MAX);
    for (0..o.undo.len) |i| n += entryBytes(o.undoAt(i));
    o.undo_bytes = n;
    assert(o.undo.len == 0 or o.undo_bytes > 0);
}

/// Drops the oldest entries past the count cap or the byte budget; the newest stays.
pub fn admit(gpa: Allocator, o: *Open) void {
    assert(o.undo.len > 0);
    var bytes = o.undo_bytes;
    // Bounded: each pass drops one entry and the stack keeps at least one.
    while (o.undo.len > 1 and (o.undo.len > open_mod.UNDO_MAX or bytes > o.undo_budget)) {
        var dropped = o.undo.popFront().?;
        bytes -= entryBytes(&dropped);
        dropped.deinit(gpa);
        o.saved_depth = if (o.saved_depth) |d| (if (d == 0) null else d - 1) else null;
    }
    o.undo_bytes = bytes;
    assert(o.undo.len <= open_mod.UNDO_MAX);
    assert(o.undo.len == 1 or o.undo_bytes <= o.undo_budget);
}

/// Sets the undo byte budget of `h` (trimming now); false for a stale handle.
pub fn setUndoBudget(
    p: *project_mod.Project,
    gpa: Allocator,
    h: open_mod.DocHandle,
    bytes: usize,
) bool {
    assert(bytes > 0);
    const o = p.openRef(h) orelse return false;
    o.undo_budget = bytes;
    if (o.undo.len > 0) admit(gpa, o);
    assert(o.undo_budget == bytes);
    return true;
}

fn opBytes(op: *const Op) usize {
    const payload: usize = switch (op.*) {
        .insert => |i| recordBytes(&i.rec),
        .delete => |t| string(t.key),
        .reorder => |r| string(r.target.key),
        .put => |p| string(p.target.key) + recordBytes(&p.rec),
        .set_field => |f| string(f.target.key) + string(f.value),
        .set_attr => |a| string(a.target.key) + string(a.key) + strings(a.values),
        .remove_attr => |r| string(r.target.key) + string(r.key) +
            if (r.first) |f| string(f) else 0,
    };
    assert(payload < 1 << 62);
    return OP_BYTES + payload;
}

fn recordBytes(r: *const record.RecordBuf) usize {
    assert(r.kind != .unknown);
    var n = strings(r.fields) + strings(r.verbatim) + strings(r.comments);
    for (r.attrs) |a| n += string(a.key) + strings(a.values);
    assert(n < 1 << 62);
    return n;
}

fn strings(list: []const []const u8) usize {
    var n: usize = 0;
    for (list) |s| n += string(s);
    assert(n >= list.len * STRING_BYTES);
    return n;
}

fn string(s: []const u8) usize {
    assert(s.len < 1 << 62);
    return STRING_BYTES + s.len;
}
