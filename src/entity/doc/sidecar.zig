//! Journal output and idle work. `JournalOut` is the pending text the app appends (or rewrites) to
//! the sidecar (`takeJournal`), plus what the file holds (`txs`, `bytes`) and the history encoded
//! ahead in idle steps (`prelude`). A rewrite while the disk hash is unknown writes the placeholder
//! `UNHASHED`, fixed by `settle`. `idleStep` spends a byte budget on: the disk hash, a compaction,
//! or the first journal's history. Nothing here does I/O; texts are `gpa`-owned.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const open_mod = @import("open.zig");
const project_mod = @import("project.zig");
const journal = @import("journal.zig");
const optext = @import("optext.zig");
const index = @import("index.zig");
const Open = open_mod.Open;
const Project = project_mod.Project;
const DocHandle = open_mod.DocHandle;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Compaction threshold inside a commit (a caller that never idles); idle uses 1.
pub const COMPACT_OVERDUE = 3;
/// The `base` placeholder until the disk hash is known.
const UNHASHED = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx";

/// Journal bytes for the app to write: replace the file (`rewrite`) or append. `text` is
/// `gpa`-owned (the caller frees it).
pub const JournalWrite = struct { rewrite: bool, text: []u8 };

/// Where the last `tx` record sits in the pending text.
const LastTx = struct { seq: u64, offset: usize };

/// `hist` records of the bottom `entries` undo entries, encoded in idle steps.
const Prelude = struct {
    text: std.ArrayList(u8) = .empty,
    entries: usize = 0,
    last_seq: u64 = 0,
};

/// Pending journal output of one open document.
pub const JournalOut = struct {
    /// The journal file exists and holds this lineage.
    started: bool = false,
    rewrite: bool = false,
    text: std.ArrayList(u8) = .empty,
    /// What the file holds (compaction thresholds).
    txs: u64 = 0,
    bytes: u64 = 0,
    last_tx: ?LastTx = null,
    /// Text already taken while `base` named the placeholder.
    unhashed: ?std.ArrayList(u8) = null,
    prelude: Prelude = .{},

    /// Frees the texts.
    pub fn deinit(j: *JournalOut, gpa: Allocator) void {
        assert(j.txs < 1 << 62);
        j.text.deinit(gpa);
        if (j.unhashed) |*u| u.deinit(gpa);
        j.prelude.text.deinit(gpa);
        j.* = undefined;
    }
};

/// The sha256 hex of `disk`: partial (absorbing in idle steps) or done.
pub const DiskHash = union(enum) {
    partial: struct { hasher: Sha256 = .init(.{}), absorbed: usize = 0 },
    done: [64]u8,
};

/// Takes the pending journal bytes (null when none).
pub fn takeJournal(p: *Project, gpa: Allocator, h: DocHandle) Allocator.Error!?JournalWrite {
    const o = p.openRef(h) orelse return null;
    const j = &o.journal;
    if (j.text.items.len == 0) return null;
    if (j.unhashed) |*u| try u.appendSlice(gpa, j.text.items);
    j.last_tx = null;
    const w: JournalWrite = .{ .rewrite = j.rewrite, .text = try j.text.toOwnedSlice(gpa) };
    j.rewrite = false;
    assert(!w.rewrite or std.mem.startsWith(u8, w.text, optext.JOURNAL_HEADER));
    assert(j.text.items.len == 0);
    return w;
}

/// Spends at most `budget` bytes of idle work on one document (the active one first):
/// returns the handle whose document was compacted (its change log broke).
pub fn idleStep(
    p: *Project,
    gpa: Allocator,
    active: ?DocHandle,
    budget: usize,
) Allocator.Error!?DocHandle {
    assert(budget > 0);
    const h = idleNext(p, active) orelse return null;
    const o = p.openRef(h).?;
    assert(o.doc.kind != .project);
    const is_active = if (active) |a| a.eql(h) else false;
    if (idleHash(o, is_active)) {
        const ph = &o.disk_hash.partial;
        const end = @min(ph.absorbed + budget, o.disk.len);
        assert(end > ph.absorbed);
        ph.hasher.update(o.disk[ph.absorbed..end]);
        ph.absorbed = end;
        assert(ph.absorbed <= o.disk.len);
        if (end == o.disk.len) {
            _ = diskHash(o);
            try settle(gpa, o);
        }
        return null;
    }
    if (o.doc.compactDue(1)) {
        try o.doc.compact(gpa);
        return h;
    }
    try preludeStep(gpa, o, budget);
    return null;
}

/// Returns whether any idle work is due.
pub fn idlePending(p: *const Project, active: ?DocHandle) bool {
    return idleNext(p, active) != null;
}

/// Finishes the disk hash and fixes the journal's `base` (before quitting).
pub fn settleJournal(p: *Project, gpa: Allocator, h: DocHandle) Allocator.Error!void {
    const o = p.openRef(h) orelse return;
    try settle(gpa, o);
    assert(o.journal.unhashed == null);
}

/// Returns whether the disk hash is still being taken.
pub fn hashPending(p: *const Project, h: DocHandle) bool {
    const o = p.openRef(h) orelse return false;
    return o.disk_hash == .partial and o.disk.len > 0 and !o.doc.readOnly();
}

/// Finishes the disk hash now (O(file)) and returns it.
pub fn diskHash(o: *Open) [64]u8 {
    switch (o.disk_hash) {
        .partial => |*ph| {
            assert(ph.absorbed <= o.disk.len);
            ph.hasher.update(o.disk[ph.absorbed..]);
            var d: [32]u8 = undefined;
            ph.hasher.final(&d);
            o.disk_hash = .{ .done = index.hex(d) };
        },
        .done => {},
    }
    assert(o.disk_hash == .done);
    return o.disk_hash.done;
}

/// Restarts the disk hash for new `disk` bytes.
pub fn rehash(o: *Open) void {
    assert(o.journal.unhashed == null);
    o.disk_hash = .{ .partial = .{} };
    assert(o.disk_hash.partial.absorbed == 0);
}

/// Replaces the placeholder `base` of a rewrite already (partly) taken with the hash.
pub fn settle(gpa: Allocator, o: *Open) Allocator.Error!void {
    if (o.journal.unhashed == null) return;
    const hash = diskHash(o);
    const j = &o.journal;
    var text = j.unhashed.?;
    j.unhashed = null;
    const taken = text.items.len;
    try text.appendSlice(gpa, j.text.items);
    const at = optext.JOURNAL_HEADER.len + "base ".len;
    assert(std.mem.eql(u8, text.items[at .. at + UNHASHED.len], UNHASHED));
    @memcpy(text.items[at .. at + UNHASHED.len], &hash);
    if (j.last_tx) |*l| l.offset += taken;
    j.text.deinit(gpa);
    j.text = text;
    j.rewrite = true;
    assert(std.mem.startsWith(u8, j.text.items, optext.JOURNAL_HEADER));
}

/// Appends records to the pending journal (no-op until the journal started).
pub fn appendJournal(
    gpa: Allocator,
    j: *JournalOut,
    recs: []const journal.Rec,
) Allocator.Error!void {
    if (!j.started) return;
    const start = j.text.items.len;
    try journal.encodeRecords(gpa, &j.text, recs);
    var txs: u64 = 0;
    for (recs) |r| txs += @intFromBool(r == .tx);
    assert(txs <= recs.len);
    j.txs += txs;
    j.bytes += j.text.items.len - start;
    assert(recs.len == 0 or j.text.items[j.text.items.len - 1] == '\n');
}

/// Rewrites the journal from the current lineage, hashing the disk bytes now.
pub fn rewriteJournal(gpa: Allocator, o: *Open) Allocator.Error!void {
    _ = diskHash(o);
    try rewriteJournalLazy(gpa, o);
    assert(o.journal.unhashed == null);
}

/// Rewrites the journal: header, `base`, the prelude if still valid, `hist` for the undo
/// entries below the saved state, `tx` above it. Clears redo.
pub fn rewriteJournalLazy(gpa: Allocator, o: *Open) Allocator.Error!void {
    const depth = o.saved_depth.?; // rewrites happen at a reachable disk state
    assert(depth <= o.undo.len);
    const base: []const u8 = switch (o.disk_hash) {
        .done => |*d| d,
        .partial => UNHASHED,
    };
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    try text.appendSlice(gpa, optext.JOURNAL_HEADER);
    try journal.encodeRecords(gpa, &text, &.{.{ .base = base }});
    const pl = preludeLen(o);
    const n = if (pl <= depth) pl else 0;
    if (n > 0) try join(gpa, &text, o.journal.prelude.text.items);
    assert(n <= o.undo.len);
    const recs = try gpa.alloc(journal.Rec, o.undo.len - n);
    defer gpa.free(recs);
    for (
        recs,
        n..,
    ) |*r, i| r.* = if (i < depth) .{ .hist = o.undoAt(i) } else .{ .tx = o.undoAt(i) };
    var rest: std.ArrayList(u8) = .empty;
    defer rest.deinit(gpa);
    try journal.encodeRecords(gpa, &rest, recs);
    try join(gpa, &text, rest.items);
    const unhashed: ?std.ArrayList(u8) = if (o.disk_hash == .partial) .empty else null;
    o.journal.deinit(gpa);
    o.journal = .{
        .started = true,
        .rewrite = true,
        .txs = o.undo.len,
        .bytes = text.items.len,
        .text = text,
        .unhashed = unhashed,
    };
    o.clearRedo(gpa);
    assert(std.mem.startsWith(u8, o.journal.text.items, optext.JOURNAL_HEADER));
}

fn idleNext(p: *const Project, active: ?DocHandle) ?DocHandle {
    if (active) |a| assert(a.index < open_mod.DOCS_MAX);
    if (active) |a| if (due(p, a, active)) return a;
    for (p.slots.items, 0..) |s, i| {
        if (s.open == null) continue;
        const h: DocHandle = .{ .index = @intCast(i), .generation = s.generation };
        if (due(p, h, active)) return h;
    }
    assert(p.slots.items.len <= open_mod.DOCS_MAX);
    return null;
}

fn due(p: *const Project, h: DocHandle, active: ?DocHandle) bool {
    const o = p.openRef(h) orelse return false;
    const is_active = if (active) |a| a.eql(h) else false;
    return idleHash(o, is_active) or idleOther(o);
}

fn idleHash(o: *const Open, active: bool) bool {
    const partial = o.disk_hash == .partial and o.disk.len > 0;
    return partial and (o.journal.unhashed != null or (active and !o.doc.readOnly()));
}

fn idleOther(o: *const Open) bool {
    const first = !o.journal.started and o.disk.len > 0 and !o.doc.readOnly();
    const hist = if (o.saved_depth) |d| d <= o.undo.len and preludeLen(o) < d else false;
    return o.doc.compactDue(1) or (first and hist);
}

fn preludeLen(o: *const Open) usize {
    const pr = o.journal.prelude;
    const valid = pr.entries > 0 and pr.entries <= o.undo.len and
        o.undoAt(pr.entries - 1).seq == pr.last_seq;
    const len = if (valid) pr.entries else 0;
    assert(len <= o.undo.len);
    return len;
}

fn preludeStep(gpa: Allocator, o: *Open, budget: usize) Allocator.Error!void {
    assert(budget > 0);
    const depth = o.saved_depth.?;
    assert(depth <= o.undo.len);
    var n = preludeLen(o);
    const text = &o.journal.prelude.text;
    if (n == 0) text.clearRetainingCapacity();
    const start = text.items.len;
    var chunk: std.ArrayList(u8) = .empty;
    defer chunk.deinit(gpa);
    while (n < depth and text.items.len - start < budget) : (n += 1) {
        chunk.clearRetainingCapacity();
        try journal.encodeRecords(gpa, &chunk, &.{.{ .hist = o.undoAt(n) }});
        try join(gpa, text, chunk.items);
    }
    assert(n > 0);
    assert(n <= depth);
    o.journal.prelude.entries = n;
    o.journal.prelude.last_seq = o.undoAt(n - 1).seq;
}

/// Appends `chunk` with a blank line between two non-empty parts.
fn join(gpa: Allocator, text: *std.ArrayList(u8), chunk: []const u8) Allocator.Error!void {
    if (text.items.len > 0 and chunk.len > 0) try text.append(gpa, '\n');
    try text.appendSlice(gpa, chunk);
    assert(text.items.len >= chunk.len);
}
