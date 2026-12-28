//! Edit requests as data: `Target` addresses a record, `Op` is one edit op, a `Transaction` an
//! ordered list of them, `OpError` why one failed, `Entry` one committed transaction as the undo
//! stack and the journal keep it. Edits (ops, modes, keys); `put` and positional `insert` are doc
//! amendments.
//!
//! Ops own nothing: every text lives in the arena of whoever holds the op (the caller's request, an
//! undo entry, a stage). `clone` copies an op list into another arena. An `Entry` owns two arenas:
//! `fwd` (label, forward ops) and `inv` (inverse ops), so a redo replaces the inverse without
//! growing the entry.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");
const record = @import("record.zig");
const code_mod = @import("code.zig");
const RecordBuf = record.RecordBuf;
const RecordKind = format.RecordKind;

/// The id field value that asks doc to draw a fresh id on insert.
pub const NEW_ID = "-";
/// Most ops one transaction may carry (a paste of a whole 2^22-object cell). Asserted.
pub const OPS_MAX: usize = 1 << 22;

/// Addresses one record: kind plus key (id, name, draw-order index; `"0"` for the header).
pub const Target = struct {
    kind: RecordKind,
    key: []const u8,

    /// Addresses the header.
    pub const header: Target = .{ .kind = .header, .key = "0" };

    /// Returns whether both address the same record.
    pub fn eql(a: Target, b: Target) bool {
        assert(a.key.len < 1 << 30);
        return a.kind == b.kind and std.mem.eql(u8, a.key, b.key);
    }
};

/// Whether a transaction is applied now or held for review.
pub const Mode = enum(u8) { commit, stage };

/// One edit op. Inverses: insert <-> delete, put/set_field/set_attr/remove_attr -> put of
/// the prior record, reorder -> reorder back.
pub const Op = union(enum) {
    /// Adds a record; an id field of `NEW_ID` gets a fresh id. `at`: row in an ordered
    /// table; null = after the last record of its kind.
    insert: struct { rec: RecordBuf, at: ?u32 = null },
    /// Removes a record.
    delete: Target,
    /// Replaces a record wholesale, keeping its row (ids are immutable).
    put: struct { target: Target, rec: RecordBuf },
    /// Sets positional field `index` (field 0 of an id-keyed record is immutable).
    set_field: struct { target: Target, index: u32, value: []const u8 },
    /// Replaces the line with `key` (for repeatable attributes the one whose first value
    /// matches), else appends.
    set_attr: struct { target: Target, key: []const u8, values: [][]const u8 },
    /// Removes the lines with `key` (only those whose first value is `first`, if given).
    remove_attr: struct { target: Target, key: []const u8, first: ?[]const u8 = null },
    /// Moves a record of an ordered table to row `to`.
    reorder: struct { target: Target, to: u32 },

    /// What the op changes: (kind, key text). Inserts report the payload's first field.
    pub const Subject = struct { kind: RecordKind, key: []const u8 };

    /// Returns the record this op changes.
    pub fn subject(op: *const Op) Subject {
        const s: Subject = switch (op.*) {
            .insert => |i| .{
                .kind = i.rec.kind,
                .key = if (i.rec.fields.len > 0) i.rec.fields[0] else "",
            },
            .delete => |t| .{ .kind = t.kind, .key = t.key },
            inline else => |x| .{ .kind = x.target.kind, .key = x.target.key },
        };
        assert(s.kind != .unknown);
        if (s.key.len == 0) assert(op.* == .insert); // a target always names its record
        return s;
    }

    /// Returns a deep copy in `arena`.
    pub fn clone(op: *const Op, arena: Allocator) Allocator.Error!Op {
        const out: Op = switch (op.*) {
            .insert => |i| .{ .insert = .{ .rec = try i.rec.clone(arena), .at = i.at } },
            .delete => |t| .{ .delete = try dupeTarget(arena, t) },
            .put => |p| .{ .put = .{
                .target = try dupeTarget(arena, p.target),
                .rec = try p.rec.clone(arena),
            } },
            .set_field => |f| .{ .set_field = .{
                .target = try dupeTarget(arena, f.target),
                .index = f.index,
                .value = try arena.dupe(u8, f.value),
            } },
            .set_attr => |a| .{ .set_attr = .{
                .target = try dupeTarget(arena, a.target),
                .key = try arena.dupe(u8, a.key),
                .values = try record.dupeTexts(arena, a.values),
            } },
            .remove_attr => |r| .{ .remove_attr = .{
                .target = try dupeTarget(arena, r.target),
                .key = try arena.dupe(u8, r.key),
                .first = if (r.first) |f| try arena.dupe(u8, f) else null,
            } },
            .reorder => |r| .{ .reorder = .{
                .target = try dupeTarget(arena, r.target),
                .to = r.to,
            } },
        };
        assert(std.meta.activeTag(out) == std.meta.activeTag(op.*));
        assert(out.subject().kind == op.subject().kind);
        return out;
    }

    /// Returns whether both ops are equal (kind, texts, rows).
    pub fn eql(a: *const Op, b: *const Op) bool {
        if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
        const same = switch (a.*) {
            .insert => |x| x.at == b.insert.at and x.rec.eql(&b.insert.rec),
            .delete => |t| t.eql(b.delete),
            .put => |x| x.target.eql(b.put.target) and x.rec.eql(&b.put.rec),
            .set_field => |x| x.target.eql(b.set_field.target) and x.index == b.set_field.index and
                std.mem.eql(u8, x.value, b.set_field.value),
            .set_attr => |x| x.target.eql(b.set_attr.target) and std.mem.eql(
                u8,
                x.key,
                b.set_attr.key,
            ) and
                record.textsEql(x.values, b.set_attr.values),
            .remove_attr => |x| x.target.eql(b.remove_attr.target) and
                std.mem.eql(u8, x.key, b.remove_attr.key) and optEql(x.first, b.remove_attr.first),
            .reorder => |x| x.target.eql(b.reorder.target) and x.to == b.reorder.to,
        };
        assert(!same or std.meta.activeTag(a.*) == std.meta.activeTag(b.*));
        if (same) assert(a.subject().kind == b.subject().kind);
        return same;
    }
};

/// Copies a list of ops into `arena`.
pub fn cloneOps(arena: Allocator, ops: []const Op) Allocator.Error![]Op {
    assert(ops.len <= OPS_MAX);
    const out = try arena.alloc(Op, ops.len);
    for (out, ops) |*d, *o| d.* = try o.clone(arena);
    assert(out.len == ops.len);
    return out;
}

/// Returns whether both op lists are equal.
pub fn opsEql(a: []const Op, b: []const Op) bool {
    assert(a.len <= OPS_MAX);
    if (a.len != b.len) return false;
    for (a, b) |*x, *y| if (!x.eql(y)) return false;
    return true;
}

/// An ordered list of ops on one document with an undo-menu label. Borrowed texts.
pub const Transaction = struct {
    label: []const u8,
    mode: Mode = .commit,
    /// Applied in order; resolved in place (ids drawn, values snapped).
    ops: []Op,
    /// A stage accepted or rejected whole only: `accept_part` and `reject_part` on it are
    /// refused `E043` (an agent's redraw: a wire without its device is another circuit).
    atomic: bool = false,
};

/// Why one op of a rejected transaction failed.
pub const OpError = struct {
    /// Index of the op in its transaction.
    op: u32,
    code: code_mod.Code,
};

/// One committed transaction as the undo stack and the journal keep it.
pub const Entry = struct {
    seq: u64,
    unix_ms: u64,
    /// In `fwd`.
    label: []const u8,
    /// Ops as applied (fresh ids drawn, values snapped), in `fwd`.
    forward: []Op,
    /// Ops that undo `forward`, in application order, in `inv`.
    inverse: []Op,
    fwd: std.heap.ArenaAllocator.State = .{},
    inv: std.heap.ArenaAllocator.State = .{},

    /// Builds an entry owning copies of `label`, `forward` and `inverse`.
    pub fn init(
        gpa: Allocator,
        seq: u64,
        unix_ms: u64,
        label: []const u8,
        forward: []const Op,
        inverse: []const Op,
    ) Allocator.Error!Entry {
        assert(forward.len == inverse.len);
        var e = try initForward(gpa, seq, unix_ms, label, forward);
        errdefer e.deinit(gpa);
        try e.setInverse(gpa, inverse);
        assert(e.forward.len == e.inverse.len);
        return e;
    }

    /// Builds an entry with no inverse yet (one is set by `setInverse` once it applies).
    pub fn initForward(
        gpa: Allocator,
        seq: u64,
        unix_ms: u64,
        label: []const u8,
        forward: []const Op,
    ) Allocator.Error!Entry {
        var e: Entry = .{
            .seq = seq,
            .unix_ms = unix_ms,
            .label = "",
            .forward = &.{},
            .inverse = &.{},
        };
        var fa = e.fwd.promote(gpa);
        errdefer fa.deinit();
        e.label = try fa.allocator().dupe(u8, label);
        e.forward = try cloneOps(fa.allocator(), forward);
        assert(e.forward.len == forward.len);
        e.fwd = fa.state;
        assert(e.inverse.len == 0);
        return e;
    }

    /// Replaces the inverse with a copy of `inverse` in a fresh arena.
    pub fn setInverse(e: *Entry, gpa: Allocator, inverse: []const Op) Allocator.Error!void {
        assert(inverse.len <= OPS_MAX);
        var fresh: std.heap.ArenaAllocator = .init(gpa);
        errdefer fresh.deinit();
        const ops = try cloneOps(fresh.allocator(), inverse);
        var old = e.inv.promote(gpa);
        old.deinit();
        e.inv = fresh.state;
        e.inverse = ops;
        assert(e.inverse.len == inverse.len);
    }

    /// Returns a deep copy.
    pub fn clone(e: *const Entry, gpa: Allocator) Allocator.Error!Entry {
        assert(e.forward.len == e.inverse.len);
        return init(gpa, e.seq, e.unix_ms, e.label, e.forward, e.inverse);
    }

    /// Frees both arenas.
    pub fn deinit(e: *Entry, gpa: Allocator) void {
        assert(e.seq < std.math.maxInt(u64));
        assert(e.forward.len <= OPS_MAX);
        var f = e.fwd.promote(gpa);
        f.deinit();
        var i = e.inv.promote(gpa);
        i.deinit();
        e.* = undefined;
    }

    /// Returns whether both entries are equal (seq, time, label, ops).
    pub fn eql(a: *const Entry, b: *const Entry) bool {
        assert(a.forward.len == a.inverse.len);
        return a.seq == b.seq and a.unix_ms == b.unix_ms and std.mem.eql(u8, a.label, b.label) and
            opsEql(a.forward, b.forward) and opsEql(a.inverse, b.inverse);
    }
};

fn dupeTarget(arena: Allocator, t: Target) Allocator.Error!Target {
    assert(t.kind != .unknown);
    const out: Target = .{ .kind = t.kind, .key = try arena.dupe(u8, t.key) };
    assert(out.key.len == t.key.len);
    return out;
}

fn optEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

test "entry copies its ops and replaces the inverse" {
    const gpa = std.testing.allocator;
    var keys = [_][]const u8{"x"};
    const fwd = [_]Op{.{ .set_attr = .{ .target = .header, .key = "doc", .values = &keys } }};
    const inv = [_]Op{.{ .delete = .{ .kind = .wire, .key = "0abcde" } }};
    var e = try Entry.init(gpa, 1, 0, "label", &fwd, &inv);
    defer e.deinit(gpa);
    try e.setInverse(gpa, &inv);
    var c = try e.clone(gpa);
    defer c.deinit(gpa);
    try std.testing.expect(c.eql(&e));
    try std.testing.expectEqualStrings("0", c.forward[0].subject().key);
}
