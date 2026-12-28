//! Record and attribute identity: documents -> identity tables joined across sides, identity orders
//! -> one merged order, and same-id adds -> re-ided theirs. Owns nothing; results are allocated
//! with the caller's allocator (merge and diff pass a per-call arena). Allocation failure is
//! `error.OutOfMemory`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const builder = @import("builder.zig");
const id = @import("id.zig");
const lines = @import("lines.zig");

const Document = document.Document;
const Str = document.Str;
const NONE = document.NONE;
const A = lines.A;
const B = lines.B;
const O = lines.O;

/// Presence bits (`1 << side`) plus this one: the identity survives the merge.
pub const KEEP: u8 = 8;
/// Flags of an identity present on all sides and kept.
const COMMON: u8 = 1 | 2 | 4 | KEEP;

/// One identity: its record or attribute index on each side, or `NONE`.
pub const Ident = [3]u32;

/// A row's identity key: (kind, word, k0, k1) for records, (0, key, first value or "", "") for
/// attribute lines. Compared field by field, strings bytewise.
const Key = struct {
    s: [3][]const u8,
    kind: u8,

    fn order(a: Key, b: Key) std.math.Order {
        assert(a.s.len == 3);
        assert(b.s.len == 3);
        if (a.kind != b.kind) return std.math.order(a.kind, b.kind);
        for (a.s, b.s) |x, y| {
            const o = std.mem.order(u8, x, y);
            if (o != .eq) return o;
        }
        return .eq;
    }
};

/// One record or attribute line of one side.
const Row = struct { key: Key, ordinal: u32, index: u32, side: u8 };

/// Identity table over the non-header records of up to three documents, in key order
/// (kind, word, key, occurrence). Caller frees.
pub fn join(gpa: Allocator, docs: []const *const Document) Allocator.Error![]Ident {
    assert(docs.len <= 3);
    var total: usize = 0;
    for (docs) |d| total += d.recordCount() - 1;
    const rows = try gpa.alloc(Row, total);
    defer gpa.free(rows);
    var n: usize = 0;
    for (docs, 0..) |d, side| {
        for (1..d.recordCount()) |ri| {
            const r: u32 = @intCast(ri);
            const kind = d.recordKind(r);
            assert(kind != .header);
            const key = d.recordKey(r);
            rows[n] = .{
                .key = .{ .kind = @backingInt(kind), .s = .{ d.recordWord(r), key.k0, key.k1 } },
                .ordinal = 0,
                .side = @intCast(side),
                .index = r,
            };
            n += 1;
        }
    }
    assert(n == total);
    return group(gpa, rows);
}

/// Identity table over the attribute lines of `recs[s]` on each side. A repeatable known
/// attribute is identified by key and first value, anything else by key. Caller frees.
pub fn joinAttrs(
    gpa: Allocator,
    docs: []const *const Document,
    recs: Ident,
) Allocator.Error![]Ident {
    assert(docs.len <= 3);
    for (recs[docs.len..]) |r| assert(r == NONE);
    var total: usize = 0;
    for (docs, 0..) |d, side| {
        if (recs[side] != NONE) total += d.attrs(recs[side]).len();
    }
    const rows = try gpa.alloc(Row, total);
    defer gpa.free(rows);
    var n: usize = 0;
    for (docs, 0..) |d, side| {
        if (recs[side] == NONE) continue;
        const sch = d.recordKind(recs[side]).schema();
        const range = d.attrs(recs[side]);
        var a = range.start;
        while (a < range.end) : (a += 1) {
            const key = d.attrKey(a);
            const repeat = if (sch.attr(key)) |hit| hit.schema.repeat else false;
            const disc = if (repeat) d.attrValue(a, 0) orelse "" else "";
            rows[n] = .{
                .key = .{ .kind = 0, .s = .{ key, disc, "" } },
                .ordinal = 0,
                .side = @intCast(side),
                .index = a,
            };
            n += 1;
        }
    }
    assert(n == total);
    return group(gpa, rows);
}

/// Assigns occurrence ordinals per side and groups rows with equal (key, ordinal) across
/// sides; returns, in key order, each identity's index per side.
fn group(gpa: Allocator, rows: []Row) Allocator.Error![]Ident {
    std.mem.sortUnstable(Row, rows, {}, bySide);
    for (1..@max(rows.len, 1)) |i| {
        if (rows[i - 1].side == rows[i].side and Key.order(rows[i - 1].key, rows[i].key) == .eq) {
            rows[i].ordinal = rows[i - 1].ordinal + 1;
        }
    }
    std.mem.sortUnstable(Row, rows, {}, byKey);
    var out: std.ArrayList(Ident) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, rows.len);
    var ident: Ident = .{ NONE, NONE, NONE };
    for (rows, 0..) |row, i| {
        const same = i > 0 and rows[i - 1].ordinal == row.ordinal and
            Key.order(rows[i - 1].key, row.key) == .eq;
        if (i > 0 and !same) {
            out.appendAssumeCapacity(ident);
            ident = .{ NONE, NONE, NONE };
        }
        assert(ident[row.side] == NONE);
        ident[row.side] = row.index;
    }
    if (rows.len > 0) out.appendAssumeCapacity(ident);
    assert(out.items.len <= rows.len);
    return out.toOwnedSlice(gpa);
}

fn bySide(_: void, a: Row, b: Row) bool {
    assert(a.side < 3);
    assert(b.side < 3);
    if (a.side != b.side) return a.side < b.side;
    const o = Key.order(a.key, b.key);
    if (o != .eq) return o == .lt;
    return a.index < b.index;
}

fn byKey(_: void, a: Row, b: Row) bool {
    assert(a.side < 3);
    assert(b.side < 3);
    const o = Key.order(a.key, b.key);
    if (o != .eq) return o == .lt;
    if (a.ordinal != b.ordinal) return a.ordinal < b.ordinal;
    return a.side < b.side;
}

/// A kept identity outside the base order, placed after its anchor. Field order is the sort
/// order: anchor, run, position in the run, identity (symmetric in A and B).
const Anchored = struct { anchor: u32, run_first: u32, offset: u32, identity: u32 };

fn anchoredLess(_: void, a: Anchored, b: Anchored) bool {
    assert(a.identity != NONE);
    assert(b.identity != NONE);
    if (a.anchor != b.anchor) return a.anchor < b.anchor;
    if (a.run_first != b.run_first) return a.run_first < b.run_first;
    if (a.offset != b.offset) return a.offset < b.offset;
    return a.identity < b.identity;
}

/// Merges three orderings of identities. `flags[i]` holds presence bits and `KEEP`. The
/// identities kept on all sides form the base order (B's when A kept O's, else A's); every
/// other kept identity is anchored after the nearest common identity before it on its own
/// side. Returns null when A and B both reordered the common identities, differently.
pub fn mergeSeq(gpa: Allocator, seqs: [3][]const u32, flags: []const u8) Allocator.Error!?[]u32 {
    for (seqs) |s| for (s) |x| assert(x < flags.len);
    const buf = try gpa.alloc(u32, seqs[O].len + seqs[A].len + seqs[B].len);
    defer gpa.free(buf);
    var ord: [3][]const u32 = undefined;
    var used: usize = 0;
    for (&ord, seqs) |*o, s| {
        const start = used;
        for (s) |x| if (flags[x] & COMMON == COMMON) {
            buf[used] = x;
            used += 1;
        };
        o.* = buf[start..used];
    }
    const eqs = std.mem.eql;
    const base = if (eqs(u32, ord[A], ord[O]))
        ord[B]
    else if (eqs(u32, ord[B], ord[O]) or eqs(u32, ord[B], ord[A]))
        ord[A]
    else
        return null;
    const anchor_of = try gpa.alloc(u32, flags.len);
    defer gpa.free(anchor_of);
    @memset(anchor_of, NONE);
    for (base, 0..) |x, p| anchor_of[x] = @intCast(p + 1);
    var entries: std.ArrayList(Anchored) = .empty;
    defer entries.deinit(gpa);
    try entries.ensureTotalCapacity(gpa, seqs[A].len + seqs[B].len);
    for ([_]usize{ A, B }) |side| {
        var anchor: u32 = 0;
        var first: u32 = NONE;
        var offset: u32 = 0;
        for (seqs[side]) |x| {
            if (flags[x] & COMMON == COMMON) {
                anchor = anchor_of[x];
                assert(anchor != NONE);
                first = NONE;
            } else if (flags[x] & KEEP != 0) {
                if (first == NONE) {
                    first = x;
                    offset = 0;
                } else {
                    offset += 1;
                }
                entries.appendAssumeCapacity(.{
                    .anchor = anchor,
                    .run_first = first,
                    .offset = offset,
                    .identity = x,
                });
            }
        }
    }
    std.mem.sortUnstable(Anchored, entries.items, {}, anchoredLess);
    return try emitSeq(gpa, base, entries.items, flags);
}

/// Emits the base order with each anchor's entries after it, each identity once.
fn emitSeq(
    gpa: Allocator,
    base: []const u32,
    entries: []const Anchored,
    flags: []const u8,
) Allocator.Error![]u32 {
    const emitted = try gpa.alloc(bool, flags.len);
    defer gpa.free(emitted);
    @memset(emitted, false);
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, base.len + entries.len);
    var e: usize = 0;
    for (0..base.len + 1) |anchor| {
        if (anchor > 0) out.appendAssumeCapacity(base[anchor - 1]);
        while (e < entries.len and entries[e].anchor == anchor) : (e += 1) {
            const x = entries[e].identity;
            if (!emitted[x]) out.appendAssumeCapacity(x);
            emitted[x] = true;
        }
    }
    assert(e == entries.len);
    for (out.items) |x| assert(flags[x] & KEEP != 0);
    return out.toOwnedSlice(gpa);
}

const IdRow = id.IdRow;

fn rowKey(row: IdRow) u128 {
    return row.key;
}

/// Sorted rows (id key, record) of `d`'s known id-keyed records with a legal id.
fn idRows(gpa: Allocator, d: *const Document) Allocator.Error![]IdRow {
    assert(d.recordCount() >= 1);
    assert(d.recordKind(0) == .header);
    var rows: std.ArrayList(IdRow) = .empty;
    errdefer rows.deinit(gpa);
    try rows.ensureTotalCapacity(gpa, d.recordCount());
    for (1..d.recordCount()) |ri| {
        const r: u32 = @intCast(ri);
        const kind = d.recordKind(r);
        if (kind.keyRule() != .id or kind == .unknown) continue;
        const key = id.idSortKey(d.field(r, 0) orelse "") orelse continue;
        rows.appendAssumeCapacity(.{ .key = key, .record = r });
    }
    std.mem.sortUnstable(IdRow, rows.items, {}, id.idRowLess);
    return rows.toOwnedSlice(gpa);
}

/// The record a key finds (Rust's `binary_search`: the last of equal keys).
fn find(rows: []const IdRow, key: u128) ?u32 {
    assert(key >> 69 == 0);
    const i = document.searchLast(IdRow, rows, key, rowKey) orelse return null;
    return rows[i].record;
}

/// The id set `freshId` must avoid during a re-id.
const Taken = struct {
    rows: [3][]const IdRow,
    assigned: *const std.AutoHashMapUnmanaged(u128, void),

    /// Whether `c` is an id of O, A or B, or one this re-id already drew.
    pub fn isTaken(t: Taken, c: []const u8) bool {
        assert(c.len == id.ID_LEN_NEW);
        const k = id.idSortKey(c) orelse unreachable; // generated ids are legal
        for (t.rows) |rows| if (find(rows, k) != null) return true;
        return t.assigned.contains(k);
    }
};

const Rename = struct { old: u128, new: Str };

fn renameKey(r: Rename) u128 {
    return r.old;
}

/// When A and B both added a record with the same id but different content, returns a copy
/// of `b` where that record has a fresh id (seeded from the old id, so deterministic) and
/// every id field or id reference to it is rewritten; null when nothing collides.
// tidy: allow-fn(allocation-in-loop) collisions are rare; amortized growth
pub fn reidCollisions(
    gpa: Allocator,
    o: *const Document,
    a: *const Document,
    b: *const Document,
) Allocator.Error!?Document {
    const io = try idRows(gpa, o);
    defer gpa.free(io);
    const ia = try idRows(gpa, a);
    defer gpa.free(ia);
    const ib = try idRows(gpa, b);
    defer gpa.free(ib);
    var colliding: std.ArrayList(IdRow) = .empty;
    defer colliding.deinit(gpa);
    for (ib) |row| {
        if (find(io, row.key) != null) continue;
        const ra = find(ia, row.key) orelse continue;
        if (document.recordEq(a, ra, b, row.record)) continue;
        // One rename per id: a duplicate id in `b` (W001) is renamed with its first occurrence.
        const last = colliding.getLastOrNull();
        if (last != null and last.?.key == row.key) continue;
        try colliding.append(gpa, row);
    }
    if (colliding.items.len == 0) return null;
    var nb = try b.clone(gpa);
    errdefer nb.deinit(gpa);
    var assigned: std.AutoHashMapUnmanaged(u128, void) = .empty;
    defer assigned.deinit(gpa);
    try assigned.ensureTotalCapacity(gpa, @intCast(colliding.items.len));
    const renames = try gpa.alloc(Rename, colliding.items.len);
    defer gpa.free(renames);
    for (colliding.items, renames) |row, *rename| {
        const old = b.field(row.record, 0) orelse unreachable;
        var rng: id.IdRng = .init(id.fnv1a64(id.FNV_OFFSET, old));
        const new = id.freshId(&rng, Taken{ .rows = .{ io, ia, ib }, .assigned = &assigned });
        const fresh = assigned.getOrPutAssumeCapacity(id.idSortKey(&new.bytes).?);
        assert(!fresh.found_existing);
        rename.* = .{ .old = row.key, .new = try builder.intern(&nb, gpa, &new.bytes) };
    }
    for (1..renames.len) |i| assert(renames[i - 1].old < renames[i].old);
    renameIds(&nb, renames);
    assert(nb.recordCount() == b.recordCount());
    return nb;
}

fn renamed(doc: *const Document, renames: []const Rename, s: Str) ?Str {
    assert(renames.len > 0);
    const key = id.idSortKey(doc.text(s)) orelse return null;
    const i = document.searchLast(Rename, renames, key, renameKey) orelse return null;
    return renames[i].new;
}

/// Replaces every `id`/`id_ref` field and known `id_ref` attribute value whose id is an old
/// key of `renames` (sorted by it) with the new id. One pass, O(fields log renames).
fn renameIds(doc: *Document, renames: []const Rename) void {
    assert(renames.len > 0);
    var rewritten: usize = 0;
    for (0..doc.recordCount()) |ri| {
        const r: u32 = @intCast(ri);
        const sch = doc.recordKind(r).schema();
        const fields = doc.fieldRange(r);
        for (fields.start..fields.end) |f| {
            const ty = sch.fields.ty(f - fields.start) orelse continue;
            if (ty != .id and ty != .id_ref) continue;
            if (renamed(doc, renames, doc.fields.items[f])) |new| {
                doc.fields.items[f] = new;
                rewritten += 1;
            }
        }
        const range = doc.attrs(r);
        var a = range.start;
        while (a < range.end) : (a += 1) {
            const hit = sch.attr(doc.attrKey(a)) orelse continue;
            const values = doc.valueRange(a);
            for (values.start..values.end) |v| {
                const ty = hit.schema.shape.ty(v - values.start) orelse continue;
                if (ty != .id_ref) continue;
                if (renamed(
                    doc,
                    renames,
                    doc.attr_values.items[v],
                )) |new| doc.attr_values.items[v] = new;
            }
        }
    }
    assert(rewritten >= renames.len);
}
