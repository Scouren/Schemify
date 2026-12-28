//! Record-level three-way merge: base O, ours A, theirs B -> canonical text with conflict blocks.
//! Spine: `reidCollisions` -> `Plan.init` (identity table over O, A, B; `decide` per identity,
//! `mergeRecord` per attribute line, `diff3` per verbatim line) -> `assemble` per rank -> the
//! kind-rule check (a clean result that breaks them is assembled again with rank 1 as one conflict)
//! -> end-of-file comments -> `writeSpans`. Owns nothing: every temporary lives in a per-call arena
//! over `gpa`; the text is appended to the caller's list, which is restored on `error.OutOfMemory`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const diag = @import("diag.zig");
const document = @import("document.zig");
const identity = @import("identity.zig");
const lines = @import("lines.zig");
const reader = @import("reader.zig");
const schema = @import("schema.zig");
const writer = @import("writer.zig");
const assemble_mod = @import("assemble.zig");

const Document = document.Document;
const Ident = identity.Ident;
const Pick = lines.Pick;
const NONE = document.NONE;
const KEEP = identity.KEEP;
const O = lines.O;
const A = lines.A;
const B = lines.B;

/// The three inputs, `[o, a, b]`.
pub const Docs = [3]*const Document;

/// What happens to one identity.
pub const Outcome = union(enum) {
    drop,
    take: u8,
    merged: MergedRecord,
    /// Record indices in A and B, `NONE` for a deleted side.
    conflict: struct { ours: u32, theirs: u32 },
};

/// A record assembled from components of different sides; ranges index `Plan.pick_attrs`
/// and `Plan.pick_lines`.
const MergedRecord = struct {
    attrs_start: u32,
    attrs_end: u32,
    lines_start: u32,
    lines_end: u32,
    fields: u8,
    comments: u8,
};

/// One side's non-header records grouped by the rank of their identity, file order kept.
pub const Ranked = struct {
    records: []u32,
    start: [schema.RANK_MAX + 2]u32,

    /// Returns the records of rank `rank`.
    pub fn block(r: *const Ranked, rank: u8) []const u32 {
        assert(r.start[rank] <= r.start[rank + 1]);
        assert(rank <= schema.RANK_MAX);
        return r.records[r.start[rank]..r.start[rank + 1]];
    }
};

/// Every decision the merge makes before writing, shared by both `assemble` passes.
pub const Plan = struct {
    idents: []const Ident,
    outcomes: []const Outcome,
    /// Per identity: presence bits and `KEEP`.
    flags: []const u8,
    /// `ident_of[s][r]`: the identity of side `s`'s record `r`.
    ident_of: [3][]const u32,
    by_rank: [3]Ranked,
    header: Outcome,
    pick_attrs: []const Pick,
    pick_lines: []const Pick,
};

/// Three-way merges `a` (ours) and `b` (theirs) against their ancestor `o`, appending the canonical
/// merged text to `out`; returns the number of conflict blocks (0: clean). Records match by
/// identity (occurrence separates duplicates) and merge per component; rank-2 graphics merge as one
/// block; a re-id gives B's colliding adds fresh ids. Properties: `merge3(o, a, o)` and
/// `merge3(o, o, a)` write `a`; clean merges commute in `a` and `b`. O(n log n) in records.
pub fn merge3(
    gpa: Allocator,
    o: *const Document,
    a: *const Document,
    b: *const Document,
    out: *std.ArrayList(u8),
) Allocator.Error!u32 {
    for ([_]*const Document{ o, a, b }) |d| {
        assert(d.recordCount() >= 1);
        assert(d.recordKind(0) == .header);
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    var reided = try identity.reidCollisions(scratch, o, a, b);
    const theirs: *const Document = if (reided) |*d| d else b;
    const docs: Docs = .{ o, a, theirs };
    const plan = try planMerge(scratch, docs);
    var result = try assemble_mod.assemble(scratch, docs, &plan, null);
    // Both sides keeping the kind rules makes a broken result the merge's doing.
    const clean = result.spans.items.len == 0;
    const sides_hold = try kindRulesHold(scratch, a) and try kindRulesHold(scratch, theirs);
    if (clean and sides_hold and !try kindRulesHold(scratch, &result.doc)) {
        result = try assemble_mod.assemble(scratch, docs, &plan, schema.RecordKind.impl.rank());
        assert(result.spans.items.len > 0);
    }
    const eof_split = try mergeEof(scratch, docs, &result.doc);
    const before = out.items.len;
    errdefer out.shrinkRetainingCapacity(before);
    try writer.writeSpans(gpa, &result.doc, result.spans.items, eof_split, out);
    const conflicts: u32 = @intCast(result.spans.items.len + @intFromBool(eof_split != null));
    // Markers are the only lines that can start with `=`.
    assert((conflicts > 0) == (std.mem.indexOf(u8, out.items[before..], "\n=======\n") != null));
    return conflicts;
}

/// Three-way pick given `ctx.eq(x, y)` over sides O, A, B: the side that changed wins, an
/// identical change takes A; null when both changed differently.
pub fn pick3(ctx: anytype) ?u8 {
    assert(A != B);
    const side: ?u8 = if (ctx.eq(A, B) or ctx.eq(O, B)) A else if (ctx.eq(O, A)) B else null;
    assert(side != null or !ctx.eq(B, A));
    return side;
}

/// Presence bits of an identity: `1 << side` for each side that has it.
pub fn presence(recs: Ident) u8 {
    assert(recs.len == 3);
    var bits: u8 = 0;
    for (recs, 0..) |r, s| {
        if (r != NONE) bits |= @as(u8, 1) << @intCast(s);
    }
    assert(bits != 0);
    return bits;
}

/// Joins the three sides by identity and decides each identity's outcome.
fn planMerge(scratch: Allocator, docs: Docs) Allocator.Error!Plan {
    for (docs) |d| assert(d.recordKind(0) == .header);
    const idents = try identity.join(scratch, &docs);
    var ident_of: [3][]u32 = undefined;
    var doc_ranks: [3][]u8 = undefined;
    for (docs, 0..) |d, s| {
        ident_of[s] = try scratch.alloc(u32, d.recordCount());
        @memset(ident_of[s], NONE);
        doc_ranks[s] = try scratch.alloc(u8, d.recordCount());
        d.ranksInto(doc_ranks[s]);
    }
    const rank_of = try scratch.alloc(u8, idents.len);
    for (idents, rank_of, 0..) |recs, *rank, i| {
        for (recs, 0..) |r, s| {
            if (r != NONE) ident_of[s][r] = @intCast(i);
        }
        rank.* = identityRank(recs, doc_ranks);
    }
    var picks: Picks = .{};
    const header = try decide(scratch, docs, .{ 0, 0, 0 }, &picks);
    const outcomes = try scratch.alloc(Outcome, idents.len);
    const flags = try scratch.alloc(u8, idents.len);
    for (idents, outcomes, flags) |recs, *outcome, *flag| {
        outcome.* = try decide(scratch, docs, recs, &picks);
        flag.* = presence(recs) | (if (outcome.* == .drop) 0 else KEEP);
    }
    var by_rank: [3]Ranked = undefined;
    for (docs, 0..) |d, s| by_rank[s] = try bucket(scratch, d.recordCount(), ident_of[s], rank_of);
    assert(outcomes.len == idents.len);
    return .{
        .idents = idents,
        .outcomes = outcomes,
        .flags = flags,
        .ident_of = .{ ident_of[0], ident_of[1], ident_of[2] },
        .by_rank = by_rank,
        .header = header,
        .pick_attrs = picks.attrs.items,
        .pick_lines = picks.lines.items,
    };
}

/// One rank per identity. Sides disagree only for `unknown` records (rank inherited from
/// their position): the side that moved the record wins (fuzz crash 13af0e2c).
fn identityRank(recs: Ident, doc_ranks: [3][]u8) u8 {
    assert(recs[O] != NONE or recs[A] != NONE or recs[B] != NONE);
    var rank: [3]?u8 = undefined;
    for (recs, &rank, 0..) |r, *v, s| v.* = if (r != NONE) doc_ranks[s][r] else null;
    const moved = rank[A] != null and rank[B] != null and rank[A].? != rank[B].?;
    const result = if (moved and rank[O] == rank[A])
        rank[B].?
    else if (rank[A]) |ra|
        ra
    else if (rank[B]) |rb|
        rb
    else
        rank[O].?;
    assert(result <= schema.RANK_MAX);
    return result;
}

/// Groups one side's non-header records by their identity's rank (a stable counting sort).
fn bucket(
    scratch: Allocator,
    count: u32,
    ident_of: []const u32,
    rank_of: []const u8,
) Allocator.Error!Ranked {
    var out: Ranked = .{ .records = try scratch.alloc(u32, count - 1), .start = @splat(0) };
    for (1..count) |r| {
        assert(ident_of[r] != NONE);
        out.start[rank_of[ident_of[r]] + 1] += 1;
    }
    for (1..out.start.len) |i| out.start[i] += out.start[i - 1];
    var next = out.start;
    for (1..count) |r| {
        const rank = rank_of[ident_of[r]];
        out.records[next[rank]] = @intCast(r);
        next[rank] += 1;
    }
    assert(out.start[out.start.len - 1] == count - 1);
    return out;
}

/// Picks shared by every merged record; each index is into that side's document.
const Picks = struct {
    attrs: std.ArrayList(Pick) = .empty,
    lines: std.ArrayList(Pick) = .empty,
};

const RecEq = struct {
    docs: Docs,
    recs: Ident,
    /// Whether sides `x` and `y` hold identical records (`recordEq`).
    pub fn eq(c: RecEq, x: usize, y: usize) bool {
        assert(x < 3);
        assert(y < 3);
        return document.recordEq(c.docs[x], c.recs[x], c.docs[y], c.recs[y]);
    }
};

/// Equality of one component (`fields`, `comments`, `verbatim`) across sides.
const PartEq = struct {
    docs: Docs,
    recs: Ident,
    part: enum { fields, comments, verbatim },
    fn texts(c: PartEq, s: usize) document.Texts {
        assert(s < 3);
        assert(c.recs[s] != NONE);
        return switch (c.part) {
            .fields => c.docs[s].fieldTexts(c.recs[s]),
            .comments => c.docs[s].commentTexts(c.recs[s]),
            .verbatim => c.docs[s].verbatimTexts(c.recs[s]),
        };
    }
    /// Whether sides `x` and `y` hold the same component texts.
    pub fn eq(c: PartEq, x: usize, y: usize) bool {
        assert(x < 3);
        assert(y < 3);
        return c.texts(x).eql(c.texts(y));
    }
};

fn decide(scratch: Allocator, docs: Docs, recs: Ident, picks: *Picks) Allocator.Error!Outcome {
    for (recs, docs) |r, d| assert(r == NONE or r < d.recordCount());
    const ctx: RecEq = .{ .docs = docs, .recs = recs };
    const ro = recs[O] != NONE;
    const ra = recs[A] != NONE;
    const rb = recs[B] != NONE;
    const conflict = struct {
        fn f(ours: u32, theirs: u32) Outcome {
            return .{ .conflict = .{ .ours = ours, .theirs = theirs } };
        }
    }.f;
    const outcome: Outcome = if (ro and ra and rb) blk: {
        if (pick3(ctx)) |s| break :blk .{ .take = s };
        const m = try mergeRecord(
            scratch,
            docs,
            recs,
            picks,
        ) orelse break :blk conflict(recs[A], recs[B]);
        break :blk .{ .merged = m };
    } else if (ro and ra)
        (if (ctx.eq(O, A)) .drop else conflict(recs[A], NONE))
    else if (ro and rb)
        (if (ctx.eq(O, B)) .drop else conflict(NONE, recs[B]))
    else if (ro)
        .drop
    else if (ra and rb)
        (if (ctx.eq(A, B)) .{ .take = A } else conflict(recs[A], recs[B]))
    else if (ra)
        .{ .take = A }
    else
        .{ .take = B };
    if (outcome == .drop) assert(ro);
    return outcome;
}

/// Merges a record all three sides have and both changed, component by component.
fn mergeRecord(
    scratch: Allocator,
    docs: Docs,
    recs: Ident,
    picks: *Picks,
) Allocator.Error!?MergedRecord {
    for (recs) |r| assert(r != NONE);
    assert(!document.recordEq(docs[A], recs[A], docs[B], recs[B]));
    const fields = pick3(PartEq{ .docs = docs, .recs = recs, .part = .fields }) orelse return null;
    const comments = pick3(PartEq{
        .docs = docs,
        .recs = recs,
        .part = .comments,
    }) orelse return null;
    var picked: std.ArrayList(Pick) = .empty;
    if (pick3(PartEq{ .docs = docs, .recs = recs, .part = .verbatim })) |side| {
        const n = docs[side].verbatimTexts(recs[side]).len();
        try picked.ensureTotalCapacity(scratch, n);
        for (0..n) |i| picked.appendAssumeCapacity(.{ .side = side, .index = @intCast(i) });
    } else {
        var blocks: [3][]const []const u8 = undefined;
        for (&blocks, 0..) |*blk, s| {
            const t = docs[s].verbatimTexts(recs[s]);
            const texts = try scratch.alloc([]const u8, t.len());
            for (texts, 0..) |*x, i| x.* = t.get(i);
            blk.* = texts;
        }
        if (!try lines.diff3(scratch, blocks[O], blocks[A], blocks[B], &picked)) return null;
    }
    const attrs = try mergeAttrs(scratch, docs, recs) orelse return null;
    const attrs_start: u32 = @intCast(picks.attrs.items.len);
    try picks.attrs.appendSlice(scratch, attrs);
    // Lines are picked last, so a record that conflicts leaves no picks behind.
    const lines_start: u32 = @intCast(picks.lines.items.len);
    for (picked.items) |line| {
        const base = docs[line.side].record_verbatim_start.items[recs[line.side]];
        try picks.lines.append(scratch, .{ .side = line.side, .index = base + line.index });
    }
    return .{
        .fields = fields,
        .comments = comments,
        .attrs_start = attrs_start,
        .attrs_end = @intCast(picks.attrs.items.len),
        .lines_start = lines_start,
        .lines_end = @intCast(picks.lines.items.len),
    };
}

const ValueEq = struct {
    docs: Docs,
    ids: Ident,
    /// Whether sides `x` and `y` hold the same attribute values.
    pub fn eq(c: ValueEq, x: usize, y: usize) bool {
        assert(c.ids[x] != NONE);
        assert(c.ids[y] != NONE);
        return c.docs[x].attrValues(c.ids[x]).eql(c.docs[y].attrValues(c.ids[y]));
    }
};

/// Merges the attribute lines of one record: each line by the pick rule, adds and deletes
/// like records, then their order. Returns the picks in merged order, null on a conflict.
fn mergeAttrs(scratch: Allocator, docs: Docs, recs: Ident) Allocator.Error!?[]const Pick {
    for (recs) |r| assert(r != NONE);
    const attr_ids = try identity.joinAttrs(scratch, &docs, recs);
    const take = try scratch.alloc(u8, attr_ids.len);
    const flags = try scratch.alloc(u8, attr_ids.len);
    for (attr_ids, take, flags) |ids, *t, *f| {
        const c: ValueEq = .{ .docs = docs, .ids = ids };
        const po = ids[O] != NONE;
        const pa = ids[A] != NONE;
        const pb = ids[B] != NONE;
        const side: ?u8 = if (po and pa and pb)
            pick3(c) orelse return null
        else if (po and pa and !pb and c.eq(O, A))
            null
        else if (po and !pa and pb and c.eq(O, B))
            null
        else if (po and !pa and !pb)
            null
        else if (!po and pa and !pb)
            A
        else if (!po and !pa and pb)
            B
        else if (!po and pa and pb and c.eq(A, B))
            A
        else
            return null; // modify/delete or a different add on both sides
        f.* = presence(ids) | (if (side != null) KEEP else 0);
        t.* = side orelse 0;
    }
    var seqs: [3][]const u32 = undefined;
    for (&seqs, 0..) |*seq, s| seq.* = try attrOrder(scratch, attr_ids, s);
    const order = try identity.mergeSeq(scratch, seqs, flags) orelse return null;
    const picked = try scratch.alloc(Pick, order.len);
    for (order, picked) |i, *p| {
        p.* = .{ .side = take[i], .index = attr_ids[i][take[i]] };
        assert(p.index != NONE);
    }
    return picked;
}

const AttrAt = struct { attr: u32, ident: u32 };

fn attrAtLess(_: void, x: AttrAt, y: AttrAt) bool {
    assert(x.attr != NONE);
    assert(y.attr != NONE);
    if (x.attr != y.attr) return x.attr < y.attr;
    return x.ident < y.ident;
}

/// Side `s`'s attribute identities in attribute-index (file) order.
fn attrOrder(scratch: Allocator, attr_ids: []const Ident, s: usize) Allocator.Error![]const u32 {
    assert(s < 3);
    var pairs: std.ArrayList(AttrAt) = .empty;
    try pairs.ensureTotalCapacity(scratch, attr_ids.len);
    for (attr_ids, 0..) |ids, i| {
        if (ids[s] != NONE) pairs.appendAssumeCapacity(.{ .attr = ids[s], .ident = @intCast(i) });
    }
    std.mem.sortUnstable(AttrAt, pairs.items, {}, attrAtLess);
    const seq = try scratch.alloc(u32, pairs.items.len);
    for (seq, pairs.items) |*x, p| x.* = p.ident;
    assert(seq.len <= attr_ids.len);
    return seq;
}

const EofEq = struct {
    docs: Docs,
    /// Whether sides `x` and `y` hold the same end-of-file comments.
    pub fn eq(c: EofEq, x: usize, y: usize) bool {
        assert(x < 3);
        assert(y < 3);
        return c.docs[x].eofComments().eql(c.docs[y].eofComments());
    }
};

/// Picks the end-of-file comments into `out`; returns the conflict split (ours' count) when
/// both sides changed them differently.
fn mergeEof(scratch: Allocator, docs: Docs, out: *Document) Allocator.Error!?u32 {
    assert(out.eofComments().len() == 0);
    var split: ?u32 = null;
    if (pick3(EofEq{ .docs = docs })) |s| {
        const eof = docs[s].eofComments();
        for (0..eof.len()) |i| try out.pushEofComment(scratch, eof.get(i));
    } else {
        for ([_]usize{ A, B }) |s| {
            const eof = docs[s].eofComments();
            for (0..eof.len()) |i| try out.pushEofComment(scratch, eof.get(i));
        }
        split = @intCast(docs[A].eofComments().len());
    }
    if (split) |ours| assert(ours <= out.eofComments().len());
    return split;
}

/// Returns whether `doc` keeps the kind rules (`E025`).
fn kindRulesHold(scratch: Allocator, doc: *const Document) Allocator.Error!bool {
    assert(doc.recordKind(0) == .header);
    var diags: std.ArrayList(diag.Diagnostic) = .empty;
    try reader.checkKindRules(scratch, doc, &diags);
    for (diags.items) |d| assert(d.code == .E025);
    return diags.items.len == 0;
}

test "a clean merge takes both changes" {
    const gpa = std.testing.allocator;
    var diags: std.ArrayList(diag.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var o = try reader.parse(
        gpa,
        "schemify 1 shbench\ninst 0abc ./ota\n  at 0 0 R0\n  name X1\n  W 1\n",
        &diags,
    );
    defer o.deinit(gpa);
    var a = try reader.parse(
        gpa,
        "schemify 1 shbench\ninst 0abc ./ota\n  at 10 0 R0\n  name X1\n  W 1\n",
        &diags,
    );
    defer a.deinit(gpa);
    var b = try reader.parse(
        gpa,
        "schemify 1 shbench\ninst 0abc ./ota\n  at 0 0 R0\n  name X1\n  W 2\n",
        &diags,
    );
    defer b.deinit(gpa);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 0), try merge3(gpa, &o, &a, &b, &out));
    try std.testing.expectEqualStrings(
        "schemify 1 shbench\n\ninst 0abc ./ota\n  at 10 0 R0\n  name X1\n  W 2\n",
        out.items,
    );
}
