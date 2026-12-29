//! The screen's project: the one opened at start and the ones a recent file switches to, the
//! saves and reads handed to the platform each frame, the libraries indexed again, the kit
//! folders the Explorer lists, and the state files (`recent`, trusted projects, dock splits).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const editor = @import("../interactor/commands/editor.zig");
const doc = @import("../entity/doc/doc.zig");
const format = @import("../entity/format/format.zig");
const session_mod = @import("../entity/session/session.zig");
const panes = @import("../entity/panes/panes.zig");
const spines = @import("../interactor/spines/spines.zig");
const platform = @import("../interactor/platform/platform.zig");
const gui = @import("../view/gui/gui.zig");
const export_png = @import("../export_png.zig");
const journalPath = @import("../interactor/commands/files.zig").journalPath;

const answers = @import("answers.zig");
const Screen = @import("../app.zig").Screen;

/// The cell the editor opens when started with no file.
pub const UNTITLED = "untitled.shcomp";

/// The dock layout file in the state directory.
const LAYOUT = panes.docks.FILE;

/// What `Screen.create` opens: the project, its top document and the directory per library
/// row (`project.libs.rows`), as the CLI's loader resolves them.
const Opening = struct {
    project: doc.project.Project,
    top: doc.open.DocHandle,
    dirs: []const ?[]const u8,
    /// The path the untitled cell will be saved to; "" when a file was opened.
    file: []const u8 = "",
    recovery: doc.open.Recovery = .none,
};

/// The project at `home` with `path` open, else an untitled cell: loaded through the spines
/// (manifest libraries, installed kits, the built-in `core`), so every library is indexed.
pub fn openProject(
    ctx: *const platform.Context,
    a: Allocator,
    cwd: []const u8,
    home: []const u8,
    path: ?[]const u8,
) !Opening {
    assert(home.len > 0);
    var c: spines.Ctx = .{ .io = ctx.io, .gpa = ctx.gpa, .a = a };
    if (path) |p| {
        const file = try std.fs.path.resolveAlloc(a, &.{ cwd, p });
        c.journal = switch (try platform.fs.read(ctx.io, a, try journalPath(a, home, file))) {
            .ok => |bytes| bytes,
            .err => null,
        };
    }
    if (path) |p| switch (try spines.open.openIn(c, cwd, home, p, seed(ctx))) {
        .ok => |o| return .{
            .project = o.project,
            .top = o.top,
            .dirs = o.lib_dir,
            .recovery = o.recovery,
        },
        .io, .design => |msg| {
            const named = std.mem.startsWith(u8, msg, p);
            std.log.err("{s}{s}{s}", .{ if (named) "" else p, if (named) "" else ": ", msg });
            return error.OpenFailed;
        },
    };
    const manifest = try spines.project_file.find(ctx.io, a, home);
    // Started from a desktop icon the folder is the person's home: not a library to walk, nor is
    // one above it, nor any folder while nothing says where home is.
    const user = ctx.environ.get("HOME") orelse home;
    const wide = std.mem.startsWith(u8, user, std.mem.trimEnd(u8, home, "/"));
    if (wide and manifest == null) {
        var p = try spines.load.bare(c, seed(ctx));
        errdefer p.deinit(ctx.gpa);
        const top, const file = try untitled(ctx, a, &p, home);
        const dirs = try a.dupe(?[]const u8, &.{ home, null });
        return .{ .project = p, .top = top, .dirs = dirs, .file = file };
    }
    var l = switch (try spines.load.load(c, home, seed(ctx), null)) {
        .ok => |x| x,
        .err => |msg| {
            std.log.err("{s}: {s}", .{ home, msg });
            return error.OpenFailed;
        },
    };
    errdefer l.project.deinit(ctx.gpa);
    // Open before the copy: a literal's fields evaluate in order, so `.project = l.project`
    // first would copy the project without the untitled document.
    const top, const file = try untitled(ctx, a, &l.project, l.lib_dir[0] orelse home);
    return .{ .project = l.project, .top = top, .dirs = l.lib_dir, .file = file };
}

/// Makes one empty schematic in `p`'s project library, whose directory is `dir`, under a name no
/// file there has: nothing holds it before it is saved.
fn untitled(
    ctx: *const platform.Context,
    a: Allocator,
    p: *doc.project.Project,
    dir: []const u8,
) !struct { doc.open.DocHandle, []const u8 } {
    var n: u32 = 0;
    const path = while (n < 1 << 16) : (n += 1) {
        const next = "untitled{d}.shcomp";
        const name = if (n == 0) UNTITLED else try std.fmt.allocPrint(a, next, .{n});
        const path = try std.fs.path.join(a, &.{ dir, name });
        if (!platform.fs.exists(ctx.io, path)) break path;
    } else return error.OpenFailed;
    const lib = p.libs.rows.items(.name)[0];
    const h = try p.create(ctx.gpa, lib, std.fs.path.basename(path), .shcomp);
    assert(p.doc(h) != null);
    return .{ h, path };
}

/// Adds `h` as the document at `path` (its journal under the project's `.schemify`) and opens a
/// tab on it: a primitive opens in its symbol. `recovery`: what its journal holds to offer.
pub fn openTab(
    s: *Screen,
    h: doc.open.DocHandle,
    path: []const u8,
    recovery: doc.open.Recovery,
) !void {
    const journal = try journalPath(s.arena.allocator(), s.ed.session.root, path);
    try s.ed.session.docs.add(s.gpa, h, path, journal);
    switch (recovery) {
        .none => {},
        .offer, .diverged => |n| try s.ed.session.offerRecovery(s.gpa, h, n),
    }
    // A primitive has no schematic: it opens in its symbol (`opening.showOpened`).
    const kind = if (s.ed.project.doc(h)) |d| d.kind else .shcomp;
    const shown: session_mod.View = if (kind == .shprim) .symbol else .schematic;
    try s.ed.session.tabs.openTab(s.gpa, &s.ed.sel, h, shown, false);
}

fn seed(ctx: *const platform.Context) u64 {
    return platform.env.seed(ctx.io);
}

/// Hands the editor's saves and reads to the platform (`editor.saving.pump`); a
/// `project.reload` is the spines' (the manifest and the index live there).
pub fn pump(s: *Screen) !void {
    const e = &s.ed;
    try editor.saving.pump(e, s.writer.io, &s.writer);
    try export_png.pump(e, s.writer.io, s.cm.scene.labels);
    try answers.give(s);
    if (e.saves.project_reload) try reloadProject(s);
    if (e.saves.reindex.items.len > 0) try reindexLibs(s);
    if (e.saves.pending.switch_to != null) try switchProject(s);
    if (e.flags.tree_stale) try findKits(s);
}

/// The project's kit folders (a folder of its cells, or one around it, holding a
/// `tech.map`), which the Explorer lists under PDK. One `stat` per folder.
fn findKits(s: *Screen) !void {
    const e = &s.ed;
    e.flags.tree_stale = false;
    const root = e.session.libDir(0) orelse return;
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var kits: std.ArrayList([]const u8) = .empty;
    const cells = e.project.cells.rows.slice();
    for (cells.items(.lib), cells.items(.dir)) |lib, sym| {
        if (lib != 0) continue;
        const dir = e.project.strings.get(sym);
        if (dir.len == 0 or (try seen.getOrPut(a, dir)).found_existing) continue;
        var end: usize = 0;
        while (end < dir.len) { // each folder from the root down: the outermost kit wins
            end = std.mem.indexOfScalarPos(u8, dir, end + 1, '/') orelse dir.len;
            const known = for (kits.items) |k| {
                if (std.mem.eql(u8, k, dir[0..end])) break true;
            } else false;
            if (known) break;
            const map = try std.fs.path.join(a, &.{ root, dir[0..end], "tech.map" });
            if (!platform.fs.exists(s.writer.io, map)) continue;
            try kits.append(a, dir[0..end]);
            break;
        }
    }
    if (try e.explorer.setKits(s.gpa, kits.items)) e.flags.ui_stale = true;
}

/// A recent file of another project (`saves.pending.switch_to`): once no save is in flight and
/// nothing would be lost, that project's manifest, libraries and documents replace this one's,
/// opened as `Screen.create` does. The window, docks, keymap, recent list, chat, store and plugin
/// host stay. A file that does not open leaves the project as it is.
fn switchProject(s: *Screen) !void {
    const e = &s.ed;
    const pend = &e.saves.pending;
    if (e.saves.jobs.items.len + e.saves.plain.items.len + e.saves.reads.items.len > 0) return;
    if (try editor.chores.blocks(e, s.writer.io)) return;
    const ctx = s.ctx.?;
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const file = try a.dupe(u8, pend.switch_to.?);
    s.gpa.free(pend.switch_to.?);
    pend.switch_to = null;
    if (!platform.fs.exists(ctx.io, file)) {
        e.session.recent.remove(s.gpa, file);
        return e.sayf("{s}: no longer exists", .{file});
    }
    const cwd = try std.process.currentPathAlloc(ctx.io, a);
    const root = try spines.load.projectRoot(ctx, a, cwd, file);
    const home = try platform.paths.absolute(a, cwd, root);
    var o = openProject(ctx, a, cwd, home, file) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return e.sayf("{s}: cannot open its project at {s}", .{ file, home }),
    };
    const session = session_mod.Session.init(s.gpa, home, o.dirs) catch |err| {
        o.project.deinit(s.gpa);
        return err;
    };
    if (s.chat) |c| try c.dropStaged(); // what waits is this project's
    editor.chores.replaceProject(e, o.project, session);
    try openTab(s, o.top, file, o.recovery);
    try editor.opening.remember(e, o.top);
    editor.sim_choice.follow(e); // another project, another kit
    try e.sayf("project {s}", .{home});
    assert(e.active() != null);
}

/// A saved cell the index lacked: each library queued in `saves.reindex` is indexed again, so the
/// Explorer and the choosers list the file.
fn reindexLibs(s: *Screen) !void {
    const e = &s.ed;
    assert(e.saves.reindex.items.len > 0);
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const c: spines.Ctx = .{ .io = s.writer.io, .gpa = s.gpa, .a = a };
    const dirs = e.session.lib_dir.items;
    assert(dirs.len > 0);
    for (e.saves.reindex.items) |row| {
        const dir = e.session.libDir(row) orelse continue;
        const own = try platform.paths.normal(a, dir);
        var skip: std.ArrayList([]const u8) = try .initCapacity(a, dirs.len);
        for (dirs[1..]) |d| if (d) |x| {
            const n = try platform.paths.normal(a, x);
            if (!std.mem.eql(u8, n, own)) skip.appendAssumeCapacity(n);
        };
        switch (try spines.load.index(c, &e.project, row, dir, skip.items, null)) {
            .ok => {},
            .err => |msg| try e.say(msg),
        }
    }
    e.saves.reindex.clearRetainingCapacity();
    try editor.opening.librariesChanged(e);
}

/// `project.reload`: the manifest and lockfile of the session's project root are read
/// again and every library is indexed again; the open documents stay.
fn reloadProject(s: *Screen) !void {
    const e = &s.ed;
    assert(e.saves.project_reload);
    e.saves.project_reload = false;
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const c: spines.Ctx = .{ .io = s.writer.io, .gpa = s.gpa, .a = a };
    switch (try spines.load.reload(c, &e.project, e.session.root)) {
        .ok => |d| {
            try editor.opening.projectReloaded(e, d.lib_dir);
            editor.sim_choice.follow(e); // the kit may be another one
        },
        .err => |msg| try e.say(msg),
    }
}

/// The recent-files list from `<state dir>/recent` (where it persists from now on), the
/// first document in front of it.
pub fn loadRecent(
    s: *Screen,
    ctx: *const platform.Context,
    a: Allocator,
    top: doc.open.DocHandle,
) !void {
    const e = &s.ed;
    if (try platform.env.stateDir(ctx, a)) |dir| {
        const file = try std.fs.path.join(a, &.{ dir, session_mod.recent.FILE });
        e.saves.recent_path = try s.gpa.dupe(u8, file);
        switch (try platform.fs.read(ctx.io, a, file)) {
            .ok => |bytes| try e.session.recent.load(s.gpa, a, bytes),
            .err => {}, // no list yet
        }
        // The projects the user trusted.
        const tfile = try std.fs.path.join(a, &.{ dir, editor.trust_cmd.TRUSTED_FILE });
        const trusted: ?[]const u8 = switch (try platform.fs.read(ctx.io, a, tfile)) {
            .ok => |bytes| bytes,
            .err => null,
        };
        try e.trust.attach(s.gpa, dir, trusted);
        switch (try platform.fs.read(ctx.io, a, try std.fs.path.join(a, &.{ dir, LAYOUT }))) {
            .ok => |bytes| try loadSplits(s, try panes.layout_file.splits(a, bytes)),
            .err => {}, // no divider was ever dragged
        }
    }
    try editor.opening.remember(e, top);
}

/// Puts the dividers back where the person left them (`layout.records`), before the docks
/// take their panes' own sizes.
fn loadSplits(s: *Screen, saved: []const panes.docks.Split) !void {
    // The scroll panes' offsets share the chrome's table: most of it stays theirs.
    for (saved[0..@min(saved.len, gui.ui.KEPT_MAX / 4)]) |x| {
        assert(x.px >= 0);
        s.chrome.keep(try s.strings.intern(s.gpa, x.id), x.px);
    }
}

/// Queues `layout.records` with the divider the person just moved (`Chrome.sized`). Only
/// what was dragged is saved: a pane's own size is never frozen.
pub fn saveSplit(s: *Screen) !void {
    const id = s.chrome.sized;
    assert(id != .none);
    s.chrome.sized = .none;
    const e = &s.ed;
    const dir = std.fs.path.dirname(e.saves.recent_path orelse return) orelse return;
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const file = try std.fs.path.join(a, &.{ dir, LAYOUT });
    const old: []const u8 = switch (try platform.fs.read(s.writer.io, a, file)) {
        .ok => |bytes| bytes,
        .err => "", // the first divider dragged
    };
    const dock = std.mem.startsWith(u8, s.strings.get(id), "dock.");
    // A dock's px, at the interface's normal size; the others' share of their room.
    const kept = s.chrome.kept(id, 0);
    const px = if (dock) @round(kept / s.docks_size) else kept;
    try e.saves.plain.ensureUnusedCapacity(s.gpa, 1);
    const path = try s.gpa.dupe(u8, file);
    errdefer s.gpa.free(path);
    const bytes = try panes.layout_file.withSplit(s.gpa, a, old, s.strings.get(id), px);
    e.saves.plain.appendAssumeCapacity(.{ .path = path, .bytes = bytes, .append = false });
}
