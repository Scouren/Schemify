//! Edit requests -> outcomes: the spine the GUI drives. `applyEdits` runs each request in order (a
//! failing one does not stop the next) and appends one `Outcome` per request to the caller's list;
//! rejections are rows whose `[]OpError` lives in the caller's `arena` (contracts rule 3). Commits
//! push an undo `Entry` (copied into its own arenas) and journal it; stages keep their ops in a
//! `Stage` arena. Per-request scratch is a child arena of `gpa`, freed after the request.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const project_mod = @import("project.zig");
const open_mod = @import("open.zig");
const ops_mod = @import("ops.zig");
const edit = @import("edit.zig");
const snap = @import("snap.zig");
const sidecar = @import("sidecar.zig");
const journal = @import("journal.zig");
const undo_budget = @import("undo_budget.zig");
const stages_mod = @import("stages.zig");
const document = @import("document.zig");
const code_mod = @import("code.zig");
const Project = project_mod.Project;
const Open = open_mod.Open;
const DocHandle = open_mod.DocHandle;
const Op = ops_mod.Op;
const OpError = ops_mod.OpError;
const Entry = ops_mod.Entry;
const Target = ops_mod.Target;
const Transaction = ops_mod.Transaction;
const Code = code_mod.Code;

/// Open stages per document (`E043` past it).
pub const STAGES_MAX: usize = 1 << 8;

/// One document-mutating request.
pub const Edit = union(enum) {
    /// A transaction (commit or stage).
    tx: Transaction,
    undo,
    redo,
    /// Commit a stage as one transaction.
    accept: u16,
    /// Drop a stage.
    reject: u16,
    /// Commit the stage's ops whose subject is one of `picked`; the stage keeps the rest.
    accept_part: struct { id: u16, picked: []const Target },
    /// Drop those ops from the stage.
    reject_part: struct { id: u16, picked: []const Target },
    /// Apply ops as part of committed transaction `seq`, the top of undo.
    extend: struct { seq: u64, ops: []const Op },
};

/// A request addressed to one document; `unix_ms` stamps journal entries.
pub const EditRequest = struct { doc: DocHandle, edit: Edit, unix_ms: u64 = 0 };

/// What one request did.
pub const Outcome = union(enum) {
    committed: u64,
    staged: u16,
    undone: u64,
    redone: u64,
    dropped,
    nothing,
    /// Every failing op (in the caller's arena).
    rejected: []OpError,
    refused: Code,
    /// A stage not accepted: the lines it replaces were changed since it was made, and by lines the
    /// two do not merge. It is kept; accepted again as it is, it wins (`stages.ask`).
    moved: Target,
};

/// Runs every request in order, appending one outcome each to `out`.
pub fn applyEdits(
    p: *Project,
    gpa: Allocator,
    arena: Allocator,
    reqs: []const EditRequest,
    out: *std.ArrayList(Outcome),
) Allocator.Error!void {
    try out.ensureUnusedCapacity(gpa, reqs.len);
    const before = out.items.len;
    assert(p.slots.items.len <= open_mod.DOCS_MAX);
    for (reqs) |*r| {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const c: Ctx = .{ .gpa = gpa, .scratch = scratch.allocator(), .arena = arena };
        out.appendAssumeCapacity(try one(p, c, r));
    }
    assert(out.items.len == before + reqs.len);
}

/// Allocators of one request: the project's, per-request scratch, the caller's arena.
pub const Ctx = struct { gpa: Allocator, scratch: Allocator, arena: Allocator };

fn one(p: *Project, c: Ctx, r: *const EditRequest) Allocator.Error!Outcome {
    assert(r.doc.index < p.slots.items.len or p.openRef(r.doc) == null);
    assert(p.slots.items.len <= open_mod.DOCS_MAX);
    if (splitsWhole(p, r) or outOfOrder(p, r)) return .{ .refused = .E043 };
    switch (r.edit) {
        .tx => |t| return tx(p, c, r.doc, t, r.unix_ms),
        .extend => |e| return extend(p, c, r.doc, e.seq, e.ops),
        .accept => |id| return accept(p, c, r.doc, id, r.unix_ms),
        .reject => |id| {
            const o = p.openRef(r.doc) orelse return .{ .refused = .E040 };
            return if (removeStage(c.gpa, o, id)) .dropped else .{ .refused = .E040 };
        },
        .accept_part => |a| return stages_mod.splitStage(p, c, r, a.id, a.picked, .accept),
        .reject_part => |a| return stages_mod.splitStage(p, c, r, a.id, a.picked, .reject),
        .undo, .redo => return stepHistory(p, c, r),
    }
}

/// Undoes or redoes the top entry of `r.doc` (`r.edit` is `.undo` or `.redo`) and journals it.
fn stepHistory(p: *Project, c: Ctx, r: *const EditRequest) Allocator.Error!Outcome {
    const undoing = r.edit == .undo;
    assert(undoing or r.edit == .redo);
    const o = p.openRef(r.doc) orelse return .{ .refused = .E040 };
    if (open_mod.refused(o)) return .{ .refused = .E044 };
    // A journal begins at the file's state, which a new edit after this undo may put out of reach:
    // it has to begin now. What an earlier undo left to redo is no part of one.
    if (undoing and o.undo.len > 0 and !o.journal.started and o.disk.len > 0) {
        const reachable = if (o.saved_depth) |d| d <= o.undo.len else false;
        if (reachable) try sidecar.rewriteJournalLazy(c.gpa, o);
    }
    const res = if (undoing) try undoTop(c.gpa, c.scratch, o) else try redoTop(c.gpa, c.scratch, o);
    return switch (res) {
        .none => .nothing,
        .seq => |s| blk: {
            const rec: journal.Rec = if (undoing) .{ .undo = s } else .{ .redo = s };
            try sidecar.appendJournal(c.gpa, &o.journal, &.{rec});
            break :blk if (undoing) .{ .undone = s } else .{ .redone = s };
        },
        .rejected => |e| .{ .rejected = try c.arena.dupe(OpError, e) },
    };
}

fn accept(p: *Project, c: Ctx, h: DocHandle, id: u16, unix_ms: u64) Allocator.Error!Outcome {
    const o = p.openRef(h) orelse return .{ .refused = .E040 };
    const s = findStage(o, id) orelse return .{ .refused = .E040 };
    assert(s.id == id);
    const ops = try ops_mod.cloneOps(c.scratch, s.ops);
    for (ops, s.bases, 0..) |*op, base, i| {
        if (try stages_mod.settle(c.scratch, &o.doc, op, base) != .clash) continue;
        if (try stages_mod.ask(c, o, s, i)) |at| return .{ .moved = at };
    }
    const t: Transaction = .{ .label = try c.scratch.dupe(u8, s.label), .ops = ops };
    const outcome = try tx(p, c, h, t, unix_ms);
    if (outcome == .committed) {
        const removed = removeStage(c.gpa, p.openRef(h).?, id);
        assert(removed);
    }
    return outcome;
}

/// Whether request `r` would split a stage taken whole only (`Transaction.atomic`).
fn splitsWhole(p: *const Project, r: *const EditRequest) bool {
    const id = switch (r.edit) {
        .accept_part => |a| a.id,
        .reject_part => |a| a.id,
        else => return false,
    };
    const o = p.openRef(r.doc) orelse return false;
    const s = findStage(o, id) orelse return false;
    assert(s.id == id);
    return s.atomic;
}

/// Whether `r` would take a whole-only stage out of order. Each stands on the ones before it, so
/// the oldest is accepted first and the newest rejected first.
fn outOfOrder(p: *const Project, r: *const EditRequest) bool {
    const id, const under = switch (r.edit) {
        .accept => |i| .{ i, true },
        .reject => |i| .{ i, false },
        else => return false,
    };
    return neighbour(p, r.doc, id, under) != null;
}

/// The whole-only stage that keeps whole-only stage `id` of `h` from being accepted (`under`:
/// the oldest before it) or rejected (the newest after it); null when nothing does.
pub fn neighbour(p: *const Project, h: DocHandle, id: u16, under: bool) ?*const open_mod.Stage {
    const list = stages(p, h);
    const at = for (list, 0..) |*s, i| {
        if (s.id == id) break i;
    } else return null;
    if (!list[at].atomic) return null;
    if (under) {
        for (list[0..at]) |*s| if (s.atomic) return s;
        return null;
    }
    var i = list.len;
    while (i > at + 1) : (i -= 1) if (list[i - 1].atomic) return &list[i - 1];
    return null;
}

/// Returns the stage `id` of `o`.
pub fn findStage(o: *const Open, id: u16) ?*open_mod.Stage {
    for (o.stages.items) |*s| if (s.id == id) return s;
    assert(o.stages.items.len <= STAGES_MAX);
    return null;
}

/// Removes stage `id`; false when there is none.
pub fn removeStage(gpa: Allocator, o: *Open, id: u16) bool {
    for (o.stages.items, 0..) |*s, i| {
        if (s.id != id) continue;
        s.deinit(gpa);
        _ = o.stages.orderedRemove(i);
        assert(findStage(o, id) == null); // stage ids are unique
        return true;
    }
    assert(o.stages.items.len <= STAGES_MAX);
    return false;
}

/// The ops outcome `outcome` applied: a commit's or redo's forward ops (an extension
/// included), an undo's inverse; null for anything else or a dropped entry.
pub fn applied(p: *const Project, h: DocHandle, outcome: Outcome) ?[]const Op {
    assert(p.slots.items.len <= open_mod.DOCS_MAX);
    const o = p.openRef(h) orelse return null;
    assert(o.undo.len <= open_mod.UNDO_MAX);
    switch (outcome) {
        .committed, .redone => |seq| {
            var i = o.undo.len;
            while (i > 0) : (i -= 1) if (o.undoAt(i - 1).seq == seq) return o.undoAt(i - 1).forward;
            return null;
        },
        .undone => |seq| {
            var i = o.redo.items.len;
            while (i > 0) : (i -= 1) {
                if (o.redo.items[i - 1].seq == seq) return o.redo.items[i - 1].inverse;
            }
            return null;
        },
        else => return null,
    }
}

/// The open stages of `h` (empty when stale).
pub fn stages(p: *const Project, h: DocHandle) []const open_mod.Stage {
    const o = p.openRef(h) orelse return &.{};
    assert(o.stages.items.len <= STAGES_MAX);
    return o.stages.items;
}

/// Runs one transaction on `h` (commit or stage).
pub fn tx(p: *Project, c: Ctx, h: DocHandle, t: Transaction, unix_ms: u64) Allocator.Error!Outcome {
    const o = p.openRef(h) orelse return .{ .refused = .E040 };
    if (open_mod.refused(o)) return .{ .refused = .E044 };
    const ops = try ops_mod.cloneOps(c.scratch, t.ops);
    assert(ops.len == t.ops.len);
    if (t.mode == .stage and t.atomic) for (o.stages.items) |*s| {
        if (s.atomic) return stageOver(p, c, o, t.label, ops);
    };
    const inverse = switch (try applyOps(p, c, o, ops)) {
        .ok => |inv| inv,
        .rejected => |e| return .{ .rejected = try c.arena.dupe(OpError, e) },
    };
    switch (t.mode) {
        .stage => {
            const restored = try edit.restore(&o.doc, c.gpa, c.scratch, inverse);
            assert(restored == .ok);
            const bases = try stages_mod.basesOf(c.scratch, &o.doc, ops);
            const out = try stage(c.gpa, o, t.label, ops, bases);
            if (out == .staged) findStage(o, out.staged).?.atomic = t.atomic;
            return out;
        },
        .commit => return .{ .committed = try commit(c.gpa, o, t.label, unix_ms, ops, inverse) },
    }
}

/// Stages whole-only `ops` on the whole-only stages that wait: checked against the document
/// those would give (a copy), so a second change of a cell starts from the first. The open
/// document is not touched.
fn stageOver(p: *Project, c: Ctx, o: *Open, label: []const u8, ops: []Op) Allocator.Error!Outcome {
    assert(!open_mod.refused(o));
    assert(ops.len <= ops_mod.OPS_MAX);
    var d = try o.doc.clone(c.gpa, p.origins.take());
    defer d.deinit(c.gpa);
    if (try stages_mod.applyWhole(&d, c.gpa, c.scratch, o, null)) |errs| {
        return .{ .rejected = try c.arena.dupe(OpError, errs) };
    }
    const params = try paramMap(p, c.scratch, o, &d, ops);
    const bases = try stages_mod.basesOf(c.scratch, &d, ops);
    switch (try edit.apply(&d, c.gpa, c.scratch, ops, params, &p.rng)) {
        .ok => {},
        .rejected => |e| return .{ .rejected = try c.arena.dupe(OpError, e) },
    }
    const out = try stage(c.gpa, o, label, ops, bases);
    if (out == .staged) findStage(o, out.staged).?.atomic = true;
    return out;
}

fn applyOps(p: *Project, c: Ctx, o: *Open, ops: []Op) Allocator.Error!edit.Applied {
    assert(!open_mod.refused(o));
    const params = try paramMap(p, c.scratch, o, &o.doc, ops);
    const res = try edit.apply(&o.doc, c.gpa, c.scratch, ops, params, &p.rng);
    if (res == .ok) assert(res.ok.len == ops.len);
    return res;
}

fn extend(p: *Project, c: Ctx, h: DocHandle, seq: u64, ext: []const Op) Allocator.Error!Outcome {
    const o = p.openRef(h) orelse return .{ .refused = .E040 };
    const top = o.undoTop();
    if (o.redo.items.len > 0 or top == null or top.?.seq != seq) return .{ .refused = .E040 };
    const pending = if (o.journal.last_tx) |l| l.seq == seq else false;
    const rewritable = pending or !o.journal.started or o.saved_depth != null;
    const is_saved = if (o.saved_depth) |d| d >= o.undo.len else false;
    if (open_mod.refused(o) or is_saved or !rewritable) return .{ .refused = .E044 };
    const ops = try ops_mod.cloneOps(c.scratch, ext);
    const inverse = switch (try applyOps(p, c, o, ops)) {
        .ok => |inv| inv,
        .rejected => |e| return .{ .rejected = try c.arena.dupe(OpError, e) },
    };
    const entry = o.undoTop().?;
    const before = undo_budget.entryBytes(entry);
    // Undo reverts the extension first: it was applied last.
    const fwd = try c.scratch.alloc(Op, entry.forward.len + ops.len);
    @memcpy(fwd[0..entry.forward.len], entry.forward);
    @memcpy(fwd[entry.forward.len..], ops);
    const inv = try c.scratch.alloc(Op, inverse.len + entry.inverse.len);
    @memcpy(inv[0..inverse.len], inverse);
    @memcpy(inv[inverse.len..], entry.inverse);
    assert(inverse.len == ops.len);
    assert(fwd.len == inv.len); // the grown entry stays balanced
    var grown = try Entry.init(c.gpa, entry.seq, entry.unix_ms, entry.label, fwd, inv);
    entry.deinit(c.gpa);
    entry.* = grown;
    grown = undefined;
    o.undo_bytes = o.undo_bytes - before + undo_budget.entryBytes(entry);
    undo_budget.admit(c.gpa, o);
    try journalExtend(c.gpa, o, seq, pending);
    if (o.doc.compactDue(sidecar.COMPACT_OVERDUE)) try o.doc.compact(c.gpa);
    assert(o.undoTop().?.seq == seq);
    assert(o.redo.items.len == 0);
    return .{ .committed = seq };
}

fn journalExtend(gpa: Allocator, o: *Open, seq: u64, pending: bool) Allocator.Error!void {
    const j = &o.journal;
    if (pending) {
        const last = j.last_tx.?;
        assert(last.offset <= j.text.items.len);
        j.bytes -= j.text.items.len - last.offset;
        j.txs -= 1;
        j.text.shrinkRetainingCapacity(last.offset);
        try sidecar.appendJournal(gpa, j, &.{.{ .tx = o.undoTop().? }});
        j.last_tx = last;
        assert(last.seq == seq);
    } else if (j.started) {
        try sidecar.rewriteJournalLazy(gpa, o);
    }
}

/// Collects the parameter facts of every cell the ops' instances reference, in `d` (the open
/// document, or a copy of it with stages applied).
fn paramMap(
    p: *const Project,
    scratch: Allocator,
    o: *const Open,
    d: *const document.Document,
    ops: []const Op,
) Allocator.Error!snap.ParamMap {
    var refs: std.ArrayList([]const u8) = .empty;
    try refs.ensureTotalCapacity(scratch, ops.len);
    assert(ops.len <= ops_mod.OPS_MAX);
    for (ops) |*op| switch (op.*) {
        .insert => |i| if (i.rec.kind == .inst and i.rec.fields.len > 1) {
            refs.appendAssumeCapacity(i.rec.fields[1]);
        },
        .put => |x| if (x.rec.kind == .inst and x.rec.fields.len > 1) {
            refs.appendAssumeCapacity(x.rec.fields[1]);
        },
        .set_field => |f| if (f.target.kind == .inst and f.index == 1) {
            refs.appendAssumeCapacity(f.value);
        },
        .set_attr => |a| if (a.target.kind == .inst) {
            if (d.locate(.inst, a.target.key)) |loc| {
                const cell = d.instances.items(.cell)[loc.row];
                refs.appendAssumeCapacity(try scratch.dupe(u8, d.strings.get(cell)));
            }
        },
        else => {},
    };
    // tidy: allow(missing-reserve) one row per distinct cell, not known up front
    var keys: std.ArrayList([]const u8) = .empty;
    // tidy: allow(missing-reserve) one row per distinct cell, not known up front
    var facts: std.ArrayList(?[]const snap.ParamFacts) = .empty;
    for (refs.items) |r| {
        const m: snap.ParamMap = .{ .refs = keys.items, .facts = facts.items };
        if (m.get(r) != null) continue;
        const row = p.resolveAt(o.lib, o.dir, r) catch null;
        const iface = if (row) |rw| p.interface(rw) else null;
        try keys.append(scratch, r);
        try facts.append(scratch, if (iface) |x| try paramFacts(scratch, x) else null);
    }
    assert(keys.items.len <= ops.len);
    return .{ .refs = keys.items, .facts = facts.items };
}

fn paramFacts(
    scratch: Allocator,
    iface: *const document.Document,
) Allocator.Error![]const snap.ParamFacts {
    assert(iface.kind != .shbench);
    assert(iface.params.len <= @import("tables.zig").TableId.params.capacity());
    const s = &iface.strings;
    const out = try scratch.alloc(snap.ParamFacts, iface.params.len);
    for (out, iface.params.items(.fields), iface.params.items(.attrs)) |*f, fl, sp| {
        f.* = .{
            .name = try scratch.dupe(u8, s.get(fl[0])),
            .computed = iface.pool.findAttr(s, sp, "computed") != null,
            .grid = try firstValue(scratch, iface, sp, "grid"),
            .step = try firstValue(scratch, iface, sp, "step"),
            .min = try firstValue(scratch, iface, sp, "min"),
        };
    }
    assert(out.len == iface.params.len);
    return out;
}

fn firstValue(
    scratch: Allocator,
    d: *const document.Document,
    sp: @import("pool.zig").Span,
    key: []const u8,
) Allocator.Error!?[]const u8 {
    assert(key.len > 0);
    const v = d.pool.findAttr(&d.strings, sp, key) orelse return null;
    if (v.len == 0) return null;
    assert(v[0] != .none);
    return try scratch.dupe(u8, d.strings.get(v[0]));
}

fn stage(
    gpa: Allocator,
    o: *Open,
    label: []const u8,
    ops: []const Op,
    bases: []const ?open_mod.Stage.Lines,
) Allocator.Error!Outcome {
    if (o.stages.items.len >= STAGES_MAX) return .{ .refused = .E043 };
    var id = o.next_stage;
    for (0..STAGES_MAX) |_| {
        if (findStage(o, id) == null) break;
        id +%= 1;
    }
    assert(findStage(o, id) == null); // fewer than STAGES_MAX stages: a free id exists
    o.next_stage = id +% 1;
    try o.stages.ensureUnusedCapacity(gpa, 1);
    o.stages.appendAssumeCapacity(try open_mod.Stage.init(gpa, id, label, ops, bases));
    assert(o.stages.items.len <= STAGES_MAX);
    return .{ .staged = id };
}

fn commit(
    gpa: Allocator,
    o: *Open,
    label: []const u8,
    unix_ms: u64,
    forward: []const Op,
    inverse: []const Op,
) Allocator.Error!u64 {
    assert(forward.len == inverse.len);
    const seq = o.next_seq;
    o.next_seq += 1;
    var entry = try Entry.init(gpa, seq, unix_ms, label, forward, inverse);
    errdefer entry.deinit(gpa);
    // ponytail: a never-saved document has no journal until its first save.
    const reachable = if (o.saved_depth) |d| d <= o.undo.len else false;
    if (!o.journal.started and o.disk.len > 0 and reachable) try sidecar.rewriteJournalLazy(gpa, o);
    const offset = o.journal.text.items.len;
    try sidecar.appendJournal(gpa, &o.journal, &.{.{ .tx = &entry }});
    o.journal.last_tx = if (o.journal.started) .{ .seq = seq, .offset = offset } else null;
    try pushCommit(gpa, o, entry);
    if (o.doc.compactDue(sidecar.COMPACT_OVERDUE)) try o.doc.compact(gpa);
    assert(o.redo.items.len == 0);
    return seq;
}

/// Pushes a committed entry (owned by the stack from here): clears redo, trims history.
pub fn pushCommit(gpa: Allocator, o: *Open, entry: Entry) Allocator.Error!void {
    const seq = entry.seq;
    try o.undo.ensureUnusedCapacity(gpa, 1);
    if (o.saved_depth) |d| if (d > o.undo.len) {
        o.saved_depth = null; // the saved state was in redo history, now gone
    };
    o.clearRedo(gpa);
    o.undo_bytes += undo_budget.entryBytes(&entry);
    o.undo.pushBackAssumeCapacity(entry);
    undo_budget.admit(gpa, o);
    assert(o.undoTop().?.seq == seq);
    assert(o.redo.items.len == 0);
}

/// The result of undoing or redoing the top entry.
pub const Step = union(enum) { none, seq: u64, rejected: []OpError };

/// Undoes the top entry (restoring its inverse in place).
pub fn undoTop(gpa: Allocator, scratch: Allocator, o: *Open) Allocator.Error!Step {
    const top = o.undoTop() orelse return .none;
    const bytes = undo_budget.entryBytes(top);
    try o.redo.ensureUnusedCapacity(gpa, 1);
    switch (try edit.restore(&o.doc, gpa, scratch, top.inverse)) {
        .rejected => |e| return .{ .rejected = e },
        .ok => {},
    }
    const entry = o.undo.popBack().?;
    assert(entry.seq == top.seq);
    assert(o.undo_bytes >= bytes);
    o.undo_bytes -= bytes;
    o.redo.appendAssumeCapacity(entry);
    o.journal.prelude.entries = 0; // a redo brings the entry back with a new inverse
    assert(o.undo.len + o.redo.items.len <= open_mod.UNDO_MAX);
    return .{ .seq = entry.seq };
}

/// Redoes the top redo entry (a fresh inverse replaces the old one).
pub fn redoTop(gpa: Allocator, scratch: Allocator, o: *Open) Allocator.Error!Step {
    if (o.redo.items.len == 0) return .none;
    const top = &o.redo.items[o.redo.items.len - 1];
    const ops = try ops_mod.cloneOps(scratch, top.forward);
    try o.undo.ensureUnusedCapacity(gpa, 1);
    const inv = switch (try edit.restore(&o.doc, gpa, scratch, ops)) {
        .rejected => |e| return .{ .rejected = e },
        .ok => |i| i,
    };
    assert(inv.len == top.forward.len);
    assert(top.inverse.len == top.forward.len);
    try top.setInverse(gpa, inv);
    const entry = o.redo.pop().?;
    o.undo_bytes += undo_budget.entryBytes(&entry);
    o.undo.pushBackAssumeCapacity(entry);
    undo_budget.admit(gpa, o);
    assert(o.undo.len <= open_mod.UNDO_MAX);
    return .{ .seq = entry.seq };
}
