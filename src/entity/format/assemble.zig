//! Merge assembly: a merge `Plan` -> the merged `Document` and its conflict spans, rank by
//! rank (rank 2 as one positional block, the other ranks by merged identity order). Owns the
//! assembled document while the merge writes it; everything lives in the merge's arena.
//! Allocation failure is `error.OutOfMemory`; plan inconsistencies are asserts.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const builder = @import("builder.zig");
const identity = @import("identity.zig");
const lines = @import("lines.zig");
const merge = @import("merge.zig");
const schema = @import("schema.zig");
const writer = @import("writer.zig");

const Document = document.Document;
const Docs = merge.Docs;
const Ident = identity.Ident;
const Plan = merge.Plan;
const NONE = document.NONE;
const KEEP = identity.KEEP;
const O = lines.O;
const A = lines.A;
const B = lines.B;

/// The merged document under construction and its conflict spans (in record order).
const Assembly = struct {
    doc: Document,
    spans: std.ArrayList(writer.ConflictSpan) = .empty,
};

/// Writes the merged records rank by rank; rank `conflict_rank` (null: none) is written as
/// one conflict block of ours' and theirs' records.
pub fn assemble(
    scratch: Allocator,
    docs: Docs,
    plan: *const Plan,
    conflict_rank: ?u8,
) Allocator.Error!Assembly {
    if (conflict_rank) |r| assert(r <= schema.RANK_MAX);
    const head_side: u8 = switch (plan.header) {
        .take => |s| s,
        .merged => |m| m.fields,
        .conflict, .drop => A,
    };
    const head = docs[head_side];
    var out: Assembly = .{ .doc = builder.bare("", head.getVersion(), head.fileKind()) };
    try emit(scratch, &out, docs, plan, .{ 0, 0, 0 }, plan.header);
    for (0..schema.RANK_MAX + 1) |ri| {
        const rank: u8 = @intCast(ri);
        var blocks: [3][]const u32 = undefined;
        for (&blocks, 0..) |*blk, s| blk.* = plan.by_rank[s].block(rank);
        if (conflict_rank == rank) {
            try pushConflict(scratch, &out, docs, blocks[A], blocks[B]);
        } else if (rank == schema.RANK_POSITIONAL) {
            try assemblePositional(scratch, &out, docs, blocks);
        } else {
            try assembleOrdered(scratch, &out, docs, plan, blocks, rank);
        }
    }
    assert(out.doc.recordKind(0) == .header);
    return out;
}

const BlockEq = struct {
    docs: Docs,
    blocks: [3][]const u32,
    /// Whether sides `x` and `y` hold the same rank block (pairwise `recordEq`).
    pub fn eq(c: BlockEq, x: usize, y: usize) bool {
        assert(x < 3);
        assert(y < 3);
        if (c.blocks[x].len != c.blocks[y].len) return false;
        for (c.blocks[x], c.blocks[y]) |p, q| {
            if (!document.recordEq(c.docs[x], p, c.docs[y], q)) return false;
        }
        return true;
    }
};

/// Rank 2 (symbol graphics) merges as one block by the pick rule.
fn assemblePositional(
    scratch: Allocator,
    out: *Assembly,
    docs: Docs,
    blocks: [3][]const u32,
) Allocator.Error!void {
    assert(out.doc.recordCount() >= 1);
    for (blocks, docs) |blk, d| for (blk) |r| {
        const k = d.recordKind(r);
        assert(k == .unknown or k.rank() == schema.RANK_POSITIONAL);
    };
    if (merge.pick3(BlockEq{ .docs = docs, .blocks = blocks })) |s| {
        for (blocks[s]) |r| _ = try builder.copyRecordAny(&out.doc, scratch, docs[s], r);
    } else {
        try pushConflict(scratch, out, docs, blocks[A], blocks[B]);
    }
}

fn isUnknown(d: *const Document, r: u32) bool {
    assert(r > 0);
    assert(r < d.recordCount());
    return d.recordKind(r) == .unknown;
}

fn identLess(_: void, x: u32, y: u32) bool {
    assert(x != NONE);
    assert(y != NONE);
    return x < y;
}

/// A file-order or sorted rank: merges the order of the identities, then emits each. In a
/// sorted rank known kinds go first by identity and only `unknown` records keep a file order.
fn assembleOrdered(
    scratch: Allocator,
    out: *Assembly,
    docs: Docs,
    plan: *const Plan,
    blocks: [3][]const u32,
    rank: u8,
) Allocator.Error!void {
    assert(rank != schema.RANK_POSITIONAL);
    assert(rank <= schema.RANK_MAX);
    const sorted = out.doc.fileKind().rankSorted(rank);
    var seqs: [3][]const u32 = undefined;
    for (&seqs, 0..) |*seq, s| {
        const ids = try scratch.alloc(u32, blocks[s].len);
        var n: usize = 0;
        for (blocks[s]) |r| if (!sorted or !isUnknown(docs[s], r)) {
            ids[n] = plan.ident_of[s][r];
            n += 1;
        };
        if (sorted) std.mem.sortUnstable(u32, ids[0..n], {}, identLess);
        if (sorted) for (blocks[s]) |r| if (isUnknown(docs[s], r)) {
            ids[n] = plan.ident_of[s][r];
            n += 1;
        };
        assert(n == ids.len);
        seq.* = ids;
    }
    if (try identity.mergeSeq(scratch, seqs, plan.flags)) |order| {
        for (order) |i| try emit(scratch, out, docs, plan, plan.idents[i], plan.outcomes[i]);
    } else if (sorted) {
        // Only the `unknown` records' file order can conflict here: known kinds merge by
        // identity, and the unknown ones (written after them) form the conflict block, so it
        // stays contiguous in canonical order (fuzz crash dceebe51).
        var known: std.ArrayList(u32) = .empty;
        try known.ensureTotalCapacity(scratch, seqs[O].len + seqs[A].len + seqs[B].len);
        for (seqs) |seq| for (seq) |i| {
            const recs = plan.idents[i];
            const s: usize = if (recs[A] != NONE) A else if (recs[B] != NONE) B else O;
            const kept = plan.flags[i] & KEEP != 0;
            if (kept and !isUnknown(docs[s], recs[s])) known.appendAssumeCapacity(i);
        };
        std.mem.sortUnstable(u32, known.items, {}, identLess);
        for (known.items, 0..) |i, k| {
            if (k > 0 and known.items[k - 1] == i) continue;
            try emit(scratch, out, docs, plan, plan.idents[i], plan.outcomes[i]);
        }
        var side: [3][]const u32 = undefined;
        for ([_]usize{ A, B }) |s| {
            var unknown: std.ArrayList(u32) = .empty;
            try unknown.ensureTotalCapacity(scratch, blocks[s].len);
            for (blocks[s]) |r| if (isUnknown(docs[s], r)) unknown.appendAssumeCapacity(r);
            side[s] = unknown.items;
        }
        try pushConflict(scratch, out, docs, side[A], side[B]);
    } else {
        try pushConflict(scratch, out, docs, blocks[A], blocks[B]);
    }
}

/// Appends the merged form of one identity.
fn emit(
    scratch: Allocator,
    out: *Assembly,
    docs: Docs,
    plan: *const Plan,
    recs: Ident,
    outcome: merge.Outcome,
) Allocator.Error!void {
    const before = out.doc.recordCount();
    const spans = out.spans.items;
    const none: writer.ConflictSpan = .{ .first = 0, .ours = 0, .theirs = 0 };
    const last = if (spans.len > 0) spans[spans.len - 1] else none;
    const spans_end = last.first + last.ours + last.theirs;
    assert(spans_end <= before);
    const doc = &out.doc;
    switch (outcome) {
        .drop => {},
        .take => |s| _ = try builder.copyRecordAny(doc, scratch, docs[s], recs[s]),
        .merged => |m| {
            _ = try builder.beginLike(doc, scratch, docs[A], recs[A]);
            try builder.copyComments(doc, scratch, docs[m.comments], recs[m.comments]);
            try builder.copyFields(doc, scratch, docs[m.fields], recs[m.fields]);
            for (plan.pick_attrs[m.attrs_start..m.attrs_end]) |p| try builder.copyAttr(
                doc,
                scratch,
                docs[p.side],
                p.index,
            );
            for (plan.pick_lines[m.lines_start..m.lines_end]) |p| {
                const d = docs[p.side];
                try builder.pushVerbatim(doc, scratch, d.text(d.verbatim.items[p.index]));
            }
        },
        .conflict => |c| {
            const pair = [2]u32{ c.ours, c.theirs };
            const ours = pair[0..@intFromBool(c.ours != NONE)];
            const theirs = pair[1 .. 1 + @as(usize, @intFromBool(c.theirs != NONE))];
            try pushConflict(scratch, out, docs, ours, theirs);
        },
    }
    const emitted = out.doc.recordCount() > before;
    assert((outcome == .drop) != emitted);
}

/// Copies A's `ours` records then B's `theirs` records and records the conflict span.
fn pushConflict(
    scratch: Allocator,
    out: *Assembly,
    docs: Docs,
    ours: []const u32,
    theirs: []const u32,
) Allocator.Error!void {
    assert(ours.len > 0 or theirs.len > 0);
    const first = out.doc.recordCount();
    for (ours) |r| _ = try builder.copyRecordAny(&out.doc, scratch, docs[A], r);
    for (theirs) |r| _ = try builder.copyRecordAny(&out.doc, scratch, docs[B], r);
    try out.spans.append(
        scratch,
        .{ .first = first, .ours = @intCast(ours.len), .theirs = @intCast(theirs.len) },
    );
    assert(out.doc.recordCount() == first + ours.len + theirs.len);
}
