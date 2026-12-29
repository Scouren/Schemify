//! Open documents: the per-document state (`Open`: tables, undo/redo stacks, stages,
//! journal output, disk bytes and hash, pending save, conflict, recovery tail), the slot
//! table with generation-checked handles (`DocHandle`, capacity `DOCS_MAX`), and
//! open/create/close and the reads presenters use (`doc`, `isDirty`, `historyLen`, ...).
//!
//! Each `Open` is heap-allocated by the project's `gpa` (a slot holds a pointer) and owns
//! everything in it. A handle kept across `close` is stale: every call returns null/`E040`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");
const project_mod = @import("project.zig");
const document = @import("document.zig");
const journal = @import("journal.zig");
const ops_mod = @import("ops.zig");
const strings_mod = @import("strings.zig");
const code_mod = @import("code.zig");
const record = @import("record.zig");
const schematic = @import("schematic.zig");
const sidecar = @import("sidecar.zig");
const sync = @import("sync.zig");
const undo_budget = @import("undo_budget.zig");
const requests = @import("requests.zig");
const index = @import("index.zig");
const Project = project_mod.Project;
const Document = document.Document;
const Entry = ops_mod.Entry;
const Sym = strings_mod.Sym;
const ObjId = strings_mod.ObjId;
const Code = code_mod.Code;
const CodeError = code_mod.CodeError;
const FileKind = format.FileKind;

/// Open documents per project.
pub const DOCS_MAX: usize = 1 << 16;
/// Undo (plus redo) entries per document; the oldest drop first.
pub const UNDO_MAX: usize = 1 << 16;

/// A slot + generation; stale after `close`.
pub const DocHandle = extern struct {
    index: u32,
    generation: u32,

    /// Returns whether both name the same open.
    pub fn eql(a: DocHandle, b: DocHandle) bool {
        assert(@sizeOf(DocHandle) == 8);
        return a.index == b.index and a.generation == b.generation;
    }
};

comptime {
    assert(@sizeOf(DocHandle) == 8);
}

/// What a journal offered at open.
pub const Recovery = union(enum) { none, offer: u32, diverged: u32 };

/// The result of opening a file; `diags` is `gpa`-owned (caller frees).
pub const Opened = struct { handle: DocHandle, diags: []code_mod.Diag, recovery: Recovery };

/// Why an open failed: a parse error (diagnostics in the caller's list), a code, or the
/// file is already open (`already_open` holds its handle).
pub const OpenError = Allocator.Error || CodeError || error{ Invalid, AlreadyOpen };

/// A staged transaction: validated, ids drawn, not applied. Owns its arena.
pub const Stage = struct {
    id: u16,
    label: []const u8,
    ops: []ops_mod.Op,
    arena: std.heap.ArenaAllocator.State = .{},
    /// Accepted or rejected whole only (`Transaction.atomic`).
    atomic: bool = false,
    /// Per op, the lines of the block (a body, code, prose) it replaces or deletes, as they were
    /// when it was made; null for any other op (`stages.settle`).
    bases: []const ?Lines = &.{},
    /// Per op (empty: none yet), the lines its block had when an Accept was refused because they
    /// clashed: accepted again over those, the stage's go in where they do (`stages.ask`).
    over: []const ?Lines = &.{},
    /// How often that was.
    asked: u32 = 0,

    /// A block's lines.
    pub const Lines = []const []const u8;

    /// Builds a stage owning copies of `label` and `ops`.
    pub fn init(
        gpa: Allocator,
        id: u16,
        label: []const u8,
        ops: []const ops_mod.Op,
        bases: []const ?Lines,
    ) Allocator.Error!Stage {
        assert(bases.len == ops.len);
        var a: std.heap.ArenaAllocator = .init(gpa);
        errdefer a.deinit();
        const l = try a.allocator().dupe(u8, label);
        assert(l.len == label.len);
        const o = try ops_mod.cloneOps(a.allocator(), ops);
        assert(o.len == ops.len);
        const b = try dupeBases(a.allocator(), bases);
        return .{ .id = id, .label = l, .ops = o, .arena = a.state, .bases = b };
    }

    /// Copies of `bases` in `a`.
    pub fn dupeBases(a: Allocator, bases: []const ?Lines) Allocator.Error![]const ?Lines {
        const out = try a.alloc(?Lines, bases.len);
        for (out, bases) |*o, b| {
            o.* = null;
            const lines = try a.alloc([]const u8, (b orelse continue).len);
            for (lines, b.?) |*l, x| l.* = try a.dupe(u8, x);
            o.* = lines;
        }
        return out;
    }

    /// Frees the arena.
    pub fn deinit(s: *Stage, gpa: Allocator) void {
        assert(s.ops.len <= ops_mod.OPS_MAX);
        var a = s.arena.promote(gpa);
        a.deinit();
        s.* = undefined;
    }
};

/// One open document.
pub const Open = struct {
    lib: u8,
    dir: Sym,
    stem: Sym,
    doc: Document,
    /// Oldest first.
    undo: std.Deque(Entry) = .empty,
    undo_bytes: usize = 0,
    undo_budget: usize = undo_budget.UNDO_BYTES_MAX,
    /// Top last.
    redo: std.ArrayList(Entry) = .empty,
    next_seq: u64 = 1,
    /// Undo depth whose state equals `disk`; null = unreachable.
    saved_depth: ?usize = null,
    stages: std.ArrayList(Stage) = .empty,
    next_stage: u16 = 0,
    journal: sidecar.JournalOut = .{},
    /// Last loaded or saved bytes (the merge base), `gpa`-owned.
    disk: []u8 = &.{},
    /// Revision of the saved bytes, including saves that finish between working edits.
    disk_epoch: u32 = 0,
    disk_hash: sidecar.DiskHash = .{ .partial = .{} },
    pending_save: ?sync.PendingSave = null,
    conflict: ?sync.Conflict = null,
    /// A recovery offer pending (`tx`, `undo`, `redo` records).
    tail: ?[]journal.Parsed = null,
    /// Load re-id'd duplicates (`W001`): dirty until saved.
    fixups: bool = false,

    /// Frees the undo/redo stacks.
    pub fn clearHistory(o: *Open, gpa: Allocator) void {
        while (o.undo.popFront()) |e| {
            var x = e;
            x.deinit(gpa);
        }
        o.clearRedo(gpa);
        o.undo_bytes = 0;
        assert(o.undo.len == 0);
        assert(o.redo.items.len == 0);
    }

    /// Frees the redo stack.
    pub fn clearRedo(o: *Open, gpa: Allocator) void {
        for (o.redo.items) |*e| e.deinit(gpa);
        o.redo.clearRetainingCapacity();
        assert(o.redo.items.len == 0);
    }

    /// Frees the stages.
    pub fn clearStages(o: *Open, gpa: Allocator) void {
        for (o.stages.items) |*s| s.deinit(gpa);
        o.stages.clearRetainingCapacity();
        assert(o.stages.items.len == 0);
    }

    /// Frees a pending recovery tail.
    pub fn dropTail(o: *Open, gpa: Allocator) void {
        if (o.tail) |t| journal.freeParsed(gpa, t);
        o.tail = null;
        assert(o.tail == null);
    }

    /// Returns undo entry `i` (0 = oldest).
    pub fn undoAt(o: *const Open, i: usize) *Entry {
        assert(i < o.undo.len);
        return o.undo.atPtr(i);
    }

    /// Returns the top undo entry.
    pub fn undoTop(o: *const Open) ?*Entry {
        if (o.undo.len == 0) return null;
        return o.undo.atPtr(o.undo.len - 1);
    }
};

/// One slot of the open-document table.
pub const Slot = struct { generation: u32 = 0, open: ?*Open = null };

/// Frees an open and everything it owns.
pub fn destroyOpen(gpa: Allocator, o: *Open) void {
    assert(o.doc.kind != .project);
    assert(o.undo.len <= UNDO_MAX);
    o.clearHistory(gpa);
    o.undo.deinit(gpa);
    o.redo.deinit(gpa);
    o.clearStages(gpa);
    o.stages.deinit(gpa);
    o.journal.deinit(gpa);
    gpa.free(o.disk);
    if (o.conflict) |*c| c.deinit(gpa);
    o.dropTail(gpa);
    o.doc.deinit(gpa);
    gpa.destroy(o);
}

/// Whether the open is a new document nobody touched: no file holds it, and no edit was made. By
/// the edits counted, not the history kept: that may be cut.
pub fn untouched(o: *const Open) bool {
    return o.disk.len == 0 and o.next_seq == 1 and !o.fixups;
}

/// Returns whether the open has unsaved changes; an untouched one has none (`save` writes it).
pub fn dirty(o: *const Open) bool {
    if (o.saved_depth) |d| assert(d <= o.undo.len + o.redo.items.len);
    return !untouched(o) and (o.fixups or o.saved_depth != o.undo.len);
}

/// Why edits and saves of a document are refused: a newer format version, a change on disk that
/// is not settled, a recovery nobody answered.
pub const Refusal = enum(u8) { version, conflict, recovery };

fn refusal(o: *const Open) ?Refusal {
    assert(o.doc.version >= 1);
    if (o.doc.readOnly()) return .version;
    if (o.conflict != null) return .conflict;
    return if (o.tail != null) .recovery else null;
}

/// Returns whether edits and saves are refused (read-only, conflict, pending recovery).
pub fn refused(o: *const Open) bool {
    return refusal(o) != null;
}

/// Why edits of open document `h` are refused; null when they are taken.
pub fn whyRefused(p: *const Project, h: DocHandle) ?Refusal {
    assert(p.slots.items.len <= DOCS_MAX);
    return refusal(openRef(p, h) orelse return null);
}

const Bytes = enum { indexed, read };

/// Opens `relpath` of library `lib` from `bytes` (copied), installing `journal` when it
/// parses. `error.Invalid`: the file does not parse (`diags` holds the errors).
// tidy: allow(too-many-parameters) the open(lib, relpath, bytes, journal) + gpa, diags
pub fn open(
    p: *Project,
    gpa: Allocator,
    lib: []const u8,
    relpath: []const u8,
    bytes: []const u8,
    journal_bytes: ?[]const u8,
    diags: *std.ArrayList(format.Diagnostic),
) OpenError!Opened {
    const owned = try gpa.dupe(u8, bytes);
    assert(owned.len == bytes.len);
    return openWith(
        p,
        gpa,
        .{
            .lib = lib,
            .relpath = relpath,
            .bytes = owned,
            .journal = journal_bytes,
            .origin = .read,
        },
        diags,
    );
}

/// As `open`, taking ownership of `bytes` (the index's own bytes): the disk hash is the
/// index digest, so no idle hashing is needed.
// tidy: allow(too-many-parameters) as `open`
pub fn openIndexed(
    p: *Project,
    gpa: Allocator,
    lib: []const u8,
    relpath: []const u8,
    bytes: []u8,
    journal_bytes: ?[]const u8,
    diags: *std.ArrayList(format.Diagnostic),
) OpenError!Opened {
    assert(p.slots.items.len <= DOCS_MAX);
    return openWith(
        p,
        gpa,
        .{
            .lib = lib,
            .relpath = relpath,
            .bytes = bytes,
            .journal = journal_bytes,
            .origin = .indexed,
        },
        diags,
    );
}

const OpenArgs = struct {
    lib: []const u8,
    relpath: []const u8,
    bytes: []u8,
    journal: ?[]const u8,
    origin: Bytes,
};

fn openWith(
    p: *Project,
    gpa: Allocator,
    a: OpenArgs,
    diags: *std.ArrayList(format.Diagnostic),
) OpenError!Opened {
    var bytes_owned = true;
    defer if (bytes_owned) gpa.free(a.bytes);
    const lib = p.libs.find(a.lib) orelse return error.E001;
    const path = splitPath(a.relpath);
    const dir = try p.strings.intern(gpa, path.dir);
    const stem = try p.strings.intern(gpa, path.stem);
    var model = try format.parse(gpa, a.bytes, diags);
    defer model.deinit(gpa);
    const kind = model.fileKind();
    if (kind != .shprim and kind != .shcomp and kind != .shbench) return error.E027;
    if (p.findOpen(lib, dir, stem, kind) != null) return error.AlreadyOpen;
    var load_diags: std.ArrayList(code_mod.Diag) = .empty;
    errdefer load_diags.deinit(gpa);
    var d = try Document.fromFormat(gpa, &model, p.origins.take(), &load_diags);
    assert(d.kind == kind);
    var d_owned = true;
    errdefer if (d_owned) d.deinit(gpa);
    var reids = false;
    for (load_diags.items) |x| reids = reids or x.code == .W001;
    const o = try gpa.create(Open);
    o.* = .{ .lib = lib, .dir = dir, .stem = stem, .doc = d, .saved_depth = 0, .fixups = reids };
    d_owned = false;
    bytes_owned = false;
    o.disk = a.bytes;
    errdefer destroyOpen(gpa, o);
    if (a.origin == .indexed) {
        if (p.cells.find(lib, dir, stem, kind)) |row| {
            const h = p.cells.rows.items(.hash)[row];
            assert(std.mem.eql(u8, &h, &index.sha256(a.bytes)));
            o.disk_hash = .{ .done = index.hex(h) };
        }
    }
    const recovery = try installFrom(gpa, o, a.journal);
    const handle = try alloc(p, gpa, o);
    assert((o.tail != null) == (recovery != .none));
    return .{ .handle = handle, .diags = try load_diags.toOwnedSlice(gpa), .recovery = recovery };
}

fn installFrom(gpa: Allocator, o: *Open, journal_bytes: ?[]const u8) Allocator.Error!Recovery {
    const jb = journal_bytes orelse return .none;
    assert(o.doc.version >= 1);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const recs = journal.parseJournal(gpa, arena.allocator(), jb, o.doc.kind) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.E028 => return .none,
    };
    const hash = sidecar.diskHash(o);
    var an = try journal.analyze(gpa, recs, &hash, UNDO_MAX);
    defer an.deinit(gpa);
    return installJournal(gpa, o, &an);
}

/// Moves an analysis into a fresh open: next seq, stacks (when matched), tail.
fn installJournal(gpa: Allocator, o: *Open, an: *journal.Analysis) Allocator.Error!Recovery {
    assert(o.undo.len == 0);
    assert(o.tail == null);
    o.next_seq = an.next_seq;
    o.journal.started = an.matched;
    if (an.matched) {
        try o.undo.ensureTotalCapacity(gpa, an.undo.items.len);
        for (an.undo.items) |e| o.undo.pushBackAssumeCapacity(e);
        an.undo.clearRetainingCapacity();
        o.redo.deinit(gpa);
        o.redo = an.redo;
        an.redo = .empty;
        o.saved_depth = o.undo.len;
        undo_budget.recount(o);
    }
    const n: u32 = @intCast(an.tail.items.len);
    if (n == 0) return .none;
    o.tail = try an.tail.toOwnedSlice(gpa);
    assert(o.tail.?.len == n);
    return if (an.matched) .{ .offer = n } else .{ .diverged = n };
}

/// Creates a new empty document (a `.shcomp` starts with `impl sch schematic`). Never
/// saved, so dirty. `E001` unknown library, `E027` not a cell kind, `E043` too many open.
pub fn create(
    p: *Project,
    gpa: Allocator,
    lib_name: []const u8,
    relpath: []const u8,
    kind: FileKind,
) (Allocator.Error || CodeError)!DocHandle {
    const lib = p.libs.find(lib_name) orelse return error.E001;
    if (kind != .shprim and kind != .shcomp and kind != .shbench) return error.E027;
    const path = splitPath(relpath);
    const dir = try p.strings.intern(gpa, path.dir);
    const stem = try p.strings.intern(gpa, path.stem);
    const o = try gpa.create(Open);
    o.* = .{ .lib = lib, .dir = dir, .stem = stem, .doc = .init(kind, p.origins.take()) };
    errdefer destroyOpen(gpa, o);
    if (kind != .shbench) { // what its kind cannot be saved without
        var fields: [2][]const u8 = if (kind == .shcomp)
            .{ "sch", "schematic" }
        else
            .{ "spice", "spice" };
        const rec: record.RecordBuf = .{ .kind = .impl, .fields = &fields };
        _ = try o.doc.insert(gpa, &rec, null);
    }
    const h = try alloc(p, gpa, o);
    assert(!isDirty(p, h));
    assert(p.doc(h).?.kind == kind);
    return h;
}

/// Whether no file ever held `h`, nor a journal: its name is free to change.
pub fn isNew(p: *const Project, h: DocHandle) bool {
    const o = p.openRef(h) orelse return false;
    return o.disk.len == 0 and !o.journal.started;
}

/// Gives the new document `h` (`isNew`) the name `relpath` in its library.
pub fn rename(p: *Project, gpa: Allocator, h: DocHandle, relpath: []const u8) Allocator.Error!void {
    assert(isNew(p, h));
    const o = p.openRef(h).?;
    const path = splitPath(relpath);
    o.dir = try p.strings.intern(gpa, path.dir);
    o.stem = try p.strings.intern(gpa, path.stem);
}

/// Closes a document; returns whether it was dirty. `E040` stale.
pub fn close(p: *Project, gpa: Allocator, h: DocHandle) CodeError!bool {
    const s = slotMut(p, h) orelse return error.E040;
    const o = s.open.?;
    s.open = null;
    s.generation +%= 1;
    const was = dirty(o);
    destroyOpen(gpa, o);
    assert(p.openRef(h) == null);
    assert(s.generation != h.generation); // the handle is stale now
    return was;
}

/// Returns the document of `h`.
pub fn doc(p: *const Project, h: DocHandle) ?*const Document {
    const o = p.openRef(h) orelse return null;
    assert(o.doc.version >= 1);
    return &o.doc;
}

/// Appends every live handle, in slot order, to `out`.
pub fn handles(
    p: *const Project,
    gpa: Allocator,
    out: *std.ArrayList(DocHandle),
) Allocator.Error!void {
    assert(p.slots.items.len <= DOCS_MAX);
    try out.ensureUnusedCapacity(gpa, p.slots.items.len);
    for (p.slots.items, 0..) |s, i| {
        if (s.open != null) out.appendAssumeCapacity(
            .{ .index = @intCast(i), .generation = s.generation },
        );
    }
    assert(out.items.len <= DOCS_MAX);
}

/// Returns whether `h` has unsaved changes (false when stale).
pub fn isDirty(p: *const Project, h: DocHandle) bool {
    const o = p.openRef(h) orelse return false;
    return dirty(o);
}

/// Returns (undo, redo) depths.
pub fn historyLen(p: *const Project, h: DocHandle) [2]usize {
    const o = p.openRef(h) orelse return .{ 0, 0 };
    assert(o.undo.len <= UNDO_MAX);
    assert(o.redo.items.len <= UNDO_MAX);
    return .{ o.undo.len, o.redo.items.len };
}

/// Appends the undo labels, oldest first, to `out` (borrowed until the next edit).
pub fn undoLabels(
    p: *const Project,
    gpa: Allocator,
    h: DocHandle,
    out: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const o = p.openRef(h) orelse return;
    assert(o.undo.len <= UNDO_MAX);
    try out.ensureUnusedCapacity(gpa, o.undo.len);
    for (0..o.undo.len) |i| out.appendAssumeCapacity(o.undoAt(i).label);
    assert(out.items.len <= UNDO_MAX);
}

/// One redundant override: the instance and the key (in the caller arena).
const Redundant = struct { id: ObjId, key: []const u8 };

/// Overrides equal (as text) to their param's default, sorted by (id, key).
pub fn redundantOverrides(
    p: *const Project,
    arena: Allocator,
    h: DocHandle,
) Allocator.Error![]Redundant {
    // tidy: allow(missing-reserve) redundant overrides are few; their count is not known
    var out: std.ArrayList(Redundant) = .empty;
    const o = p.openRef(h) orelse return out.items;
    assert(o.doc.kind != .project);
    const d = &o.doc;
    const s = &d.strings;
    const inst = d.instances.slice();
    for (inst.items(.id), inst.items(.cell), inst.items(.attrs)) |id, cell, sp| {
        const row = p.resolveAt(o.lib, o.dir, s.get(cell)) catch continue;
        const iface = p.interface(row) orelse continue;
        for (sp.start..sp.end()) |ai| {
            const key = s.get(d.pool.attr_key.items[ai]);
            const vals = d.pool.values(@intCast(ai));
            if (!schematic.isOverride(key) or vals.len != 1) continue;
            const def = paramDefault(iface, key) orelse continue;
            if (std.mem.eql(u8, def, s.get(vals[0]))) try out.append(
                arena,
                .{ .id = id, .key = key },
            );
        }
    }
    std.mem.sort(Redundant, out.items, {}, redundantLess);
    for (out.items) |r| assert(d.findId(r.id) != null);
    return out.items;
}

/// The default text of param `key` in symbol document `iface`, if it declares one.
pub fn paramDefault(iface: *const Document, key: []const u8) ?[]const u8 {
    assert(key.len > 0);
    for (iface.params.items(.fields)) |f| {
        if (std.mem.eql(u8, iface.strings.get(f[0]), key)) return iface.strings.get(f[1]);
    }
    return null;
}

fn redundantLess(_: void, a: Redundant, b: Redundant) bool {
    if (a.id != b.id) return @backingInt(a.id) < @backingInt(b.id);
    return std.mem.order(u8, a.key, b.key) == .lt;
}

/// The transaction that drops every redundant override (texts in `arena`).
pub fn canonicalizeOverrides(
    p: *const Project,
    arena: Allocator,
    h: DocHandle,
) Allocator.Error!ops_mod.Transaction {
    const red = try redundantOverrides(p, arena, h);
    const ops = try arena.alloc(ops_mod.Op, red.len);
    if (red.len > 0) {
        const d = p.doc(h).?;
        for (ops, red) |*op, r| op.* = .{
            .remove_attr = .{
                // tidy: allow(allocation-in-loop) each op owns its key texts in the caller arena
                .target = .{ .kind = .inst, .key = try r.id.dupe(arena, &d.strings) },
                .key = try arena.dupe(u8, r.key),
            },
        };
    }
    assert(ops.len == red.len);
    return .{ .label = "drop overrides equal to defaults", .ops = ops };
}

/// Returns the open of `h`, or null when stale.
pub fn openRef(p: *const Project, h: DocHandle) ?*Open {
    assert(p.slots.items.len <= DOCS_MAX);
    if (h.index >= p.slots.items.len) return null;
    const s = p.slots.items[h.index];
    if (s.generation != h.generation) return null;
    return s.open;
}

fn alloc(p: *Project, gpa: Allocator, o: *Open) (Allocator.Error || CodeError)!DocHandle {
    assert(p.slots.items.len <= DOCS_MAX);
    var i: usize = 0;
    while (i < p.slots.items.len and p.slots.items[i].open != null) i += 1;
    if (i == p.slots.items.len) {
        if (i >= DOCS_MAX) return error.E043;
        try p.slots.append(gpa, .{});
    }
    p.slots.items[i].open = o;
    const h: DocHandle = .{ .index = @intCast(i), .generation = p.slots.items[i].generation };
    assert(p.openRef(h) == o);
    return h;
}

fn slotMut(p: *Project, h: DocHandle) ?*Slot {
    assert(p.slots.items.len <= DOCS_MAX);
    if (h.index >= p.slots.items.len) return null;
    const s = &p.slots.items[h.index];
    assert(h.index < DOCS_MAX);
    if (s.generation != h.generation or s.open == null) return null;
    return s;
}

const FilePath = struct { dir: []const u8, stem: []const u8 };

fn splitPath(relpath: []const u8) FilePath {
    const slash = std.mem.lastIndexOfScalar(u8, relpath, '/');
    const dir = if (slash) |s| relpath[0..s] else "";
    const file = if (slash) |s| relpath[s + 1 ..] else relpath;
    const stem = if (std.mem.lastIndexOfScalar(u8, file, '.')) |d| file[0..d] else file;
    assert(std.mem.indexOfScalar(u8, stem, '/') == null);
    assert(dir.len + stem.len <= relpath.len);
    return .{ .dir = dir, .stem = stem };
}

comptime {
    _ = requests;
}
