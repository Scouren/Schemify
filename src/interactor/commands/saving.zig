//! Saves off the frame thread: `file.save` and Save As queue rows, the app's pump hands them to the
//! platform writer and takes the outcomes, and frame step 8 (`landed`) tells the documents. Nothing
//! here does I/O except through `pump`'s `io`.
//!
//! Data (`Saves`, one per editor): `jobs` the saves in queue order (≤ `JOBS_MAX`, at most
//! one per document; a save asked for while one is queued is kept in `resave` and queued
//! when the first lands), `plain` journal writes (no outcome), `reads` the disk reads the
//! pump answers (`opening.zig`), `created` the new files the agent staged.
//!
//! A document stays dirty until its bytes are on disk; a failed save leaves it dirty and
//! the status says why. The pump is generic over the writer (`platform.Writer` in the app,
//! a synchronous stand-in in the tests): `save`, `write`, `append`, `takeSaved`.
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const ed = @import("editor.zig");
const files = @import("files.zig");
const session_mod = @import("../../entity/session/session.zig");
const opening = @import("opening.zig");
const chores = @import("chores.zig");
const disk = @import("disk.zig");
const platform = @import("../platform/platform.zig");
const Editor = ed.Editor;
const DocHandle = doc.open.DocHandle;

/// Saves queued at most (the writer's queue holds 64 jobs).
pub const JOBS_MAX = 64;
/// New files that may wait for the person's verdict at once.
const CREATED_MAX = 16;

/// What a job writes.
pub const Kind = enum(u8) {
    /// A document's own file: marked saved when it lands.
    doc,
    /// The same for a new document, whose file is made (refused when it exists).
    first,
    /// Save As: a new file the document is copied to (refused when it exists).
    copy,
    /// A new cell file (Make subcircuit's): indexed when it lands (refused when it exists).
    cell,
    /// A new bench file (New bench): indexed and opened in a tab when it lands.
    bench,
};

/// A save's outcome, as the writer took it back (`bytes` and `err` are `gpa`-owned).
const Done = struct { bytes: []u8, err: ?[]u8 };

/// One queued save.
pub const Job = struct {
    kind: Kind,
    /// The document saved, or copied.
    doc: DocHandle,
    /// The file written (`gpa`-owned).
    path: []u8,
    /// The bytes until the pump queues them (`gpa`-owned).
    bytes: ?[]u8,
    ticket: ?u64 = null,
    done: ?Done = null,
    /// The person said to write over what is there, or is read-only.
    replace: bool = false,
    /// Save As: the copy is of the symbol alone, and the original had unsaved edits.
    copy: struct { symbol: bool = false, dirty: bool = false } = .{},
};

/// A journal write without an outcome: replace the file, or append (`gpa`-owned).
pub const Plain = struct { path: []u8, bytes: []u8, append: bool };

/// What the disk read is for.
pub const Then = union(enum) {
    /// Open the file in a tab.
    open,
    /// Open recent file `i`: a missing file leaves the list.
    recent: u32,
    /// Reload document `h` from the file.
    reload: DocHandle,
    /// Open the file as a document without a tab and merge its schematic (File → Merge).
    merge,
    /// Show the file as waves (the waves chooser; `rel` is its name).
    waves,
    /// Open the file as a document without a tab and descend into it (`descend_cmd.land`);
    /// `Read.sel.value` is the instance's name.
    descend: Descent,
    /// Open the file as a document without a tab and compare document `base` with it
    /// (Highlight -> compare schematics, `visual_compare.landed`).
    compare: DocHandle,
};

/// How a descent shows its child: which side of the cell, and as a tab or a pushed level.
pub const Descent = struct { view: session_mod.View, tab: bool };

/// What to select once an opened cell shows: the objects whose `field` (`name`, `*`) is
/// `value` (`value` `gpa`-owned; `field` a literal).
pub const Select = struct { field: []const u8, value: []u8 };

/// A disk read for the pump (`path` and `rel` `gpa`-owned). `rel` is the file in library
/// row `lib`.
pub const Read = struct { path: []u8, rel: []u8, lib: u8, then: Then, sel: ?Select = null };

/// The editor's save tables.
pub const Saves = struct {
    jobs: std.ArrayList(Job) = .empty,
    plain: std.ArrayList(Plain) = .empty,
    reads: std.ArrayList(Read) = .empty,
    resave: std.ArrayList(DocHandle) = .empty,
    created: std.ArrayList(DocHandle) = .empty,
    /// Library rows to index again (distinct, ≤ 256).
    reindex: std.ArrayList(u8) = .empty,
    /// Where the recent list persists (`gpa`-owned); null: nowhere.
    recent_path: ?[]u8 = null,
    /// `project.reload` was asked: the app re-reads the manifest and the index.
    project_reload: bool = false,
    /// That reload says nothing: what asked for it has said more.
    reload_quiet: bool = false,
    /// When the project's files were last looked at (`disk.look`), and the libraries' folders.
    looked_ms: u64 = 0,
    folders: std.ArrayList(disk.Folder) = .empty,
    /// What the pump does besides the writer: removes, listings, waits, a project switch.
    pending: chores.Pending = .{},

    /// Frees every row.
    pub fn deinit(s: *Saves, gpa: Allocator) void {
        assert(s.jobs.items.len <= JOBS_MAX);
        for (s.jobs.items) |j| freeJob(gpa, j);
        for (s.plain.items) |p| {
            gpa.free(p.path);
            gpa.free(p.bytes);
        }
        for (s.reads.items) |r| freeRead(gpa, r);
        s.jobs.deinit(gpa);
        s.plain.deinit(gpa);
        s.reads.deinit(gpa);
        s.resave.deinit(gpa);
        s.created.deinit(gpa);
        s.reindex.deinit(gpa);
        if (s.recent_path) |p| gpa.free(p);
        s.pending.deinit(gpa);
        s.dropFolders(gpa);
        s.folders.deinit(gpa);
        s.* = undefined;
    }

    /// Forgets the folders of the libraries.
    pub fn dropFolders(s: *Saves, gpa: Allocator) void {
        for (s.folders.items) |f| gpa.free(f.path);
        s.folders.clearRetainingCapacity();
    }

    /// Whether anything waits on the writer or the pump (the window wakes to poll it).
    pub fn busy(s: *const Saves) bool {
        assert(s.jobs.items.len <= JOBS_MAX);
        return s.jobs.items.len > 0 or s.plain.items.len > 0 or s.reads.items.len > 0 or
            s.project_reload or s.reindex.items.len > 0 or s.pending.busy();
    }

    /// Whether `h` has a save queued (still dirty).
    pub fn isSaving(s: *const Saves, h: DocHandle) bool {
        assert(s.jobs.items.len <= JOBS_MAX);
        for (s.jobs.items) |j| switch (j.kind) {
            .doc, .first => if (j.doc.eql(h)) return true,
            else => {},
        };
        return false;
    }
};

/// What `save` did.
pub const Outcome = enum(u8) { queued, clean, refused };

/// Queues `h`'s save: the document's canonical text now, the write on the writer's thread.
/// A clean document is not rewritten; a refusal says why in the status.
pub fn save(e: *Editor, h: DocHandle) Allocator.Error!Outcome {
    return saveOver(e, h, false);
}

/// `save`; `replace`: also over a file that is in a new document's way, or read-only.
pub fn saveOver(e: *Editor, h: DocHandle, replace: bool) Allocator.Error!Outcome {
    const s = &e.saves;
    assert(s.jobs.items.len <= JOBS_MAX);
    if (s.isSaving(h)) {
        // `doc` keeps one pending save: queue this one once the first lands.
        for (s.resave.items) |r| if (r.eql(h)) return .queued;
        try s.resave.append(e.gpa, h);
        return .queued;
    }
    const path = e.session.docs.pathOf(h) orelse {
        try e.say("not a file document");
        return .refused;
    };
    if (s.jobs.items.len >= JOBS_MAX) {
        try e.say("too many saves queued");
        return .refused;
    }
    const made = e.project.save(e.gpa, h) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |c| {
            if (c == error.E025) if (files.missing(e.project.doc(h).?)) |why| {
                try e.sayf("Not saved: {s}", .{why});
                return .refused;
            };
            const why = files.lockedWhy(e, h);
            const code = doc.Code.fromError(c);
            if (why.len > 0) try e.refusef("Not saved. {s}", .{why}) else {
                try e.refusef("save refused: {s} {s}", .{ code.asStr(), code.meaning() });
            }
            return .refused;
        },
    };
    const bytes = made orelse return .clean;
    errdefer e.gpa.free(bytes);
    try flushJournal(e, h);
    const own = try e.gpa.dupe(u8, path);
    errdefer e.gpa.free(own);
    // The first save of a new document makes its file; it replaces none.
    const kind: Kind = if (e.project.openRef(h).?.disk.len == 0) .first else .doc;
    try s.jobs.append(e.gpa, .{
        .kind = kind,
        .doc = h,
        .path = own,
        .bytes = bytes,
        .replace = replace,
    });
    return .queued;
}

/// Queues `bytes` (`gpa`-owned, taken) as a new file at absolute `path`: Save As's copy.
pub fn copy(
    e: *Editor,
    h: DocHandle,
    path: []const u8,
    bytes: []u8,
    how: struct { symbol: bool, replace: bool },
) Allocator.Error!void {
    assert(path.len > 0);
    assert(path[0] == '/');
    assert(e.saves.jobs.items.len <= JOBS_MAX);
    if (e.saves.jobs.items.len >= JOBS_MAX) {
        e.gpa.free(bytes);
        return e.say("too many saves queued");
    }
    errdefer e.gpa.free(bytes);
    const own = try e.gpa.dupe(u8, path);
    errdefer e.gpa.free(own);
    try e.saves.jobs.append(e.gpa, .{
        .kind = .copy,
        .doc = h,
        .path = own,
        .bytes = bytes,
        .replace = how.replace,
        .copy = .{ .symbol = how.symbol, .dirty = e.project.isDirty(h) },
    });
}

/// Queues `bytes` (`gpa`-owned, taken) as the new file `path` of kind `kind` (`.cell` or `.bench`);
/// `h` is the document the command ran on.
pub fn newFile(
    e: *Editor,
    kind: Kind,
    h: DocHandle,
    path: []const u8,
    bytes: []u8,
) Allocator.Error!void {
    assert(kind == .cell or kind == .bench);
    assert(path.len > 0);
    assert(path[0] == '/');
    if (e.saves.jobs.items.len >= JOBS_MAX) {
        e.gpa.free(bytes);
        return e.say("too many saves queued");
    }
    errdefer e.gpa.free(bytes);
    const own = try e.gpa.dupe(u8, path);
    errdefer e.gpa.free(own);
    try e.saves.jobs.append(e.gpa, .{ .kind = kind, .doc = h, .path = own, .bytes = bytes });
}

/// Whether a new file may not take `path`: a queued new file or copy will write it (the
/// name is reserved from the command to its landing; an existing file is refused when the
/// writer takes the job).
pub fn nameQueued(e: *const Editor, path: []const u8) bool {
    for (e.saves.jobs.items) |j| if (j.kind != .doc and std.mem.eql(u8, j.path, path)) return true;
    return false;
}

/// Queues `h`'s pending journal text after the records already queued, to the document's journal
/// file.
pub fn flushJournal(e: *Editor, h: DocHandle) Allocator.Error!void {
    const w = (try e.project.takeJournal(e.gpa, h)) orelse return;
    const path = e.session.docs.journalOf(h) orelse return e.gpa.free(w.text);
    errdefer e.gpa.free(w.text);
    const own = try e.gpa.dupe(u8, path);
    errdefer e.gpa.free(own);
    try e.saves.plain.append(e.gpa, .{ .path = own, .bytes = w.text, .append = !w.rewrite });
}

/// Queues `bytes` as the whole of file `path`: the writer replaces it. Both are copied.
pub fn write(e: *Editor, path: []const u8, bytes: []const u8) Allocator.Error!void {
    assert(path.len < 1 << 16);
    const own = try e.gpa.dupe(u8, path);
    errdefer e.gpa.free(own);
    const text = try e.gpa.dupe(u8, bytes);
    errdefer e.gpa.free(text);
    try e.saves.plain.append(e.gpa, .{ .path = own, .bytes = text, .append = false });
}

/// Hands the rows to the writer `w` and takes the outcomes it has (frame step 8 applies
/// them); answers the reads with `io`. Call it after the frame step.
pub fn pump(e: *Editor, io: std.Io, w: anytype) Allocator.Error!void {
    assert(e.saves.jobs.items.len <= JOBS_MAX);
    for (e.saves.plain.items) |p| try sendPlain(e, w, p);
    e.saves.plain.clearRetainingCapacity();
    for (e.saves.jobs.items) |*j| try send(e, io, w, j);
    while (w.takeSaved()) |sv| take(e, sv.ticket, sv.bytes, sv.err);
    try opening.answer(e, io);
    try chores.answer(e, io);
    try disk.look(e, io);
}

fn sendPlain(e: *Editor, w: anytype, p: Plain) Allocator.Error!void {
    defer e.gpa.free(p.path);
    const err = if (p.append) try w.append(p.path, p.bytes) else try w.write(p.path, p.bytes);
    const msg = err orelse return;
    defer e.gpa.free(msg);
    try e.sayf("{s}", .{msg});
}

/// Queues `j`'s bytes on `w`; a new file onto an existing one, and a save of a read-only one, are
/// answered at once.
fn send(e: *Editor, io: std.Io, w: anytype, j: *Job) Allocator.Error!void {
    const bytes = j.bytes orelse return;
    assert(j.ticket == null);
    assert(j.done == null);
    const why: ?[]const u8 = if (j.replace)
        null
    else if (j.kind == .doc)
        if (platform.fs.readOnly(io, j.path)) "it is read-only" else null
    else if (platform.fs.exists(io, j.path)) "exists, choose another name" else null;
    if (why) |m| {
        j.done = .{ .bytes = bytes, .err = try e.gpa.dupe(u8, m) };
    } else if (j.kind == .doc) {
        if (try disk.newer(e, io, j.doc, j.path)) |other| {
            j.done = .{ .bytes = bytes, .err = try e.gpa.dupe(u8, other) };
        } else j.ticket = @backingInt(try w.save(j.path, bytes));
    } else j.ticket = @backingInt(try w.save(j.path, bytes));
    j.bytes = null;
}

/// Gives job `ticket` its outcome (`bytes` and `err` `gpa`-owned, taken).
fn take(e: *Editor, ticket: anytype, bytes: []u8, err: ?[]const u8) void {
    const t: u64 = @backingInt(ticket);
    for (e.saves.jobs.items) |*j| {
        if (j.ticket != t) continue;
        j.done = .{ .bytes = bytes, .err = if (err) |m| @constCast(m) else null };
        return;
    }
    e.gpa.free(bytes);
    if (err) |m| e.gpa.free(m);
}

/// Frame step 8: applies the saves that landed, in queue order: the document is clean
/// unless edited meanwhile, or the status says why not. Returns whether any landed.
pub fn landed(e: *Editor) Allocator.Error!bool {
    const s = &e.saves;
    assert(s.jobs.items.len <= JOBS_MAX);
    var any = false;
    var i: usize = 0;
    while (i < s.jobs.items.len) {
        if (s.jobs.items[i].done == null) {
            i += 1;
            continue;
        }
        const j = s.jobs.orderedRemove(i);
        defer freeJob(e.gpa, j);
        any = true;
        switch (j.kind) {
            .doc, .first => try landedDoc(e, j),
            .copy => try landedCopy(e, j),
            .cell, .bench => try landedNew(e, j),
        }
    }
    if (any) e.flags.ui_stale = true;
    return any;
}

fn landedDoc(e: *Editor, j: Job) Allocator.Error!void {
    const h = j.doc;
    const done = j.done.?;
    assert(j.kind == .doc or j.kind == .first);
    if (e.project.doc(h) == null) return; // closed meanwhile
    const name = e.session.docs.name(h);
    if (done.err) |msg| {
        try e.refusef("{s} not saved: {s}", .{ name, msg });
    } else if (e.project.saved(e.gpa, h, done.bytes)) |_| {
        try flushJournal(e, h); // the journal's `save` record
        try noteIndex(e, h);
        try e.out.saved.append(e.gpa, h); // plugins hear `Saved`
        if (j.kind == .first) try opening.remember(e, h);
        if (j.kind == .first and j.replace) try reindex(e, 0); // the index has the old one
        try e.sayf("saved {s}", .{name});
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => try e.refusef("{s} not saved: save: {t}", .{ name, err }),
    }
    createdSaved(e, h);
    e.session.docs.bump(h);
    for (e.saves.resave.items, 0..) |r, k| if (r.eql(h)) {
        _ = e.saves.resave.swapRemove(k);
        _ = try save(e, h);
        break;
    };
}

/// A Save As copy landed: the new file opens from the bytes written and takes the old
/// document's place in its tab; unsaved edits of the old one move over. A symbol saved alone opens
/// in a tab of its own.
fn landedCopy(e: *Editor, j: Job) Allocator.Error!void {
    const done = j.done.?;
    assert(j.kind == .copy);
    if (done.err) |msg| return e.sayf("{s}: {s}", .{ files.shownPath(e, j.path), msg });
    const rel = opening.relToCells(e, j.path) orelse
        return e.sayf("{s}: outside the project", .{j.path});
    const new = (try opening.openBytes(e, 0, j.path, rel, done.bytes, null)) orelse return;
    const alone = e.project.doc(new).?.kind == .shprim; // it has no schematic to show
    const view: session_mod.View = if (alone) .symbol else .schematic;
    const tabs = &e.session.tabs;
    // A symbol saved alone is no copy to go on with: the cell stays in its tab.
    if (tabs.tabs.items[tabs.active].depth == 1 and !j.copy.symbol) {
        e.flags.sel_moved = tabs.show(&e.sel, new, view, false) or e.flags.sel_moved;
    } else try tabs.openTab(e.gpa, &e.sel, new, view, false);
    if (j.copy.dirty and !j.copy.symbol and e.project.doc(j.doc) != null and !shows(e, j.doc)) {
        files.dropDoc(e, j.doc);
    }
    try opening.remember(e, new);
    if (j.replace) try reindex(e, 0) else try noteIndex(e, new);
    e.g.tool = .idle;
    try e.sayf("saved as {s}", .{files.shownPath(e, j.path)});
}

/// A new cell or bench file landed: its library is indexed again (an instance in the parent
/// resolves to it from then on); a bench opens in a tab from the bytes written.
fn landedNew(e: *Editor, j: Job) Allocator.Error!void {
    const done = j.done.?;
    assert(j.kind == .cell or j.kind == .bench);
    if (done.err) |msg| return e.sayf("{s}: {s}", .{ files.shownPath(e, j.path), msg });
    const rel = opening.relToCells(e, j.path) orelse
        return e.sayf("{s}: outside the project", .{j.path});
    try reindex(e, 0);
    if (j.kind == .cell) return e.sayf("new cell {s}", .{rel});
    const new = (try opening.openBytes(e, 0, j.path, rel, done.bytes, null)) orelse return;
    try e.session.tabs.openTab(e.gpa, &e.sel, new, .schematic, false);
    try e.sayf("new bench {s}: Settings holds its sources and analyses", .{rel});
}

/// Queues `h`'s library for a new index when `h`'s file is a cell the index lacks (a new
/// cell was saved: the explorer and the choosers list it once the app indexed it).
fn noteIndex(e: *Editor, h: DocHandle) Allocator.Error!void {
    const o = e.project.openRef(h) orelse return;
    if (e.project.cells.find(o.lib, o.dir, o.stem, o.doc.kind) != null) return;
    try reindex(e, o.lib);
}

/// Queues library row `lib` to be indexed again.
pub fn reindex(e: *Editor, lib: u8) Allocator.Error!void {
    const rows = e.saves.reindex.items;
    assert(rows.len <= session_mod.LIBS_MAX);
    if (std.mem.indexOfScalar(u8, rows, lib) == null) try e.saves.reindex.append(e.gpa, lib);
}

/// Whether any tab level shows `h`.
pub fn shows(e: *const Editor, h: DocHandle) bool {
    const t = &e.session.tabs;
    for (t.tabs.items) |tab| {
        for (t.levelsOf(tab)) |level| if (level.doc.eql(h)) return true;
    }
    return false;
}

/// Registers `h`, an empty document the agent stages a new file on: step 13 saves it once
/// accepted and closes it when nothing was.
pub fn markCreated(e: *Editor, h: DocHandle) Allocator.Error!void {
    assert(e.saves.created.items.len <= CREATED_MAX);
    if (e.saves.created.items.len >= CREATED_MAX) {
        return e.say("16 new files wait: decide them first");
    }
    try e.saves.created.append(e.gpa, h);
}

/// Frame step 13: every new file no stage of which waits is settled. Accepted (its undo
/// stack holds the commit): saved, as Ctrl+S does. Never accepted: closed, no file.
/// Returns whether anything happened.
pub fn settleCreated(e: *Editor) Allocator.Error!bool {
    const s = &e.saves;
    assert(s.created.items.len <= CREATED_MAX);
    var any = false;
    var i: usize = 0;
    while (i < s.created.items.len) {
        const h = s.created.items[i];
        if (e.project.doc(h) == null) {
            _ = s.created.swapRemove(i);
        } else if (s.isSaving(h) or doc.requests.stages(&e.project, h).len > 0) {
            i += 1;
        } else if (e.project.historyLen(h)[0] == 0) {
            _ = s.created.swapRemove(i);
            try files.closeDoc(e, h);
            any = true;
        } else {
            // It stays an unsaved document when refused: the person's to save or close.
            if (try save(e, h) == .queued) i += 1 else _ = s.created.swapRemove(i);
            any = true;
        }
    }
    return any;
}

fn createdSaved(e: *Editor, h: DocHandle) void {
    const s = &e.saves;
    for (s.created.items, 0..) |c, k| if (c.eql(h)) {
        _ = s.created.swapRemove(k);
        return;
    };
}

fn freeJob(gpa: Allocator, j: Job) void {
    gpa.free(j.path);
    if (j.bytes) |b| gpa.free(b);
    if (j.done) |d| {
        gpa.free(d.bytes);
        if (d.err) |m| gpa.free(m);
    }
}

/// Frees a read row's strings.
pub fn freeRead(gpa: Allocator, r: Read) void {
    gpa.free(r.path);
    gpa.free(r.rel);
    if (r.sel) |x| gpa.free(x.value);
}

test {
    std.testing.refAllDecls(@This());
}
