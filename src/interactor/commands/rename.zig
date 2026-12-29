//! Rename, move and duplicate a cell file of the project (`file.rename`, the Explorer's menu): the
//! person types its new path, and the cells that place it are written with the reference they need
//! there, as is the cell itself for what it places. Nothing is written unless every reference can
//! be; a cell of it with unsaved changes is refused, which would lose the new reference.
//!
//! The command queues a `Want` row; the pump (`chores.answer`) does it with `io`. An open cell
//! stays open, with its history and its unsaved changes. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const platform = @import("../platform/platform.zig");
const ed = @import("editor.zig");
const disk = @import("disk.zig");
const files = @import("files.zig");
const opening = @import("opening.zig");
const Editor = ed.Editor;
const DocHandle = doc.open.DocHandle;
const under = @import("../../entity/panes/panes.zig").explorer.under;
const path_of = std.fs.path;

/// A file to rename or to copy (absolute paths, `gpa`-owned).
pub const Want = struct {
    from: []u8,
    to: []u8,
    copy: bool,

    pub fn deinit(w: Want, gpa: Allocator) void {
        gpa.free(w.from);
        gpa.free(w.to);
    }
};

/// Whether the file of index row `row` is one of the project's own to change: not a built-in part,
/// nor a kit's or an installed package's.
pub fn own(e: *const Editor, row: u32) bool {
    const c = e.project.cells.rows.get(row);
    const at = e.session.libDir(c.lib) orelse return false;
    if (!under(at, e.session.root) or std.mem.indexOf(u8, at, "/.schemify/") != null) return false;
    return c.lib != 0 or e.explorer.kitOf(e.project.strings.get(c.dir)) == null;
}

/// Asks for the new path of the file at `path`, or with `copy` for its copy's.
pub fn ask(e: *Editor, path: []const u8, copy: bool) Allocator.Error!void {
    const s = e.dialogs.strings();
    const rel = files.relToRoot(e.session.root, path);
    const name = path_of.basename(rel);
    const title = try std.fmt.allocPrint(s, "{s} {s}: a name, or a path of the project", .{
        if (copy) "Duplicate" else "Rename or move", name,
    });
    const purpose: @import("../../router/dialog.zig").TextFor = .{ .path = .{
        .from = try s.dupe(u8, path),
        .copy = copy,
    } };
    const ext = path_of.extension(rel);
    const typed = if (copy)
        try std.fmt.allocPrint(s, "{s}_copy{s}", .{ rel[0 .. rel.len - ext.len], ext })
    else
        try s.dupe(u8, rel);
    e.openText(purpose, title);
    e.dialogs.open.text.typed = typed;
}

/// `file.rename` of the active cell: to `typed`, or asked for.
pub fn active(e: *Editor, typed: []const u8) Allocator.Error!void {
    const h, _ = e.active() orelse return;
    const path = e.session.docs.pathOf(h) orelse return;
    if (std.mem.startsWith(u8, path, "<")) return e.say("a built-in part keeps its name");
    if (e.project.openRef(h).?.disk.len == 0) return e.say("it has no file yet: save it first");
    if (typed.len > 0) return want(e, path, typed, false);
    try ask(e, try e.frame.allocator().dupe(u8, path), false);
}

/// Queues the rename (or copy) of the file at `from` to what the person typed: a bare name stays in
/// its folder, a path is the project's; the extension may be left out.
pub fn want(e: *Editor, from: []const u8, typed: []const u8, copy: bool) Allocator.Error!void {
    const a = e.frame.allocator();
    const ext = path_of.extension(from);
    var name = std.mem.trim(u8, typed, " \t\r\n");
    if (name.len == 0) return;
    if (!std.mem.eql(u8, path_of.extension(name), ext)) {
        const have = path_of.extension(name);
        const cell = for ([_][]const u8{ ".shcomp", ".shprim", ".shbench" }) |x| {
            if (std.mem.eql(u8, have, x)) break true;
        } else false;
        if (cell) return e.sayf("{s} stays a {s} file", .{ path_of.basename(from), ext });
        name = try std.fmt.allocPrint(a, "{s}{s}", .{ name, ext });
    }
    const bare = std.mem.indexOfScalar(u8, name, '/') == null;
    const base = if (bare) path_of.dirname(from).? else e.session.root;
    const to = try path_of.resolveAlloc(a, &.{ base, name });
    if (std.mem.eql(u8, to, from)) return;
    if (std.mem.indexOfScalar(u8, path_of.basename(to), ':') != null)
        return e.say("a cell's name has no ':', which stands after a library's");
    if (opening.relToCells(e, to) == null)
        return e.sayf("{s} is not in the project's folder", .{name});
    try e.saves.pending.renames.ensureUnusedCapacity(e.gpa, 1);
    const old = try e.gpa.dupe(u8, from);
    errdefer e.gpa.free(old);
    const new = try e.gpa.dupe(u8, to);
    e.saves.pending.renames.appendAssumeCapacity(.{ .from = old, .to = new, .copy = copy });
}

/// A cell file that gets other references: its path afterwards and its text.
const Changed = struct { path: []const u8, text: []const u8, h: ?DocHandle };

/// Does one row.
pub fn answer(e: *Editor, io: std.Io, a: Allocator, w: Want) Allocator.Error!void {
    const to_name = path_of.basename(w.to);
    if (platform.fs.exists(io, w.to) or try taken(e, a, w)) return e.sayf(
        "{s}: a cell of that name is already there",
        .{to_name},
    );
    if (w.copy) return copied(e, io, a, w);
    var out: std.ArrayList(Changed) = .empty;
    if (try plan(e, io, a, w, &out)) |why| return e.say(why);
    if (path_of.dirname(w.to)) |dir| std.Io.Dir.cwd().createDirPath(io, dir) catch |err|
        return e.sayf("{s}: {t}", .{ dir, err });
    std.Io.Dir.renameAbsolute(w.from, w.to, io) catch |err|
        return e.sayf("{s} not renamed: {t}", .{ path_of.basename(w.from), err });
    try follow(e, io, a, w);
    for (out.items) |c| {
        if (try platform.fs.writeAtomic(io, a, c.path, c.text)) |why| {
            try e.sayf("renamed, but {s} still has the old reference: {s}", .{
                path_of.basename(c.path), why,
            });
            return;
        }
        if (c.h) |h| _ = try disk.take(e, h, c.text);
    }
    const others = out.items.len - @intFromBool(for (out.items) |c| {
        if (std.mem.eql(u8, c.path, w.to)) break true;
    } else false);
    const tail = if (others == 0) "" else if (others == 1)
        "; the cell that places it follows"
    else
        try std.fmt.allocPrint(a, "; the {d} cells that place it follow", .{others});
    const rel = files.relToRoot(e.session.root, w.to);
    try e.sayf("{s} is now {s}{s}", .{ path_of.basename(w.from), rel, tail });
}

/// Whether a cell of the same name, of any kind, is in the folder: a reference could not tell them
/// apart.
fn taken(e: *const Editor, a: Allocator, w: Want) Allocator.Error!bool {
    const rows = e.project.cells.rows;
    const stem = path_of.stem(w.to);
    for (0..rows.len) |r| {
        if (!std.mem.eql(u8, e.project.strings.get(rows.items(.stem)[r]), stem)) continue;
        const path = (try opening.cellFile(e, a, @intCast(r))).path orelse continue;
        if (std.mem.eql(u8, path, w.from)) continue;
        if (std.mem.eql(u8, path_of.dirname(path).?, path_of.dirname(w.to).?)) return true;
    }
    return false;
}

fn copied(e: *Editor, io: std.Io, a: Allocator, w: Want) Allocator.Error!void {
    const bytes = switch (try platform.fs.read(io, a, w.from)) {
        .ok => |b| b,
        .err => |why| return e.say(why),
    };
    if (try platform.fs.writeAtomic(io, a, w.to, bytes)) |why| return e.say(why);
    try reindex(e, a, w);
    const lib, const rel = try home(e, a, w.to);
    const h = try opening.openBytes(e, lib, w.to, rel, bytes, null) orelse return;
    try opening.showOpened(e, h);
    const name = files.relToRoot(e.session.root, w.to);
    try e.sayf("{s} is a copy of {s}", .{ name, path_of.basename(w.from) });
}

/// A library row, and a file's place in it.
const Home = struct { u8, []const u8 };

/// The library that holds the file at `path`, and its place in it: the innermost, whose files the
/// ones around it leave out.
fn home(e: *const Editor, a: Allocator, path: []const u8) Allocator.Error!Home {
    var best: Home = .{ 0, opening.relToCells(e, path).? };
    for (e.session.lib_dir.items, 0..) |d, l| {
        const dir = try path_of.resolveAlloc(a, &.{d orelse continue});
        if (!under(path, dir) or path.len - dir.len > best[1].len) continue;
        best = .{ @intCast(l), path[dir.len + 1 ..] };
    }
    return best;
}

/// The cells whose references change, their new text in `out`; why it cannot be done, or null.
fn plan(
    e: *Editor,
    io: std.Io,
    a: Allocator,
    w: Want,
    out: *std.ArrayList(Changed),
) Allocator.Error!?[]const u8 {
    const p = &e.project;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (e.session.docs.handle.items) |h| { // a new cell has no file, and may place it
        const d = p.doc(h) orelse continue;
        const o = p.openRef(h).?;
        if (o.disk.len > 0) continue;
        for (d.instances.items(.cell)) |c| if (try names(e, a, o.lib, o.dir, d.strings.get(c), w)) {
            const f = "{s} places it and was never saved: save it first";
            return try std.fmt.allocPrint(a, f, .{e.session.docs.name(h)});
        };
    }
    for (0..p.cells.rows.len) |r| {
        const cell = p.cells.rows.get(r);
        if (cell.kind == .shprim) continue; // it has no schematic
        const path = (try opening.cellFile(e, a, @intCast(r))).path orelse continue;
        if (!std.mem.startsWith(u8, path, e.session.root)) continue;
        if ((try seen.getOrPut(a, path)).found_existing) continue;
        const bytes = switch (try platform.fs.read(io, a, path)) {
            .ok => |b| b,
            .err => continue,
        };
        var why: std.ArrayList(u8) = .empty;
        var d = doc.load.fromText(a, bytes, p.origins.take(), &why) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => continue, // it does not open either
        };
        const moved = std.mem.eql(u8, path, w.from);
        const there = if (moved) w.to else path;
        const n = switch (try corrected(e, a, &d, .{ cell.lib, cell.dir }, there, w)) {
            .count => |n| n,
            .lost => |file| return try std.fmt.allocPrint(
                a,
                "{s} places {s} and would lose it: first name {s} a library in schemify.lua",
                .{ path_of.basename(path), path_of.stem(file), folder(e, file) },
            ),
        };
        if (n == 0) continue;
        const h = e.session.docs.handleOf(p, path);
        if (h) |x| if (p.isDirty(x)) return try std.fmt.allocPrint(
            a,
            "{s} has unsaved changes and a reference to correct: save it first",
            .{path_of.basename(path)},
        );
        try out.append(a, .{ .path = there, .text = try d.canonical(a), .h = h });
    }
    return null;
}

/// Whether reference `ref`, written in folder `dir` of library `lib`, names the file of `w`.
fn names(e: *Editor, a: Allocator, lib: u8, dir: doc.Sym, ref: []const u8, w: Want) !bool {
    const at = e.project.resolveAt(lib, dir, ref) catch return false;
    const path = (try opening.cellFile(e, a, at)).path orelse return false;
    return std.mem.eql(u8, path, w.from);
}

/// Writes into `d` (in `a`), a cell of `from` (library, folder) whose file will be `there`, the
/// references that name another file or are read from another folder now. How many, or the file
/// that no reference reaches from there.
fn corrected(
    e: *Editor,
    a: Allocator,
    d: *doc.Document,
    from: struct { u8, doc.Sym },
    there: []const u8,
    w: Want,
) Allocator.Error!union(enum) { count: usize, lost: []const u8 } {
    var refs: std.ArrayList(*doc.Sym) = .empty;
    for (d.instances.items(.cell)) |*c| try refs.append(a, c);
    for (d.configs.items(.attrs)) |span| for (span.start..span.end()) |i| {
        const v = d.pool.attr_vals.items[i];
        const cell = std.mem.eql(u8, d.strings.get(d.pool.attr_key.items[i]), "cell");
        if (cell and v.len > 0) try refs.append(a, &d.pool.vals.items[v.start]);
    };
    var n: usize = 0;
    const same = std.mem.eql(u8, there, w.from) or
        std.mem.eql(u8, path_of.dirname(there).?, path_of.dirname(w.from).?);
    const itself = std.mem.eql(u8, there, w.to);
    for (refs.items) |c| {
        const ref = d.strings.get(c.*);
        const at = e.project.resolveAt(from[0], from[1], ref) catch continue; // broken before
        const path = (try opening.cellFile(e, a, at)).path orelse continue;
        const target = std.mem.eql(u8, path, w.from);
        // A cell that moves to another folder has other neighbours.
        const stays = !target and (!itself or same or !std.mem.startsWith(u8, ref, "./"));
        if (stays) continue;
        const file = if (target) w.to else path;
        const new = try refTo(e, a, there, file, ref) orelse return .{ .lost = file };
        if (std.mem.eql(u8, new, ref)) continue;
        c.* = try d.strings.intern(a, new);
        n += 1;
    }
    return .{ .count = n };
}

/// The folder of cell file `path`, as a person names it.
fn folder(e: *const Editor, path: []const u8) []const u8 {
    const dir = path_of.dirname(path).?;
    if (std.mem.eql(u8, dir, e.session.root)) return "the project's folder";
    return files.relToRoot(e.session.root, dir);
}

/// The reference by which the cell file `from` places the cell file `to`: by the library `old`
/// names while that still holds it, else beside it, else by any library with it at the top.
fn refTo(
    e: *const Editor,
    a: Allocator,
    from: []const u8,
    to: []const u8,
    old: []const u8,
) Allocator.Error!?[]const u8 {
    const stem = path_of.stem(to);
    const dir = path_of.dirname(to).?;
    var found: ?[]const u8 = null;
    for (e.project.libs.rows.items(.name), 0..) |name, l| {
        const at = e.session.libDir(@intCast(l)) orelse continue;
        if (name.len == 0 or !std.mem.eql(u8, try path_of.resolveAlloc(a, &.{at}), dir)) continue;
        const ref = try std.fmt.allocPrint(a, "{s}:{s}", .{ name, stem });
        if (std.mem.startsWith(u8, old, ref[0 .. name.len + 1])) return ref;
        found = found orelse ref;
    }
    if (!std.mem.eql(u8, path_of.dirname(from).?, dir)) return found;
    return try std.fmt.allocPrint(a, "./{s}", .{stem});
}

/// The renamed file's documents, journal, recent entry and index go with it.
fn follow(e: *Editor, io: std.Io, a: Allocator, w: Want) Allocator.Error!void {
    const old = try files.journalPath(a, e.session.root, w.from);
    const new = try files.journalPath(a, e.session.root, w.to);
    if (platform.fs.exists(io, old)) {
        // tidy: allow(swallowed-error) the rename below fails then, as it says
        std.Io.Dir.cwd().createDirPath(io, path_of.dirname(new).?) catch {};
        // tidy: allow(swallowed-error) without it a crash loses what is not saved, and no more
        std.Io.Dir.renameAbsolute(old, new, io) catch {};
    }
    const docs = &e.session.docs;
    const stem = path_of.stem(w.to);
    for (docs.path.items, docs.handle.items, 0..) |path, h, i| {
        const o = e.project.openRef(h) orelse continue;
        if (!std.mem.eql(u8, path, w.from)) continue;
        const lib, const rel = try home(e, a, w.to);
        o.lib = lib;
        o.dir = try e.project.strings.intern(e.gpa, path_of.dirname(rel) orelse "");
        o.stem = try e.project.strings.intern(e.gpa, stem);
        try docs.move(e.gpa, i, w.to, new);
        e.changed(h);
        try opening.remember(e, h);
    }
    e.session.recent.remove(e.gpa, w.from);
    try reindex(e, a, w);
}

/// Every library that holds the old or the new file is indexed again.
fn reindex(e: *Editor, a: Allocator, w: Want) Allocator.Error!void {
    const rows = &e.saves.reindex;
    for (e.session.lib_dir.items, 0..) |d, l| {
        const dir = try path_of.resolveAlloc(a, &.{d orelse continue});
        const holds = for ([_][]const u8{ w.from, w.to }) |x| {
            if (std.mem.startsWith(u8, x, dir)) break true;
        } else false;
        if (!holds or std.mem.indexOfScalar(u8, rows.items, @intCast(l)) != null) continue;
        try rows.append(e.gpa, @intCast(l));
    }
}
