//! The screen's project: the one opened at start and the ones a file or folder switches to, the
//! saves and reads handed to the platform each frame, the libraries indexed again and the kit
//! folders the Explorer lists. What a window keeps for the next one is `window_state.zig`'s.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const editor = @import("../interactor/commands/editor.zig");
const doc = @import("../entity/doc/doc.zig");
const session_mod = @import("../entity/session/session.zig");
const spines = @import("../interactor/spines/spines.zig");
const platform = @import("../interactor/platform/platform.zig");
const export_png = @import("../export_png.zig");
const journalPath = @import("../interactor/commands/files.zig").journalPath;

const answers = @import("answers.zig");
const window_state = @import("window_state.zig");
const Screen = @import("../app.zig").Screen;

/// The cell the editor opens when started with no file.
pub const UNTITLED = "untitled.shcomp";

/// What a window opens a project with: its tables, the directory per library row
/// (`project.libs.rows`), as the CLI's loader resolves them, and what in it cannot be used.
const Opening = struct {
    project: doc.project.Project,
    dirs: []const ?[]const u8,
    problems: []const doc.index.Problem = &.{},
    /// Why its project file does not read ("": it does): the project is open without it.
    broken: []const u8 = "",
    /// The folder is the person's home, or above it: nobody looks through it.
    wide: bool = false,
};

/// The project at `home`, loaded through the spines (manifest libraries, installed kits, the
/// built-in `core`), so every library is indexed. `file`: it is opened for one of its files.
/// Nothing in the folder keeps a window from opening: what is wrong is in the `Opening`.
pub fn openProject(
    ctx: *const platform.Context,
    a: Allocator,
    home: []const u8,
    file: bool,
) !Opening {
    assert(home.len > 0);
    var broken: []const u8 = "";
    const c: spines.Ctx = .{ .io = ctx.io, .gpa = ctx.gpa, .a = a, .broken = &broken };
    // Started from a desktop icon the folder is the person's home: not a library to walk, nor is
    // one above it, nor any folder while nothing says where home is.
    const user = ctx.environ.get("HOME") orelse home;
    const wide = std.mem.startsWith(u8, user, std.mem.trimEnd(u8, home, "/"));
    if (wide and !file and try spines.project_file.find(ctx.io, a, home) == null) {
        const dirs = try a.dupe(?[]const u8, &.{ home, null });
        return .{ .project = try spines.load.bare(c, seed(ctx)), .dirs = dirs, .wide = true };
    }
    return switch (try spines.load.load(c, home, seed(ctx), null)) {
        .ok => |l| .{
            .project = l.project,
            .dirs = l.lib_dir,
            .problems = l.problems,
            .broken = broken,
        },
        .err => |msg| {
            std.log.err("{s}: {s}", .{ home, msg });
            return error.OpenFailed;
        },
    };
}

/// Fills the window of a project just opened: the tabs it had, then the file `given` in front
/// (null: the tab that was), an empty cell when that leaves none; and says what is wrong in the
/// project. Drawings of xschem are offered to be imported.
pub fn fill(s: *Screen, o: *const Opening, given: ?[]const u8) !void {
    const e = &s.ed;
    const io = s.ctx.?.io;
    for (o.problems) |x| try e.session.addProblem(s.gpa, x);
    if (!o.wide) try editor.disk.watch(e, io);
    try window_state.openTabs(s, io);
    const drawing = if (given) |f| if (editor.import_cmd.isDrawing(f)) f else null else null;
    const file = if (drawing == null) given else null;
    if (file) |f| {
        if (!try editor.opening.openHere(e, f, .open)) {
            const why = "{s} is in no folder of the project at {s}";
            try e.sayf(why, .{ std.fs.path.basename(f), e.session.root });
        }
        try editor.opening.answer(e, io);
    }
    const shown = if (file) |f| e.session.docs.handleOf(&e.project, f) != null else true;
    if (shown) try sayProblems(e); // else it says why it does not show
    if (e.session.tabs.tabs.items.len == 0) try untitled(s, io);
    if (o.broken.len > 0) try editor.asks.brokenProject(e, o.broken);
    if (drawing) |f| {
        try editor.import_cmd.ask(e, std.fs.path.dirname(f).?);
    } else if (!o.wide and !e.dialogs.modal()) _ = try editor.import_cmd.offer(e);
    assert(e.active() != null);
}

/// Says what in the project cannot be used, which the Explorer marks.
fn sayProblems(e: *editor.Editor) !void {
    const all = e.session.problems.items;
    if (all.len == 0) return;
    const x = all[0];
    const name = if (x.rel.len > 0) x.rel else e.project.libs.rows.items(.name)[x.lib];
    const kind = if (x.rel.len > 0) "" else "library ";
    if (all.len == 1) return e.sayf("{s}{s}: {s}", .{ kind, name, x.why });
    const more = "{s}{s}: {s} (and {d} more: the Explorer marks them)";
    try e.sayf(more, .{ kind, name, x.why, all.len - 1 });
}

/// Opens an empty schematic in the project library under a name no file there has: nothing holds
/// it before it is saved.
fn untitled(s: *Screen, io: std.Io) !void {
    const e = &s.ed;
    const a = s.arena.allocator();
    var n: u32 = 0;
    const path = while (n < 1 << 16) : (n += 1) {
        const next = "untitled{d}.shcomp";
        const name = if (n == 0) UNTITLED else try std.fmt.allocPrint(a, next, .{n});
        const path = try std.fs.path.join(a, &.{ e.session.cellRoot(), name });
        if (!platform.fs.exists(io, path)) break path;
    } else return error.OpenFailed;
    const lib = e.project.libs.rows.items(.name)[0];
    const h = try e.project.create(s.gpa, lib, std.fs.path.basename(path), .shcomp);
    try e.session.docs.add(s.gpa, h, path, try journalPath(a, e.session.root, path));
    try e.session.tabs.openTab(s.gpa, &e.sel, h, .schematic, false);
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
    if (e.flags.ui_stale) try window_state.keep(s);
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

/// A file or folder of another project (`saves.pending.switch_to`): once no save is in flight and
/// the person agrees (`asks.beforeSwitch`), that project's manifest, libraries and documents
/// replace this one's, opened as `Screen.create` does. The window, docks, keymap, recent list,
/// chat, store and plugin host stay. What is not there leaves the project as it is.
fn switchProject(s: *Screen) !void {
    const e = &s.ed;
    const pend = &e.saves.pending;
    if (e.dialogs.modal()) return; // a cell's name is asked first
    if (e.saves.jobs.items.len + e.saves.plain.items.len + e.saves.reads.items.len > 0) return;
    const ctx = s.ctx.?;
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try a.dupe(u8, pend.switch_to.?.path);
    const said = try a.dupe(u8, pend.switch_to.?.say);
    if (!platform.fs.exists(ctx.io, path)) {
        pend.dropSwitch(s.gpa);
        try editor.opening.forget(e, path);
        return e.sayf("{s} is not there any more", .{path});
    }
    const dir = platform.fs.isDir(ctx.io, path);
    const cwd = try std.process.currentPathAlloc(ctx.io, a);
    const probe = if (dir) try std.fs.path.join(a, &.{ path, UNTITLED }) else path;
    const root = try spines.load.projectRoot(ctx, a, cwd, probe);
    const home = try platform.paths.absolute(a, cwd, root);
    if (std.mem.eql(u8, home, e.session.root)) {
        pend.dropSwitch(s.gpa);
        if (dir) return e.sayf("{s} is the project you are in", .{std.fs.path.basename(home)});
        return e.sayf("{s} is in no folder of this project", .{std.fs.path.basename(path)});
    }
    if (!try editor.asks.beforeSwitch(e, home)) return;
    pend.dropSwitch(s.gpa);
    var o = openProject(ctx, a, home, !dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return e.sayf("{s}: cannot open its project at {s}", .{ path, home }),
    };
    const session = session_mod.Session.init(s.gpa, home, o.dirs) catch |err| {
        o.project.deinit(s.gpa);
        return err;
    };
    if (s.chat) |c| try c.dropStaged(); // what waits is this project's
    editor.chores.replaceProject(e, o.project, session);
    try e.sayf("project {s}", .{std.fs.path.basename(home)});
    try fill(s, &o, if (dir) null else path);
    if (said.len > 0) try e.say(said);
    editor.sim_choice.follow(e); // another project, another kit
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
    for (e.saves.reindex.items) |row| {
        const dir = e.session.libDir(row) orelse continue;
        const own = try platform.paths.normal(a, dir);
        const skip = try editor.disk.nested(a, e, own);
        var bad: std.ArrayList(doc.index.Problem) = .empty;
        switch (try spines.load.index(c, &e.project, row, dir, skip, null, &bad)) {
            .ok => {},
            .err => |msg| try e.say(msg),
        }
        e.session.dropProblems(s.gpa, row, "");
        for (bad.items) |x| try e.session.addProblem(s.gpa, x);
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
            try editor.disk.watch(e, s.writer.io);
            e.session.dropProblems(s.gpa, null, "");
            for (d.problems) |x| try e.session.addProblem(s.gpa, x);
            try sayProblems(e);
            editor.sim_choice.follow(e); // the kit may be another one
        },
        .err => |msg| {
            const name = std.mem.sliceTo(msg, ':');
            if (!spines.project_file.isName(name)) return e.say(msg);
            try editor.asks.brokenProject(e, msg);
        },
    }
}
