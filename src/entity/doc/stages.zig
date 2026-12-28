//! Staged edits under review: the document a stage would give (`preview`), its object diff against
//! the open document, every stage of every document (`changeset`), and accepting or rejecting some
//! of a stage's objects (`splitStage`). A preview is a copy of the open document with a fresh
//! change-log origin; the caller owns it (`deinit`). A whole-only stage stands on the whole-only
//! stages before it: its preview holds theirs too. A stage that no longer applies reports its op
//! errors.
//!
//! A stage that replaces or deletes a block of lines (a body, code, prose) keeps the block as it
//! was (`Stage.bases`), so what is changed in it while the stage waits is not lost at Accept: the
//! two are merged by lines, or the Accept is refused once and says so (`settle`, `ask`). A stage
//! that clashes does not apply to what the agent reads and stages on (`applyWhole`): it would see
//! its own lines there, and not those it has to work with.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const project_mod = @import("project.zig");
const open_mod = @import("open.zig");
const ops_mod = @import("ops.zig");
const edit = @import("edit.zig");
const docdiff = @import("docdiff.zig");
const document = @import("document.zig");
const requests = @import("requests.zig");
const format = @import("../format/format.zig");
const changes = @import("changes.zig");
const Project = project_mod.Project;
const DocHandle = open_mod.DocHandle;
const Document = document.Document;
const OpError = ops_mod.OpError;
const Op = ops_mod.Op;

/// A preview document, or why the stage does not apply (errors in the caller's arena).
pub const Preview = union(enum) { ok: Document, err: []OpError };
/// A preview document with its diff, or why the stage does not apply.
const PreviewDiff = union(enum) {
    ok: struct { doc: Document, diff: docdiff.DocDiff },
    err: []OpError,
};

/// Every stage of every document: (doc, stage, diff) rows (`deinit`).
const Changeset = struct {
    doc: std.ArrayList(DocHandle) = .empty,
    stage: std.ArrayList(u16) = .empty,
    diff: std.ArrayList(docdiff.DocDiff) = .empty,

    /// Frees the rows.
    pub fn deinit(c: *Changeset, gpa: Allocator) void {
        assert(c.doc.items.len == c.diff.items.len);
        assert(c.stage.items.len == c.doc.items.len);
        for (c.diff.items) |*d| d.deinit(gpa);
        c.doc.deinit(gpa);
        c.stage.deinit(gpa);
        c.diff.deinit(gpa);
        c.* = undefined;
    }
};

/// The document stage `id` of `h` would give.
pub fn preview(
    p: *Project,
    gpa: Allocator,
    arena: Allocator,
    h: DocHandle,
    id: u16,
) Allocator.Error!Preview {
    const r = try previewSince(p, gpa, arena, h, id);
    if (r == .err) assert(r.err.len > 0);
    return switch (r) {
        .ok => |x| .{ .ok = x.doc },
        .err => |e| .{ .err = e },
    };
}

/// The preview plus its diff against the open document (only the rows the stage wrote).
pub fn previewDiff(
    p: *Project,
    gpa: Allocator,
    arena: Allocator,
    h: DocHandle,
    id: u16,
) Allocator.Error!PreviewDiff {
    var r = switch (try previewSince(p, gpa, arena, h, id)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    errdefer r.doc.deinit(gpa);
    const o = p.openRef(h).?;
    const d = try docdiff.DocDiff.since(gpa, &o.doc, &r.doc, r.cursor) orelse
        try docdiff.DocDiff.of(gpa, &o.doc, &r.doc);
    assert(r.doc.kind == o.doc.kind);
    return .{ .ok = .{ .doc = r.doc, .diff = d } };
}

/// Every stage of every open document whose preview applies.
pub fn changeset(p: *Project, gpa: Allocator, arena: Allocator) Allocator.Error!Changeset {
    var out: Changeset = .{};
    errdefer out.deinit(gpa);
    var hs: std.ArrayList(DocHandle) = .empty;
    defer hs.deinit(gpa);
    try p.handles(gpa, &hs);
    for (hs.items) |h| {
        for (0..p.stages(h).len) |i| {
            const id = p.stages(h)[i].id;
            switch (try previewDiff(p, gpa, arena, h, id)) {
                .err => {},
                .ok => |x| {
                    var dd = x.doc;
                    dd.deinit(gpa);
                    // tidy: allow(allocation-in-loop) one row per applicable stage; stages are few
                    try out.doc.append(gpa, h);
                    // tidy: allow(allocation-in-loop) one row per applicable stage; stages are few
                    try out.stage.append(gpa, id);
                    // tidy: allow(allocation-in-loop) one row per applicable stage; stages are few
                    try out.diff.append(gpa, x.diff);
                },
            }
        }
    }
    assert(out.doc.items.len == out.diff.items.len);
    assert(out.stage.items.len == out.doc.items.len);
    return out;
}

const Since = union(enum) { ok: struct { doc: Document, cursor: changes.Cursor }, err: []OpError };

fn previewSince(
    p: *Project,
    gpa: Allocator,
    arena: Allocator,
    h: DocHandle,
    id: u16,
) Allocator.Error!Since {
    const refused = try arena.dupe(OpError, &.{.{ .op = 0, .code = .E040 }});
    assert(refused.len == 1);
    const o = p.openRef(h) orelse return .{ .err = refused };
    const st = requests.findStage(o, id) orelse return .{ .err = refused };
    var d = try o.doc.clone(gpa, p.origins.take());
    errdefer d.deinit(gpa);
    const cursor = d.cursor();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    if (st.atomic) if (try applyWhole(&d, gpa, scratch.allocator(), o, id)) |e| {
        const errs = try arena.dupe(OpError, e);
        d.deinit(gpa);
        return .{ .err = errs };
    };
    const ops = try settled(scratch.allocator(), &d, st);
    switch (try edit.replay(&d, gpa, scratch.allocator(), ops)) {
        .rejected => |e| {
            const errs = try arena.dupe(OpError, e);
            d.deinit(gpa);
            return .{ .err = errs };
        },
        .ok => |inv| assert(inv.len == st.ops.len),
    }
    return .{ .ok = .{ .doc = d, .cursor = cursor } };
}

/// Applies to `d`, a copy of `o`'s document, the whole-only stages that wait, oldest first (those
/// before stage `before`, for a preview, which shows a clashing one's lines; all of them when null,
/// and then one that clashes does not apply, `E040`). Null, or the errors (in `scratch`) of the
/// first that no longer applies: `d` is then to be dropped.
pub fn applyWhole(
    d: *Document,
    gpa: Allocator,
    scratch: Allocator,
    o: *const open_mod.Open,
    before: ?u16,
) Allocator.Error!?[]OpError {
    assert(o.stages.items.len <= requests.STAGES_MAX);
    for (o.stages.items) |*s| {
        if (before == s.id) break;
        if (!s.atomic) continue;
        const ops = try ops_mod.cloneOps(scratch, s.ops);
        for (ops, s.bases, 0..) |*op, base, i| {
            const how = try settle(scratch, d, op, base);
            if (how != .clash or before != null) continue;
            return try scratch.dupe(OpError, &.{.{ .op = @intCast(i), .code = .E040 }});
        }
        switch (try edit.replay(d, gpa, scratch, ops)) {
            .ok => |inv| assert(inv.len == s.ops.len),
            .rejected => |e| return e,
        }
    }
    return null;
}

/// The lines of each block (body, code, prose) that `ops` replace or delete, as `d` has them, in
/// `a`: what `settle` compares with at Accept. An op on a block an earlier op made has none.
pub fn basesOf(
    a: Allocator,
    d: *const Document,
    ops: []const Op,
) Allocator.Error![]const ?open_mod.Stage.Lines {
    assert(ops.len <= ops_mod.OPS_MAX);
    const out = try a.alloc(?open_mod.Stage.Lines, ops.len);
    for (out, ops, 0..) |*o, *op, i| {
        o.* = null;
        if (op.* != .put and op.* != .delete) continue;
        const s = op.subject();
        const again = for (ops[0..i]) |*x| {
            const y = x.subject();
            if (y.kind == s.kind and std.mem.eql(u8, y.key, s.key)) break true;
        } else false;
        if (again) continue;
        o.* = try linesOf(a, d, op);
    }
    return out;
}

/// The lines of the block `op` is on; null when there is none, or it is no block.
fn linesOf(a: Allocator, d: *const Document, op: *const Op) Allocator.Error!?[][]const u8 {
    assert(op.* == .put or op.* == .delete);
    const s = op.subject();
    if (s.kind == .header) return null;
    const rec = try d.record(a, d.locate(s.kind, s.key) orelse return null);
    return if (rec.verbatim.len > 0) rec.verbatim else null;
}

/// What became of one op of a stage on the document as it is now: its block is as it was, or both
/// changes are in it, or they change the same lines.
pub const Settled = enum { same, merged, clash };

/// Makes `op` (a copy in `a`) of a stage, made when its block was `base`, keep what was changed in
/// the block since: by lines, with the format's own merge. At a `clash` the lines both changed are
/// the stage's, for when the person accepts it again, and what else they changed is kept.
// ponytail: a block too large to align (`format.mergeLines`: about 2000 changed lines on each side)
// clashes whole: accepted again, all of it is the stage's.
pub fn settle(
    a: Allocator,
    d: *const Document,
    op: *Op,
    base: ?open_mod.Stage.Lines,
) Allocator.Error!Settled {
    const was = base orelse return .same;
    const now = try linesOf(a, d, op) orelse return .same; // gone: the op says so itself
    if (eqlLines(was, now)) return .same;
    if (op.* == .delete) return .clash; // what it deletes is not what it was asked to
    const rec = &op.put.rec;
    if (eqlLines(rec.verbatim, now)) return .same;
    const both = try format.mergeLines(a, was, now, rec.verbatim) orelse return .clash;
    rec.verbatim = both.lines;
    return if (both.clash) .clash else .merged;
}

fn eqlLines(x: open_mod.Stage.Lines, y: open_mod.Stage.Lines) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    return true;
}

/// Stage `s`'s ops on `d` for a preview: what merges is merged, and where it clashes the stage's
/// own lines are shown, as a second Accept takes them.
fn settled(a: Allocator, d: *const Document, s: *const open_mod.Stage) Allocator.Error![]Op {
    const ops = try ops_mod.cloneOps(a, s.ops);
    for (ops, s.bases) |*op, base| _ = try settle(a, d, op, base);
    return ops;
}

/// Op `i` of stage `s`, being accepted, clashes: its block, in the caller's arena, for the person
/// to be asked about; null when they were, over the lines that are there now.
pub fn ask(
    c: requests.Ctx,
    o: *const open_mod.Open,
    s: *open_mod.Stage,
    i: usize,
) Allocator.Error!?ops_mod.Target {
    const op = &s.ops[i];
    assert(s.bases[i] != null);
    const now = (try linesOf(c.scratch, &o.doc, op)).?; // it clashes: it is there
    if (s.over.len > 0) if (s.over[i]) |x| if (eqlLines(x, now)) return null;
    const over = try c.scratch.alloc(?open_mod.Stage.Lines, s.ops.len);
    if (s.over.len > 0) @memcpy(over, s.over) else @memset(over, null);
    over[i] = now;
    var arena = s.arena.promote(c.gpa);
    defer s.arena = arena.state;
    s.over = try open_mod.Stage.dupeBases(arena.allocator(), over);
    s.asked += 1;
    const at = op.subject();
    return .{ .kind = at.kind, .key = try c.arena.dupe(u8, at.key) };
}

/// Whether stage `id` of `h`, accepted now, merges with what was changed since it was made, or
/// clashes with it, and the first block it does so in; null when nothing moved.
pub fn moved(
    p: *Project,
    a: Allocator,
    h: DocHandle,
    id: u16,
) Allocator.Error!?struct { how: Settled, at: Op.Subject } {
    const o = p.openRef(h) orelse return null;
    const s = requests.findStage(o, id) orelse return null;
    assert(s.bases.len == s.ops.len);
    for (try ops_mod.cloneOps(a, s.ops), s.bases) |*op, base| {
        const how = try settle(a, &o.doc, op, base);
        if (how != .same) return .{ .how = how, .at = op.subject() };
    }
    return null;
}

/// What `splitStage` does with the picked ops: commit them or drop them.
pub const Split = enum { accept, reject };

/// Accepts (commits as one transaction) or rejects the ops of stage `id` whose subject is
/// one of `picked`; the stage keeps the rest, or goes when none is left. `E040` when the
/// stage is missing or no op matches.
pub fn splitStage(
    p: *Project,
    c: requests.Ctx,
    r: *const requests.EditRequest,
    id: u16,
    picked: []const ops_mod.Target,
    mode: Split,
) Allocator.Error!requests.Outcome {
    const o = p.openRef(r.doc) orelse return .{ .refused = .E040 };
    const st = requests.findStage(o, id) orelse return .{ .refused = .E040 };
    var taken: std.ArrayList(Op) = .empty;
    var rest: std.ArrayList(Op) = .empty;
    var bases: std.ArrayList(?open_mod.Stage.Lines) = .empty; // of the rest
    for (st.ops, st.bases, 0..) |*op, base, i| {
        const s = op.subject();
        var hit = false;
        for (picked) |t| hit = hit or (t.kind == s.kind and std.mem.eql(u8, t.key, s.key));
        var copy = try op.clone(c.scratch);
        if (!hit) try bases.append(c.scratch, base) else if (mode == .accept) {
            const how = try settle(c.scratch, &o.doc, &copy, base);
            if (how == .clash) if (try ask(c, o, st, i)) |at| return .{ .moved = at };
        }
        try (if (hit) &taken else &rest).append(c.scratch, copy);
    }
    assert(taken.items.len + rest.items.len == st.ops.len);
    if (taken.items.len == 0) return .{ .refused = .E040 };
    const label = try c.scratch.dupe(u8, st.label);
    const outcome: requests.Outcome = switch (mode) {
        .accept => try requests.tx(p, c, r.doc, .{ .label = label, .ops = taken.items }, r.unix_ms),
        .reject => .dropped,
    };
    if (outcome != .committed and outcome != .dropped) return outcome;
    const om = p.openRef(r.doc).?;
    if (rest.items.len == 0) {
        const removed = requests.removeStage(c.gpa, om, id);
        assert(removed);
    } else {
        const s = requests.findStage(om, id).?;
        const own = try open_mod.Stage.dupeBases(c.scratch, bases.items);
        const fresh = try open_mod.Stage.init(c.gpa, id, label, rest.items, own);
        s.deinit(c.gpa);
        s.* = fresh;
    }
    return outcome;
}
