//! Saves, external changes and crash recovery. `save` hands out the canonical bytes; `saved`
//! records what the app wrote. `externalChange` reloads, merges (three-way, base = the last disk
//! bytes) or enters conflict state; `resolveConflicts` assembles the user's choices. `rebase`
//! re-applies local history onto new disk bytes so undo-all reaches them exactly.
//! `recover`/`discardRecovery` decide a journal's tail. Texts handed out are `gpa`-owned unless
//! noted.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");
const project_mod = @import("project.zig");
const open_mod = @import("open.zig");
const ops_mod = @import("ops.zig");
const edit = @import("edit.zig");
const diff = @import("diff.zig");
const sidecar = @import("sidecar.zig");
const requests = @import("requests.zig");
const undo_budget = @import("undo_budget.zig");
const document = @import("document.zig");
const code_mod = @import("code.zig");
const changes = @import("changes.zig");
const Project = project_mod.Project;
const Open = open_mod.Open;
const DocHandle = open_mod.DocHandle;
const Entry = ops_mod.Entry;
const Document = document.Document;
const CodeError = code_mod.CodeError;
const Error = Allocator.Error || CodeError;

/// Journal compaction on save: past this many `tx` records ...
const COMPACT_TXS: u64 = 1 << 16;
/// ... or this many bytes, keeping this many undo entries.
const COMPACT_BYTES: u64 = 64 << 20;
const COMPACT_KEEP: usize = 1 << 12;

/// What `save` remembered until `saved`.
pub const PendingSave = struct { len: usize, depth: usize, top_seq: u64 };

/// One conflict block: our side and theirs.
const ConflictBlock = struct { ours: []const u8, theirs: []const u8 };

/// A merge with conflicts: the text around the blocks (`pieces.len == blocks.len + 1`),
/// the blocks, and the external bytes. Owns one arena.
pub const Conflict = struct {
    pieces: [][]const u8,
    blocks: []ConflictBlock,
    theirs: []const u8,
    arena: std.heap.ArenaAllocator.State,

    /// Frees the arena.
    pub fn deinit(c: *Conflict, gpa: Allocator) void {
        assert(c.pieces.len == c.blocks.len + 1);
        assert(c.blocks.len > 0); // a conflict has at least one block
        var a = c.arena.promote(gpa);
        a.deinit();
        c.* = undefined;
    }
};

/// How a conflict block is resolved.
pub const Choice = union(enum) { ours, theirs, text: []const u8 };

/// What an external change did. `reloaded` diags are in the caller's arena;
/// `unreadable`: the parse diagnostics are in the caller's list.
pub const External = union(enum) {
    unchanged,
    reloaded: []code_mod.Diag,
    merged: u32,
    conflict: u32,
    unreadable,
};

/// Replays a pending recovery tail; returns (applied, dropped). `E040` none pending.
pub fn recover(p: *Project, gpa: Allocator, h: DocHandle) Error![2]u32 {
    const o = p.openRef(h) orelse return error.E040;
    const tail = o.tail orelse return error.E040;
    o.tail = null;
    defer gpa.free(tail);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const matched = o.journal.started;
    var applied: u32 = 0;
    var dropped: u32 = 0;
    for (tail, 0..) |*rec, i| {
        errdefer for (tail[i..]) |*x| x.deinit(gpa);
        _ = scratch.reset(.retain_capacity);
        const ok = switch (rec.*) {
            .tx => |*e| try replayEntry(gpa, scratch.allocator(), o, e),
            .undo => |s| (if (o.undoTop()) |t| t.seq == s else false) and
                (try requests.undoTop(gpa, scratch.allocator(), o)) == .seq,
            .redo => |s| (o.redo.items.len > 0 and o.redo.items[o.redo.items.len - 1].seq == s) and
                (try requests.redoTop(gpa, scratch.allocator(), o)) == .seq,
            else => {
                rec.deinit(gpa);
                continue;
            },
        };
        if (ok) applied += 1 else dropped += 1;
    }
    if (!matched or dropped > 0) {
        if (o.saved_depth) |d| if (d > o.undo.len) {
            o.saved_depth = null;
        };
        try sidecar.rewriteJournal(gpa, o);
    }
    assert(o.tail == null);
    assert(applied + dropped <= tail.len);
    return .{ applied, dropped };
}

/// Replays a pending recovery tail that ends where it began, each edit of it undone again: there is
/// nothing to ask about. Whether it was one.
pub fn recoverSame(p: *Project, gpa: Allocator, h: DocHandle) Error!bool {
    const o = p.openRef(h) orelse return error.E040;
    var above: usize = 0;
    for (o.tail orelse return error.E040) |r| switch (r) {
        .tx, .redo => above += 1,
        .undo => {
            if (above == 0) return false; // below what the file holds
            above -= 1;
        },
        else => {},
    };
    if (above > 0) return false;
    if (o.journal.started) _ = try recover(p, gpa, h) else try discardRecovery(p, gpa, h);
    return true;
}

/// Replays one tail entry (consuming it): pushed as a commit when it applies.
fn replayEntry(gpa: Allocator, scratch: Allocator, o: *Open, e: *Entry) Allocator.Error!bool {
    assert(e.forward.len <= ops_mod.OPS_MAX);
    switch (try edit.replay(&o.doc, gpa, scratch, e.forward)) {
        .rejected => {
            e.deinit(gpa);
            return false;
        },
        .ok => |inv| {
            assert(inv.len == e.forward.len);
            try e.setInverse(gpa, inv);
            try requests.pushCommit(gpa, o, e.*);
            return true;
        },
    }
}

/// Drops a pending recovery tail and rewrites the journal. `E040` none pending.
pub fn discardRecovery(p: *Project, gpa: Allocator, h: DocHandle) Error!void {
    const o = p.openRef(h) orelse return error.E040;
    if (o.tail == null) return error.E040;
    o.dropTail(gpa);
    o.clearRedo(gpa);
    try sidecar.rewriteJournal(gpa, o);
    assert(o.tail == null);
    assert(o.journal.rewrite);
}

/// The canonical bytes to write, or null when clean (a new document is written untouched too).
/// `E040` stale, `E044` refused, `E025` kind rules broken.
pub fn save(p: *Project, gpa: Allocator, h: DocHandle) Error!?[]u8 {
    const o = p.openRef(h) orelse return error.E040;
    if (open_mod.refused(o)) return error.E044;
    if (!open_mod.dirty(o) and !open_mod.untouched(o)) return null;
    if (!o.doc.kindRulesOk()) return error.E025;
    const bytes = try o.doc.canonical(gpa);
    assert(bytes.len > 0); // the header line at least
    o.pending_save = .{
        .len = bytes.len,
        .depth = o.undo.len,
        .top_seq = if (o.undoTop()) |t| t.seq else 0,
    };
    assert(o.pending_save.?.len == bytes.len);
    return bytes;
}

/// Records that `written` (the bytes `save` handed out) is on disk. `E040` no matching
/// pending save.
pub fn saved(p: *Project, gpa: Allocator, h: DocHandle, written: []const u8) Error!void {
    const o = p.openRef(h) orelse return error.E040;
    const ps = o.pending_save orelse return error.E040;
    if (ps.len != written.len) return error.E040;
    o.pending_save = null;
    o.fixups = false;
    const reachable = ps.depth <= o.undo.len and
        (ps.depth == 0 or o.undoAt(ps.depth - 1).seq == ps.top_seq);
    if (!reachable) {
        const current = try o.doc.canonical(gpa);
        defer gpa.free(current);
        o.saved_depth = null;
        _ = try rebase(gpa, &p.origins, o, current, written);
        return;
    }
    assert(ps.depth <= o.undo.len);
    try sidecar.settle(gpa, o);
    const disk = try gpa.dupe(u8, written);
    gpa.free(o.disk);
    o.disk = disk;
    o.disk_epoch +%= 1;
    sidecar.rehash(o);
    o.saved_depth = ps.depth;
    const at_save = ps.depth == o.undo.len;
    if (at_save and (o.journal.txs > COMPACT_TXS or o.journal.bytes > COMPACT_BYTES)) {
        while (o.undo.len > COMPACT_KEEP) {
            var e = o.undo.popFront().?;
            e.deinit(gpa);
        }
        assert(o.undo.len <= COMPACT_KEEP);
        undo_budget.recount(o);
        o.clearRedo(gpa);
        o.saved_depth = o.undo.len;
        try sidecar.rewriteJournal(gpa, o);
    } else if (o.journal.started and at_save) {
        const hash = sidecar.diskHash(o);
        try sidecar.appendJournal(
            gpa,
            &o.journal,
            &.{.{ .save = .{ .seq = ps.top_seq, .hash = &hash } }},
        );
    } else if (o.journal.started) {
        try sidecar.rewriteJournal(gpa, o);
    }
    assert(o.pending_save == null);
    assert(o.saved_depth.? <= o.undo.len);
}

/// Takes `h` back to its file: what is unsaved goes, with the history, the staged changes and the
/// journal. False for a document that never had a file. `E040` stale.
pub fn revert(p: *Project, gpa: Allocator, h: DocHandle) Error!bool {
    const o = p.openRef(h) orelse return error.E040;
    if (o.disk.len == 0) return false;
    if (o.conflict) |*c| c.deinit(gpa);
    o.conflict = null;
    o.dropTail(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var file = format.parse(gpa, o.disk, &diags) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => unreachable, // it parsed when it was loaded or saved
    };
    defer file.deinit(gpa);
    _ = try reload(p, gpa, arena.allocator(), o, &file, o.disk);
    assert(!open_mod.dirty(o) or o.fixups);
    return true;
}

/// The file of `h` is not on disk any more: what is open is unsaved until it is written again.
pub fn fileGone(p: *Project, h: DocHandle) void {
    const o = p.openRef(h) orelse return;
    o.saved_depth = null;
    assert(open_mod.dirty(o));
}

/// The file changed on disk to `bytes`. `E040` stale, `E044` in conflict.
pub fn externalChange(
    p: *Project,
    gpa: Allocator,
    arena: Allocator,
    h: DocHandle,
    bytes: []const u8,
    diags: *std.ArrayList(format.Diagnostic),
) Error!External {
    const o = p.openRef(h) orelse return error.E040;
    if (o.conflict != null) return error.E044;
    if (std.mem.eql(u8, bytes, o.disk)) return .unchanged;
    var theirs = format.parse(gpa, bytes, diags) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return .unreadable,
    };
    defer theirs.deinit(gpa);
    if (o.saved_depth == o.undo.len or o.doc.readOnly()) return reload(
        p,
        gpa,
        arena,
        o,
        &theirs,
        bytes,
    );
    assert(!o.doc.readOnly()); // a read-only document reloads instead
    var base = format.parse(gpa, o.disk, diags) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => unreachable, // the merge base parsed when it was loaded or saved
    };
    defer base.deinit(gpa);
    var ours = try o.doc.toFormat(gpa);
    defer ours.deinit(gpa);
    var merged: std.ArrayList(u8) = .empty;
    defer merged.deinit(gpa);
    const n = try format.merge3(gpa, &base, &ours, &theirs, &merged);
    if (n == 0) return .{ .merged = try rebase(gpa, &p.origins, o, merged.items, bytes) };
    o.conflict = try splitConflicts(gpa, merged.items, bytes);
    assert(o.conflict.?.blocks.len == n);
    return .{ .conflict = n };
}

fn reload(
    p: *Project,
    gpa: Allocator,
    arena: Allocator,
    o: *Open,
    theirs: *const format.Document,
    bytes: []const u8,
) Error!External {
    var ds: std.ArrayList(code_mod.Diag) = .empty;
    var d = try Document.fromFormat(gpa, theirs, p.origins.take(), &ds);
    errdefer d.deinit(gpa);
    assert(d.kind == theirs.fileKind());
    const disk = try gpa.dupe(u8, bytes);
    var reids = false;
    for (ds.items) |x| reids = reids or x.code == .W001;
    const list = arena.dupe(code_mod.Diag, ds.items) catch |e| {
        gpa.free(disk);
        ds.deinit(gpa);
        return e;
    };
    ds.deinit(gpa);
    o.fixups = reids;
    o.doc.deinit(gpa);
    o.doc = d;
    o.clearHistory(gpa);
    o.clearStages(gpa);
    o.saved_depth = 0;
    adoptDisk(gpa, o, disk);
    if (o.journal.started) try sidecar.rewriteJournal(gpa, o);
    assert(o.undo.len == 0);
    return .{ .reloaded = list };
}

/// The conflict blocks of `h`, if in conflict.
pub fn conflicts(p: *const Project, h: DocHandle) ?[]const ConflictBlock {
    const o = p.openRef(h) orelse return null;
    const c = o.conflict orelse return null;
    assert(c.pieces.len == c.blocks.len + 1);
    assert(c.blocks.len > 0);
    return c.blocks;
}

/// Resolves every conflict block by `choices`. `E040` none/stale, `E043` wrong choice
/// count or a block changed the file kind, `error.Invalid` the text does not parse.
pub fn resolveConflicts(
    p: *Project,
    gpa: Allocator,
    h: DocHandle,
    choices: []const Choice,
    diags: *std.ArrayList(format.Diagnostic),
) (Error || error{Invalid})!External {
    const o = p.openRef(h) orelse return error.E040;
    const c = &(o.conflict orelse return error.E040);
    if (choices.len != c.blocks.len) return error.E043;
    assert(c.pieces.len == choices.len + 1);
    // tidy: allow(missing-reserve) one merge; sides vary in length
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.appendSlice(gpa, c.pieces[0]);
    for (choices, 0..) |ch, i| {
        const side = switch (ch) {
            .ours => c.blocks[i].ours,
            .theirs => c.blocks[i].theirs,
            .text => |t| t,
        };
        // tidy: allow(allocation-in-loop) one conflict resolution: the text grows once per block
        try text.appendSlice(gpa, side);
        // tidy: allow(allocation-in-loop) one conflict resolution: the text grows once per block
        if (side.len > 0 and side[side.len - 1] != '\n') try text.append(gpa, '\n');
        // tidy: allow(allocation-in-loop) one conflict resolution: the text grows once per block
        try text.appendSlice(gpa, c.pieces[i + 1]);
    }
    var model = try format.parse(gpa, text.items, diags);
    defer model.deinit(gpa);
    if (model.fileKind() != o.doc.kind) return error.E043;
    const merged = try format.write(gpa, &model);
    defer gpa.free(merged);
    const theirs = try gpa.dupe(u8, o.conflict.?.theirs);
    defer gpa.free(theirs);
    o.conflict.?.deinit(gpa);
    o.conflict = null;
    const dropped = try rebase(gpa, &p.origins, o, merged, theirs);
    assert(o.saved_depth == 0);
    return .{ .merged = dropped };
}

/// Makes `disk` (`gpa`-owned, taken) the merge base: frees the old bytes and the journal's
/// unhashed rewrite text, and restarts the disk hash.
fn adoptDisk(gpa: Allocator, o: *Open, disk: []u8) void {
    gpa.free(o.disk);
    o.disk = disk;
    o.disk_epoch +%= 1;
    if (o.journal.unhashed) |*u| u.deinit(gpa);
    o.journal.unhashed = null;
    sidecar.rehash(o);
}

fn loadBytes(
    gpa: Allocator,
    origins: *changes.Origins,
    bytes: []const u8,
) Allocator.Error!Document {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    assert(bytes.len > 0); // bytes that parsed before hold a header
    var m = format.parse(gpa, bytes, &diags) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => unreachable, // bytes that parsed before (theirs, disk, merge output)
    };
    defer m.deinit(gpa);
    const d = try Document.fromFormat(gpa, &m, origins.take(), null);
    assert(d.kind == m.fileKind());
    return d;
}

/// Re-applies local history onto `theirs` and installs `merged` as the document, so
/// undo-all reaches `theirs` exactly. Returns the number of local entries dropped.
fn rebase(
    gpa: Allocator,
    origins: *changes.Origins,
    o: *Open,
    merged: []const u8,
    theirs: []const u8,
) Allocator.Error!u32 {
    assert(o.conflict == null);
    assert(o.tail == null);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    var lineage = try loadBytes(gpa, origins, theirs);
    defer lineage.deinit(gpa);
    var local: std.ArrayList(Entry) = .empty;
    defer local.deinit(gpa);
    var done: usize = 0; // local[done..] is still owned by `local`
    errdefer for (local.items[done..]) |*e| e.deinit(gpa);
    try collectLocal(gpa, sa, origins, o, &local);
    var kept: std.ArrayList(Entry) = .empty;
    defer kept.deinit(gpa);
    errdefer for (kept.items) |*e| e.deinit(gpa);
    var dropped: u32 = 0;
    for (local.items) |*e| {
        switch (try edit.replay(&lineage, gpa, sa, e.forward)) {
            .rejected => {
                e.deinit(gpa);
                dropped += 1;
            },
            .ok => |inv| {
                try e.setInverse(gpa, inv);
                // tidy: allow(allocation-in-loop) few entries past the base
                try kept.append(gpa, e.*);
            },
        }
        done += 1;
    }
    assert(done == local.items.len);
    var merged_doc = try loadBytes(gpa, origins, merged);
    errdefer merged_doc.deinit(gpa);
    assert(merged_doc.kind == lineage.kind);
    try mergeStep(gpa, sa, &lineage, &merged_doc, &kept);
    var next = o.next_seq;
    for (kept.items) |*e| {
        e.seq = next;
        next += 1;
    }
    o.next_seq = next;
    const disk = try gpa.dupe(u8, theirs);
    o.clearHistory(gpa);
    try o.undo.ensureTotalCapacity(gpa, kept.items.len);
    for (kept.items) |e| o.undo.pushBackAssumeCapacity(e);
    kept.clearRetainingCapacity();
    o.doc.deinit(gpa);
    o.doc = merged_doc;
    undo_budget.recount(o);
    o.clearStages(gpa);
    o.saved_depth = 0;
    adoptDisk(gpa, o, disk);
    try sidecar.rewriteJournal(gpa, o);
    assert(o.undo.len <= open_mod.UNDO_MAX);
    return dropped;
}

/// The local entries to rebase: the undo entries above the saved state, or one "unsaved
/// edits" entry diffing the disk bytes to the document.
fn collectLocal(
    gpa: Allocator,
    sa: Allocator,
    origins: *changes.Origins,
    o: *Open,
    local: *std.ArrayList(Entry),
) Allocator.Error!void {
    if (o.saved_depth) |d| if (d <= o.undo.len) {
        for (d..o.undo.len) |i| {
            try local.ensureUnusedCapacity(gpa, 1);
            local.appendAssumeCapacity(try o.undoAt(i).clone(gpa));
        }
        return;
    };
    const before = local.items.len;
    var base = try loadBytes(gpa, origins, o.disk);
    defer base.deinit(gpa);
    assert(base.kind == o.doc.kind);
    const forward = try diff.diffOps(sa, &base, &o.doc);
    try local.ensureUnusedCapacity(gpa, 1);
    local.appendAssumeCapacity(try Entry.initForward(gpa, 0, 0, "unsaved edits", forward));
    assert(local.items.len == before + 1);
}

/// One more entry when the replayed lineage differs from the merge result.
fn mergeStep(
    gpa: Allocator,
    sa: Allocator,
    lineage: *Document,
    merged_doc: *const Document,
    kept: *std.ArrayList(Entry),
) Allocator.Error!void {
    assert(lineage.kind == merged_doc.kind);
    const a = try lineage.canonical(gpa);
    defer gpa.free(a);
    const b = try merged_doc.canonical(gpa);
    defer gpa.free(b);
    if (std.mem.eql(u8, a, b)) return;
    const forward = try diff.diffOps(sa, lineage, merged_doc);
    const inv = switch (try edit.restore(lineage, gpa, sa, forward)) {
        .ok => |i| i,
        .rejected => unreachable, // a diff applies to its source
    };
    assert(inv.len == forward.len);
    var e = try Entry.init(gpa, 0, 0, "merge external changes", forward, inv);
    errdefer e.deinit(gpa);
    try kept.append(gpa, e);
}

fn splitConflicts(gpa: Allocator, text: []const u8, theirs: []const u8) Allocator.Error!Conflict {
    var a: std.heap.ArenaAllocator = .init(gpa);
    errdefer a.deinit();
    const ar = a.allocator();
    var pieces: std.ArrayList([]const u8) = .empty;
    var blocks: std.ArrayList(ConflictBlock) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var ours_text: []const u8 = "";
    const Side = enum { outside, ours, theirs };
    var side: Side = .outside;
    var start: usize = 0;
    while (start < text.len) {
        const end = if (std.mem.indexOfScalarPos(u8, text, start, '\n')) |x| x + 1 else text.len;
        const line = text[start..end];
        start = end;
        if (side == .outside and std.mem.eql(u8, line, "<<<<<<< ours\n")) {
            try pieces.append(ar, try cur.toOwnedSlice(ar));
            side = .ours;
        } else if (side == .ours and std.mem.eql(u8, line, "=======\n")) {
            ours_text = try cur.toOwnedSlice(ar);
            side = .theirs;
        } else if (side == .theirs and std.mem.eql(u8, line, ">>>>>>> theirs\n")) {
            try blocks.append(ar, .{ .ours = ours_text, .theirs = try cur.toOwnedSlice(ar) });
            side = .outside;
        } else try cur.appendSlice(ar, line);
    }
    assert(side == .outside);
    try pieces.append(ar, try cur.toOwnedSlice(ar));
    assert(pieces.items.len == blocks.items.len + 1);
    const th = try ar.dupe(u8, theirs);
    return .{ .pieces = pieces.items, .blocks = blocks.items, .theirs = th, .arena = a.state };
}
