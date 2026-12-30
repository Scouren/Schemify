//! Opening and reloading files, the recent list (`session.reload`): each command queues a `Read`
//! row, the pump reads the file and `answer` finishes the command with its bytes.
//!
//! A file opens in the project's own library (`""`, under the cell root) or in the library row an
//! indexed cell names. A recent file of another project asks the app to switch to its project
//! (`chores.requestSwitch`). Allocation failure is the only error; a refusal is the status line.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const format = @import("../../entity/format/format.zig");
const session_mod = @import("../../entity/session/session.zig");
const ed = @import("editor.zig");
const node_id = @import("node_id.zig");
const files = @import("files.zig");
const saving = @import("saving.zig");
const shell = @import("shell.zig");
const chores = @import("chores.zig");
const disk = @import("disk.zig");
const choose_pick = @import("choose_pick.zig");
const dialogs = @import("dialogs.zig");
const visual_compare = @import("visual_compare.zig");
const descend_cmd = @import("descend_cmd.zig");
const waves = @import("waves.zig");
const platform = @import("../platform/platform.zig");
const panes = @import("../../entity/panes/panes.zig");
const Editor = ed.Editor;
const DocHandle = doc.open.DocHandle;

/// Bytes of a file the editor reads at most.
pub const READ_MAX = 64 << 20;

/// `path` relative to the project's cell root, if it is inside it.
pub fn relToCells(e: *const Editor, path: []const u8) ?[]const u8 {
    const root = e.session.cellRoot();
    assert(root.len > 0);
    if (path.len <= root.len + 1 or !std.mem.startsWith(u8, path, root)) return null;
    if (path[root.len] != '/') return null;
    return path[root.len + 1 ..];
}

/// Opens `bytes`, the file at `path` (`rel` in library row `lib`), as a document with a
/// row in the session's table. An open document of the file is returned as is. `journal`
/// is the file's journal sidecar: unsaved edits it holds are offered for recovery (the
/// frame's prompt asks). Null (said) when it does not open.
pub fn openBytes(
    e: *Editor,
    lib: u8,
    path: []const u8,
    rel: []const u8,
    bytes: []const u8,
    journal: ?[]const u8,
) Allocator.Error!?DocHandle {
    assert(path.len > 0);
    assert(rel.len > 0);
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(e.gpa);
    const name = e.project.libs.rows.items(.name)[lib];
    const o = e.project.open(e.gpa, name, rel, bytes, journal, &diags) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.AlreadyOpen => return e.session.docs.handleOf(&e.project, path) orelse {
            try e.sayf("{s}: already open", .{rel});
            return null;
        },
        error.Invalid => {
            const d = diags.items[0];
            const first: doc.Diag = .{
                .code = .fromFormat(d.code),
                .line = d.line,
                .detail = d.detail,
            };
            try unusable(e, lib, rel, try doc.code.explain(a, bytes, first));
            return null;
        },
        else => |c| {
            try unusable(e, lib, rel, doc.Code.fromError(c).meaning());
            return null;
        },
    };
    e.gpa.free(o.diags);
    e.session.dropProblems(e.gpa, lib, rel);
    const sidecar = try files.journalPath(a, e.session.root, path);
    try e.session.docs.add(e.gpa, o.handle, path, sidecar);
    switch (o.recovery) {
        .none => {},
        .offer, .diverged => |n| {
            assert(n > 0);
            const same = e.project.recoverSame(e.gpa, o.handle) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => unreachable, // it was opened with a tail
            };
            if (!same) try e.session.offerRecovery(e.gpa, o.handle, n);
        },
    }
    return o.handle;
}

/// File `rel` of library row `lib` cannot be used: said, and marked in the Explorer.
fn unusable(e: *Editor, lib: u8, rel: []const u8, why: []const u8) Allocator.Error!void {
    try e.session.addProblem(e.gpa, .{ .lib = lib, .rel = rel, .why = why });
    e.flags.ui_stale = true;
    try e.sayf("{s} cannot be opened: {s}", .{ rel, why });
}

/// The library whose folder holds file `path` the most deeply, and the file's name in it (the
/// frame's arena); null when none does.
const InLib = struct { lib: u8, rel: []const u8 };

fn libOf(e: *Editor, path: []const u8) Allocator.Error!?InLib {
    const a = e.frame.allocator();
    var best: ?InLib = null;
    var deep: usize = 0;
    for (e.session.lib_dir.items, 0..) |d, lib| {
        const dir = try platform.paths.normal(a, d orelse continue);
        const rel = try platform.paths.relPath(a, dir, path) orelse continue;
        if (rel.len == 0 or (best != null and dir.len <= deep)) continue;
        best = .{ .lib = @intCast(lib), .rel = rel };
        deep = dir.len;
    }
    return best;
}

/// Opens the project's file `path` (absolute) for `then`; false: no library's folder holds it.
pub fn openHere(e: *Editor, path: []const u8, then: saving.Then) Allocator.Error!bool {
    assert(path[0] == '/');
    if (e.session.docs.handleOf(&e.project, path)) |h| {
        try opened(e, h);
        return true;
    }
    const at = try libOf(e, path) orelse return false;
    try queue(e, path, at.rel, at.lib, then, null);
    return true;
}

/// The document of the project's file `path`, opened at once and in no tab; null when no library
/// holds it, it is not there or does not open.
pub fn openQuiet(e: *Editor, io: std.Io, path: []const u8) Allocator.Error!?DocHandle {
    if (e.session.docs.handleOf(&e.project, path)) |h| return h;
    const at = try libOf(e, path) orelse return null;
    const read = std.Io.Dir.cwd().readFileAlloc(io, path, e.gpa, .limited(READ_MAX));
    const bytes = read catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer e.gpa.free(bytes);
    const journal = try readJournal(e, io, path);
    defer if (journal) |j| e.gpa.free(j);
    return openBytes(e, at.lib, path, at.rel, bytes, journal);
}

/// Shows `h` in a tab in its default view, remembered as recent.
pub fn showOpened(e: *Editor, h: DocHandle) Allocator.Error!void {
    const d = e.project.doc(h) orelse return;
    const view: session_mod.View = if (d.kind == .shprim) .symbol else .schematic;
    try e.session.tabs.openTab(e.gpa, &e.sel, h, view, false);
    try remember(e, h);
    e.g.tool = .idle;
    e.flags.ui_stale = true;
    e.flags.sel_moved = true;
    assert(e.active() != null);
}

/// Puts `h`'s file first in the recent list and queues the list's file. A cell that was never saved
/// has none, and a bundled one is the program's.
pub fn remember(e: *Editor, h: DocHandle) Allocator.Error!void {
    const path = e.session.docs.pathOf(h) orelse return;
    const o = e.project.openRef(h) orelse return;
    if (path[0] != '/' or o.disk.len == 0) return;
    try e.session.recent.push(e.gpa, path);
    try writeRecent(e);
}

/// Takes `path`, which is gone, out of the recent list.
pub fn forget(e: *Editor, path: []const u8) Allocator.Error!void {
    e.session.recent.remove(e.gpa, path);
    try writeRecent(e);
}

fn writeRecent(e: *Editor) Allocator.Error!void {
    const to = e.saves.recent_path orelse return;
    assert(e.session.recent.paths.items.len <= session_mod.recent.RECENT_MAX);
    const text = try e.session.recent.text(e.gpa);
    defer e.gpa.free(text);
    try saving.write(e, to, text);
}

fn queue(
    e: *Editor,
    path: []const u8,
    rel: []const u8,
    lib: u8,
    then: saving.Then,
    sel: ?[2][]const u8,
) !void {
    assert(path.len > 0);
    const p = try e.gpa.dupe(u8, path);
    errdefer e.gpa.free(p);
    const r = try e.gpa.dupe(u8, rel);
    errdefer e.gpa.free(r);
    const pick: ?saving.Select = if (sel) |x|
        .{ .field = x[0], .value = try e.gpa.dupe(u8, x[1]) }
    else
        null;
    errdefer if (pick) |x| e.gpa.free(x.value);
    try e.saves.reads.append(e.gpa, .{
        .path = p,
        .rel = r,
        .lib = lib,
        .then = then,
        .sel = pick,
    });
}

/// `file.open <name>`: the indexed cell `name` (`lib:cell`, a stem or a file name), else
/// the file `name` under the cell root.
pub fn openNamed(e: *Editor, name: []const u8) Allocator.Error!void {
    assert(name.len > 0);
    if (findCell(e, name)) |row| return openCell(e, row, .open, null);
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const path = try std.fs.path.resolveAlloc(arena.allocator(), &.{ e.session.cellRoot(), name });
    if (!try openHere(e, path, .open)) try chores.requestSwitch(e, path, false);
}

/// Opens indexed cell `row` for `then` (what happens once it is a document): at once when it
/// is open or bundled, else when the pump has read its file. `sel` (`field`, `value`) is what
/// `.open` selects in it, or (`.descend`) the instance it descends into. `then` is `.open`
/// (a chooser or Explorer row, a Search pick), `.merge`, `.compare` or `.descend`.
pub fn openCell(
    e: *Editor,
    named: u32,
    then: saving.Then,
    sel: ?[2][]const u8,
) Allocator.Error!void {
    assert(named < e.project.cells.rows.len);
    // The kit's map has no files: its names stand for cells of the kit.
    const row = e.project.techSource(named) orelse named;
    if (e.project.openHandle(row)) |h| return arrived(e, h, then, sel);
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const f = try cellFile(e, arena.allocator(), row);
    const path = f.path orelse return openBundled(e, arena.allocator(), f, then, sel);
    // Two libraries may hold one file: it opens once.
    if (e.session.docs.handleOf(&e.project, path)) |h| return arrived(e, h, then, sel);
    try queue(e, path, f.rel, f.lib, then, sel);
}

/// Where indexed cell `row`'s file lives: its library row, its name in it, and its path
/// (null: a bundled cell, read from the binary). `a`-owned.
const CellFile = struct { lib: u8, rel: []const u8, path: ?[]const u8 };

/// The file of indexed cell `row`.
pub fn cellFile(e: *const Editor, a: Allocator, row: u32) Allocator.Error!CellFile {
    assert(row < e.project.cells.rows.len);
    const lib = e.project.cells.rows.items(.lib)[row];
    var rel: std.Io.Writer.Allocating = .init(a);
    shell.cellRel(&rel.writer, &e.project, row) catch return error.OutOfMemory;
    const dir = e.session.libDir(lib) orelse {
        return .{ .lib = lib, .rel = rel.written(), .path = null };
    };
    const path = try std.fs.path.resolveAlloc(a, &.{ dir, rel.written() });
    return .{ .lib = lib, .rel = rel.written(), .path = path };
}

/// The waves chooser's pick: reads raw file `name` (relative to the project root, or
/// absolute) for the Results pane.
pub fn openWaves(e: *Editor, name: []const u8) Allocator.Error!void {
    assert(name.len > 0);
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const path = try std.fs.path.resolveAlloc(arena.allocator(), &.{ e.session.root, name });
    try queue(e, path, name, 0, .waves, null);
}

/// The index row an Explorer row node (`explorer.row.<r>`) names; null for another node or
/// a row the index no longer has (a click on a list composed before a re-index).
pub fn rowOf(e: *const Editor, node: []const u8) ?u32 {
    assert(node.len < 1 << 16);
    const r = node_id.suffixIndex(node, panes.explorer.ROW) orelse return null;
    return if (r < e.project.cells.rows.len) @intCast(r) else null;
}

/// Opens recent file `i`.
pub fn openRecent(e: *Editor, i: usize) Allocator.Error!void {
    const list = e.session.recent.paths.items;
    if (i >= list.len) return e.say("no recent file");
    const path = list[i];
    if (try openHere(e, path, .{ .recent = @intCast(i) })) return;
    try chores.requestSwitch(e, path, false);
}

fn opened(e: *Editor, h: DocHandle) Allocator.Error!void {
    try showOpened(e, h);
    for (e.session.recovery.items) |o| if (o.doc.eql(h)) {
        const n = o.records;
        return e.sayf("{s}: {d} unsaved edit(s) can be recovered", .{ e.session.docs.name(h), n });
    };
    const why = files.lockedWhy(e, h);
    if (why.len > 0) return e.refusef("{s}. {s}", .{ e.session.docs.name(h), why });
    try e.sayf("opened {s}", .{e.session.docs.name(h)});
}

/// `file.reload`: `h` from its file; refused while it has unsaved edits.
pub fn reload(e: *Editor, h: DocHandle) Allocator.Error!void {
    const path = e.session.docs.pathOf(h) orelse return;
    if (e.project.isDirty(h)) {
        return e.refuse("unsaved changes: save or undo them before reloading");
    }
    try queue(e, path, "", 0, .{ .reload = h }, null);
}

/// `project.reload`: the app re-reads the manifest and the index, then `projectReloaded`.
pub fn projectReload(e: *Editor) Allocator.Error!bool {
    e.saves.project_reload = true;
    try e.say("reloading project");
    return true;
}

/// The app re-read the manifest and the index: the libraries sit in `dirs`. Open documents
/// and their history stay (the command's contract).
pub fn projectReloaded(e: *Editor, dirs: []const ?[]const u8) Allocator.Error!void {
    assert(dirs.len == e.project.libs.rows.len);
    try e.session.setLibDirs(e.gpa, dirs);
    if (!e.saves.reload_quiet) try e.sayf("project reloaded: {d} libraries", .{dirs.len - 1});
    e.saves.reload_quiet = false;
    try librariesChanged(e);
}

/// A library was indexed again: its rows may all have moved. What is kept by row (the symbol cache,
/// an open chooser's rows) is dropped and made again, and the generation moves so the scene and the
/// elaboration are too.
pub fn librariesChanged(e: *Editor) Allocator.Error!void {
    e.syms.clear(e.gpa);
    e.generation +%= 1;
    if (e.dialogs.open == .choose) {
        const filter = try e.gpa.dupe(u8, e.dialogs.open.choose.filter); // the refill frees it
        defer e.gpa.free(filter);
        try dialogs.refill(e, filter);
    }
    if (e.dialogs.open == .row_menu) e.closeDialog(); // it names a row
    e.flags.tree_stale = true;
    e.flags.ui_stale = true;
    assert(e.syms.rows.items.len == 0);
}

/// Reads the queued files with `io` and finishes their commands.
pub fn answer(e: *Editor, io: std.Io) Allocator.Error!void {
    const gpa = e.gpa;
    assert(e.saves.reads.items.len <= 1 << 16);
    if (e.saves.reads.items.len == 0) return;
    const rows = try e.saves.reads.toOwnedSlice(gpa);
    defer {
        for (rows) |r| saving.freeRead(gpa, r);
        gpa.free(rows);
    }
    for (rows) |r| {
        const read = std.Io.Dir.cwd().readFileAlloc(io, r.path, gpa, .limited(READ_MAX));
        if (read) |bytes| {
            defer gpa.free(bytes);
            try finish(e, io, r, bytes);
        } else |err| try failed(e, r, err);
    }
    e.flags.ui_stale = true;
}

fn finish(e: *Editor, io: std.Io, r: saving.Read, bytes: []const u8) Allocator.Error!void {
    const sel: ?[2][]const u8 = if (r.sel) |x| .{ x.field, x.value } else null;
    switch (r.then) {
        .open, .recent => {
            const journal = try readJournal(e, io, r.path);
            defer if (journal) |j| e.gpa.free(j);
            const h = (try openBytes(e, r.lib, r.path, r.rel, bytes, journal)) orelse return;
            try arrived(e, h, r.then, sel);
        },
        .reload => |h| _ = try disk.take(e, h, bytes),
        .waves => try waves.show(e, r.rel, bytes),
        .merge, .compare, .descend => {
            const h = (try openBytes(e, r.lib, r.path, r.rel, bytes, null)) orelse return;
            try arrived(e, h, r.then, sel);
        },
    }
}

/// Cell `h` is a document: what `then` does with it.
fn arrived(e: *Editor, h: DocHandle, then: saving.Then, sel: ?[2][]const u8) Allocator.Error!void {
    switch (then) {
        .open, .recent => {
            try opened(e, h);
            if (sel) |x| try shell.selectNamed(e, h, x[0], x[1]);
        },
        .merge => try choose_pick.merge(e, h),
        .compare => |base| _ = try visual_compare.landed(e, base, h),
        .descend => |how| try descend_cmd.land(e, h, how, if (sel) |x| x[1] else ""),
        .reload, .waves => unreachable, // these read bytes, not a cell
    }
}

/// Cell `f` of a library with no directory, read from the binary's core library: `.open` only
/// of a built-in library, never `.compare` (a comparison reads a file).
fn openBundled(
    e: *Editor,
    a: Allocator,
    f: CellFile,
    then: saving.Then,
    sel: ?[2][]const u8,
) Allocator.Error!void {
    const missing = "{s}: library is not on disk";
    const builtin = e.project.libs.rows.items(.source)[f.lib] == .builtin;
    if (then == .compare or (then == .open and !builtin)) return e.sayf(missing, .{f.rel});
    const stem = if (std.mem.lastIndexOfScalar(u8, f.rel, '.')) |i| f.rel[0..i] else f.rel;
    const bytes = doc.core_lib.coreFile(stem) orelse {
        if (then == .open) return e.sayf("core:{s}: not a bundled cell", .{stem});
        return e.sayf(missing, .{f.rel});
    };
    const path = try std.fs.path.join(a, &.{ "<builtin>/core", f.rel });
    const h = (try openBytes(e, f.lib, path, f.rel, bytes, null)) orelse return;
    try arrived(e, h, then, sel);
}

/// The journal sidecar of `path` (null: none, or unreadable).
fn readJournal(e: *Editor, io: std.Io, path: []const u8) Allocator.Error!?[]u8 {
    assert(path.len > 0);
    const at = try files.journalPath(e.gpa, e.session.root, path);
    defer e.gpa.free(at);
    const read = std.Io.Dir.cwd().readFileAlloc(io, at, e.gpa, .limited(READ_MAX));
    return read catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn failed(e: *Editor, r: saving.Read, err: anyerror) Allocator.Error!void {
    if (r.then == .recent and err == error.FileNotFound) {
        try forget(e, r.path);
        return e.sayf("{s} is not there any more", .{r.path});
    }
    switch (r.then) {
        .open, .recent, .merge, .descend, .compare => if (err == error.FileNotFound) {
            try saving.reindex(e, r.lib); // the list that offered it is old
            try e.sayf("{s}: there is no such file", .{r.rel});
        } else try unusable(e, r.lib, r.rel, platform.osText(err)),
        .reload => {
            const name = std.fs.path.basename(r.path);
            try e.sayf("{s} cannot be reloaded: {s}", .{ name, platform.osText(err) });
        },
        .waves => try e.sayf("{s} cannot be read: {s}", .{ r.rel, platform.osText(err) }),
    }
}

/// The indexed cell `name` names (`lib:cell`, a stem or a file name).
fn findCell(e: *const Editor, name: []const u8) ?u32 {
    assert(name.len > 0);
    const p = &e.project;
    const colon = std.mem.indexOfScalar(u8, name, ':');
    const lib_name = if (colon) |i| name[0..i] else "";
    const rest = if (colon) |i| name[i + 1 ..] else name;
    const cells = p.cells.rows.slice();
    assert(cells.len <= doc.library.CELLS_MAX);
    for (0..cells.len) |r| {
        const lib = p.libs.rows.items(.name)[cells.items(.lib)[r]];
        if (!std.mem.eql(u8, lib, lib_name)) continue;
        const dir = p.strings.get(cells.items(.dir)[r]);
        const stem = p.strings.get(cells.items(.stem)[r]);
        const ext = @tagName(cells.items(.kind)[r]);
        const sep = if (dir.len == 0) "" else "/";
        var base_buf: [1024]u8 = undefined;
        var full_buf: [1040]u8 = undefined;
        const base = std.fmt.bufPrint(&base_buf, "{s}{s}{s}", .{ dir, sep, stem }) catch continue;
        const full = std.fmt.bufPrint(&full_buf, "{s}.{s}", .{ base, ext }) catch continue;
        if (std.mem.eql(u8, base, rest) or std.mem.eql(u8, full, rest)) return @intCast(r);
    }
    return null;
}

test {
    std.testing.refAllDecls(@This());
}
