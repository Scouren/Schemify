//! The load spine: the project file (`project_file.zig`) and `schemify.lock` -> `doc.Project` ->
//! one directory per library row -> `indexLibrary` per local library, the tech map,
//! the bundled `core` -> `Loaded`.
//! Also a library row's cell bytes and the project root of a file.
//!
//! Memory: the project lives in `Ctx.gpa` (`Project.deinit`); library directories, notes
//! and error texts in the caller's arena `Ctx.a`; `Loaded.kept` is `gpa`-owned. Failure: an
//! expected failure is a `Res.err` text; only allocation fails as an error. Paths are
//! `/`-separated and absolute (the caller resolves them against its working directory).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const doc = @import("../../entity/doc/doc.zig");
const format = @import("../../entity/format/format.zig");
const platform = @import("../platform/platform.zig");
const paths = platform.paths;
const project_file = @import("project_file.zig");
const Project = doc.project.Project;
const Res = platform.Res;
const File = doc.index.File;
const Problem = doc.index.Problem;

/// Pseudo-directory of the bundled `core` library: its cells come from the binary.
const BUILTIN_DIR = "<builtin>/core";

/// A cell file as one call sees it, in place of what is on disk or where nothing is (the staged
/// view of the agent's reads and runs; a cell another card of one `netlist.import` instantiates):
/// its absolute normal path and bytes.
pub const Extra = struct { path: []const u8, bytes: []const u8 };

/// What a spine call borrows: the I/O, the project's allocator, the arena that holds the
/// texts it returns, and the cell files that exist only for this call.
pub const Ctx = struct {
    io: Io,
    gpa: Allocator,
    a: Allocator,
    extra: []const Extra = &.{},
    /// Where `load` puts why the project file does not read, loading the project without it; null:
    /// that refuses the load.
    broken: ?*[]const u8 = null,
};

/// A loaded project. Invariant: `lib_dir.len == project.libs.rows.len`.
pub const Loaded = struct {
    project: Project,
    /// Directory per library row; null for `builtin`, `map`, `git` and `url` sources.
    lib_dir: []const ?[]const u8,
    /// Non-fatal findings (unfetched libraries, index diagnostics, the tech map).
    notes: []const []const u8,
    /// The same, by library and file.
    problems: []const Problem,
    /// The bytes of the `keep` file as the index read them (`gpa`-owned).
    kept: ?[]u8,
};

/// What `indexAll` and `reload` give besides the project.
pub const Dirs = struct {
    lib_dir: []const ?[]const u8,
    notes: []const []const u8,
    problems: []const Problem,
};

/// Loads the project whose manifest is in `root`, keeping the bytes of cell file `keep` if
/// a library lists it. Errors: the manifest or lockfile does not parse (`Ctx.broken`); the tech map
/// or the bundled core library is refused by code.
pub fn load(c: Ctx, root: []const u8, seed: u64, keep: ?[]const u8) Allocator.Error!Res(Loaded) {
    assert(root.len > 0);
    assert(root[0] == '/');
    const lock = try readOptional(c, root, "schemify.lock");
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(c.gpa);
    const why: []const u8 = switch (try project_file.read(c.io, c.a, root)) {
        .ok => |text| if (Project.init(c.gpa, text, lock, seed, &diags)) |p|
            return loaded(c, p, root, keep)
        else |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try parseText(c, root, diags.items),
        },
        .err => |e| e,
    };
    (c.broken orelse return .{ .err = why }).* = why;
    diags.clearRetainingCapacity();
    const p = Project.init(c.gpa, null, null, seed, &diags) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable, // no manifest: nothing to refuse
    };
    return loaded(c, p, root, keep);
}

/// `load` past the manifest: `p` (moved in) with its libraries indexed.
fn loaded(c: Ctx, p: Project, root: []const u8, keep: ?[]const u8) Allocator.Error!Res(Loaded) {
    var project = p;
    var kept: ?[]u8 = null;
    const dirs = indexAll(c, &project, root, keep, &kept) catch |e| {
        project.deinit(c.gpa);
        return e;
    };
    switch (dirs) {
        .ok => |d| {
            assert(d.lib_dir.len == project.libs.rows.len);
            return .{ .ok = .{
                .project = project,
                .lib_dir = d.lib_dir,
                .notes = d.notes,
                .problems = d.problems,
                .kept = kept,
            } };
        },
        .err => |e| {
            if (kept) |k| c.gpa.free(k);
            project.deinit(c.gpa);
            return .{ .err = e };
        },
    }
}

/// A project of the built-in devices alone, no file of any folder in it.
pub fn bare(c: Ctx, seed: u64) !Project {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(c.gpa);
    var p = try Project.init(c.gpa, null, null, seed, &diags);
    errdefer p.deinit(c.gpa);
    const note = try core(c, &p);
    assert(note == null); // the bundled library is clean
    assert(p.cells.rows.len == doc.core_lib.coreLibrary().len);
    return p;
}

/// `project.reload`: re-reads both files into `project`, keeping its open documents, and indexes
/// every library again (every cell row is invalidated). On a refusal the project keeps its previous
/// manifest.
pub fn reload(c: Ctx, project: *Project, root: []const u8) Allocator.Error!Res(Dirs) {
    assert(root.len > 0);
    assert(root[0] == '/');
    const manifest = switch (try project_file.read(c.io, c.a, root)) {
        .ok => |t| t,
        .err => |e| return .{ .err = e },
    };
    const lock = try readOptional(c, root, "schemify.lock");
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(c.gpa);
    project.reloadManifest(c.gpa, manifest, lock, &diags) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.LibraryInUse => return .{ .err = try std.fmt.allocPrint(
            c.a,
            "project.reload: close the documents of library `{s}` first",
            .{try inUse(c, project, manifest)},
        ) },
        else => return .{ .err = try parseText(c, root, diags.items) },
    };
    var kept: ?[]u8 = null;
    const out = try indexAll(c, project, root, null, &kept);
    assert(kept == null);
    return out;
}

/// The first open document's library that `manifest` no longer declares; parses the manifest again,
/// only for the refusal text.
fn inUse(c: Ctx, project: *const Project, manifest: ?[]const u8) Allocator.Error![]const u8 {
    assert(project.slots.items.len <= doc.open.DOCS_MAX);
    assert(project.libs.rows.len > 0);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(c.gpa);
    var m = doc.library.parseManifest(c.gpa, manifest, &diags) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "?",
    };
    defer {
        m.libs.deinit(c.gpa);
        m.rest.deinit(c.gpa);
    }
    const names = project.libs.rows.items(.name);
    for (project.slots.items) |s| {
        const o = s.open orelse continue;
        if (m.libs.find(names[o.lib]) == null) return c.a.dupe(u8, names[o.lib]);
    }
    return "?";
}

/// Indexes library `row` from the cell files under `dir`, skipping the `skip` subtrees.
/// Returns the bytes of file `keep` when it is one of them (`gpa`-owned). A file that cannot be
/// read or is damaged is listed all the same, as one of `out` (texts in `c.a`): one bad file costs
/// the others nothing. Error: indexing reports a code.
// tidy: allow(too-many-parameters) as `load`, for one library, and what is wrong in it
pub fn index(
    c: Ctx,
    p: *Project,
    row: u8,
    dir: []const u8,
    skip: []const []const u8,
    keep: ?[]const u8,
    out: *std.ArrayList(Problem),
) Allocator.Error!Res(?[]u8) {
    assert(row < p.libs.rows.len);
    assert(dir.len > 0);
    var scratch: std.heap.ArenaAllocator = .init(c.gpa);
    defer scratch.deinit();
    const s = scratch.allocator();
    const name = p.libs.rows.items(.name)[row];
    const list_dir = try paths.normal(s, dir);
    var listed: std.ArrayList([]const u8) = .empty;
    try platform.fs.listFiles(c.io, s, list_dir, skip, &listed);
    var files: std.ArrayList(File) = try .initCapacity(s, listed.items.len + c.extra.len);
    var kept: ?usize = null;
    for (listed.items) |path| {
        const rel = (try paths.relPath(s, list_dir, path)) orelse continue;
        if (!isCellFile(rel)) continue;
        const bytes = extraOf(c, path) orelse switch (try platform.fs.read(c.io, s, path)) {
            .ok => |b| b,
            .err => |e| {
                const os = std.mem.cutPrefix(u8, e, path) orelse e;
                const why = try std.fmt.allocPrint(c.a, "it cannot be read{s}", .{os});
                try out.append(c.a, .{ .lib = row, .rel = try c.a.dupe(u8, rel), .why = why });
                files.appendAssumeCapacity(.{ .path = rel, .bytes = "" });
                continue;
            },
        };
        if (keep) |k| if (paths.order(path, k) == .eq) {
            kept = files.items.len;
        };
        files.appendAssumeCapacity(.{ .path = rel, .bytes = bytes });
    }
    const on_disk = files.items.len;
    next: for (c.extra) |x| {
        for (skip) |d| if (try paths.relPath(s, d, x.path) != null) continue :next;
        const rel = (try paths.relPath(s, list_dir, x.path)) orelse continue;
        if (!isCellFile(rel)) continue;
        for (files.items[0..on_disk]) |f| if (std.mem.eql(u8, f.path, rel)) continue :next;
        if (keep) |k| if (paths.order(x.path, k) == .eq) {
            kept = files.items.len;
        };
        files.appendAssumeCapacity(.{ .path = rel, .bytes = x.bytes });
    }
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(c.gpa);
    _ = p.indexLibrary(c.gpa, name, dir, files.items, &pd) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |ce| return .{ .err = doc.Code.fromError(ce).meaning() },
    };
    try damaged(c.a, row, files.items, pd.items, out);
    assert(kept == null or kept.? < files.items.len);
    const k = kept orelse return .{ .ok = null };
    return .{ .ok = try c.gpa.dupe(u8, files.items[k].bytes) };
}

/// Adds to `out` why the files of library `row` that `diags` names are damaged; one that is there
/// already could not be read at all.
fn damaged(
    a: Allocator,
    row: u8,
    files: []const File,
    diags: []const doc.index.PathDiag,
    out: *std.ArrayList(Problem),
) Allocator.Error!void {
    next: for (diags) |d| {
        for (out.items) |x| {
            if (x.lib == row and std.mem.eql(u8, x.rel, d.path)) continue :next;
        }
        const bytes = for (files) |f| {
            if (std.mem.eql(u8, f.path, d.path)) break f.bytes;
        } else "";
        const meaning = d.diag.code.meaning();
        const why = if (d.diag.line == 0) meaning else try doc.code.explain(a, bytes, d.diag);
        try out.append(a, .{ .lib = row, .rel = try a.dupe(u8, d.path), .why = why });
    }
}

/// The bytes of cell file `rel` in library row `lib` (in `c.a`), its path (under
/// `BUILTIN_DIR` for the bundled core library) and whether it is builtin.
const CellBytes = struct { path: []const u8, bytes: []const u8, builtin: bool };

/// Reads cell file `rel` of library row `lib`. Errors: the library is not local, or the
/// file cannot be read.
pub fn cellBytes(
    c: Ctx,
    lib_dir: []const ?[]const u8,
    p: *const Project,
    lib: u8,
    rel: []const u8,
) Allocator.Error!Res(CellBytes) {
    assert(rel.len > 0);
    assert(rel[0] != '/');
    if (lib < lib_dir.len) if (lib_dir[lib]) |dir| {
        const path = try join(c.a, dir, rel);
        if (extraOf(c, path)) |x| return .{ .ok = .{ .path = path, .bytes = x, .builtin = false } };
        return switch (try platform.fs.read(c.io, c.a, path)) {
            .ok => |b| .{ .ok = .{ .path = path, .bytes = b, .builtin = false } },
            .err => |e| .{ .err = e },
        };
    };
    if (lib >= p.libs.rows.len or p.libs.rows.items(.source)[lib] != .builtin) {
        return .{ .err = try std.fmt.allocPrint(c.a, "library row {d} is not local", .{lib}) };
    }
    const stem = if (std.mem.lastIndexOfScalar(u8, rel, '.')) |i| rel[0..i] else rel;
    const bytes = doc.core_lib.coreFile(stem) orelse return .{
        .err = try std.fmt.allocPrint(c.a, "core:{s}: not a bundled cell", .{stem}),
    };
    const path = try join(c.a, BUILTIN_DIR, rel);
    return .{ .ok = .{ .path = path, .bytes = bytes, .builtin = true } };
}

/// The project directory of `file` (resolved against `cwd`): the `--project` directory
/// when set, else the nearest ancestor holding a project file, else the file's
/// directory.
pub fn projectRoot(
    ctx: *const platform.Context,
    a: Allocator,
    cwd: []const u8,
    file: []const u8,
) Allocator.Error![]const u8 {
    assert(file.len > 0);
    if (ctx.project_override) |d| return d;
    const abs = try paths.absolute(a, cwd, file);
    const depth = std.mem.count(u8, abs, "/") + 1;
    var steps: usize = 0;
    var dir = std.fs.path.dirname(abs);
    // Bounded by the path's components (asserted).
    while (dir) |d| : (dir = std.fs.path.dirname(d)) {
        steps += 1;
        assert(steps <= depth);
        if (try project_file.find(ctx.io, a, d) != null) return d;
    }
    return std.fs.path.dirname(abs) orelse ".";
}

/// The relative path of indexed cell `row` within its library: `dir/stem.ext`.
pub fn cellRelpath(a: Allocator, p: *const Project, row: u32) Allocator.Error![]const u8 {
    assert(p.cells.rows.len <= doc.library.CELLS_MAX);
    const cells = p.cells.rows.slice();
    assert(row < cells.len);
    const dir = p.strings.get(cells.items(.dir)[row]);
    const stem = p.strings.get(cells.items(.stem)[row]);
    const ext = @tagName(cells.items(.kind)[row]);
    if (dir.len == 0) return std.fmt.allocPrint(a, "{s}.{s}", .{ stem, ext });
    return std.fmt.allocPrint(a, "{s}/{s}.{s}", .{ dir, stem, ext });
}

/// Whether `rel` names a cell file (case-sensitive extension).
pub fn isCellFile(rel: []const u8) bool {
    assert(rel.len == 0 or rel[0] != '/');
    assert(rel.len < 1 << 30);
    for ([_][]const u8{ ".shprim", ".shcomp", ".shbench" }) |e| {
        if (std.mem.endsWith(u8, rel, e)) return true;
    }
    return false;
}

/// The directory the project's own cells and `lib path` libraries resolve from: `dir` (the
/// manifest's, absolute) joined with the manifest's `root`, or `dir` itself.
pub fn cellRoot(a: Allocator, p: *const Project, dir: []const u8) Allocator.Error![]const u8 {
    assert(dir.len > 0);
    assert(dir[0] == '/');
    const r = p.manifest.root orelse return dir;
    return paths.absolute(a, dir, r);
}

/// `p` joined onto `dir`; an absolute `p` replaces it (`Path::join`). Not normalised.
pub fn join(a: Allocator, dir: []const u8, p: []const u8) Allocator.Error![]const u8 {
    assert(p.len > 0);
    assert(dir.len < 1 << 30);
    if (p[0] == '/' or dir.len == 0) return a.dupe(u8, p);
    const base = if (dir.len > 1) std.mem.trimEnd(u8, dir, "/") else "";
    return std.fmt.allocPrint(a, "{s}/{s}", .{ base, p });
}

// ---- private ----

/// The bytes this call has in place of cell file `path`.
fn extraOf(c: Ctx, path: []const u8) ?[]const u8 {
    for (c.extra) |x| if (paths.order(x.path, path) == .eq) return x.bytes;
    return null;
}

fn readOptional(c: Ctx, dir: []const u8, name: []const u8) Allocator.Error!?[]const u8 {
    assert(dir.len > 0);
    assert(name.len > 0);
    return switch (try platform.fs.read(c.io, c.a, try join(c.a, dir, name))) {
        .ok => |b| b,
        .err => null,
    };
}

/// `<project file>: <first diagnostic>`; of a Lua file without the line, which is one of its
/// records.
fn parseText(
    c: Ctx,
    root: []const u8,
    diags: []const format.Diagnostic,
) Allocator.Error![]const u8 {
    assert(diags.len < 1 << 30);
    const name = try project_file.nameIn(c.io, c.a, root);
    if (diags.len == 0) return std.fmt.allocPrint(c.a, "{s}: None", .{name});
    const d = diags[0];
    if (std.mem.eql(u8, name, project_file.OLD)) {
        return std.fmt.allocPrint(c.a, "{s}: {f}", .{ name, d });
    }
    return std.fmt.allocPrint(c.a, "{s}: {s}: {s}", .{ name, d.code.meaning(), d.detail });
}

/// The rest of the spine after the manifest: directories, every local library, the tech
/// map, `core`. `kept` takes the first library's bytes of `keep`.
fn indexAll(
    c: Ctx,
    p: *Project,
    home: []const u8,
    keep: ?[]const u8,
    kept: *?[]u8,
) Allocator.Error!Res(Dirs) {
    assert(kept.* == null);
    const root = try cellRoot(c.a, p, home);
    var out: std.ArrayList(Problem) = .empty;
    const lib_dir = try libDirs(c, p, home, root, &out);
    var nested: std.ArrayList([]const u8) = try .initCapacity(c.a, lib_dir.len);
    for (lib_dir[1..]) |d| if (d) |x| nested.appendAssumeCapacity(try paths.normal(c.a, x));
    const skip = try c.a.alloc([]const u8, nested.items.len);
    for (lib_dir, 0..) |d, r| {
        const dir = d orelse continue;
        const row: u8 = @intCast(r);
        const own = try paths.normal(c.a, dir);
        var n: usize = 0;
        for (nested.items) |x| if (!std.mem.eql(u8, x, own)) {
            skip[n] = x;
            n += 1;
        };
        switch (try index(c, p, row, dir, skip[0..n], keep, &out)) {
            .ok => |got| if (kept.* == null) {
                kept.* = got;
            } else if (got) |g| c.gpa.free(g),
            .err => |e| try out.append(c.a, .{ .lib = row, .why = e }),
        }
    }
    if (try techMap(c, p, home, root, &out)) |e| return .{ .err = e };
    if (try core(c, p)) |e| return .{ .err = e };
    assert(lib_dir.len == p.libs.rows.len);
    const notes = try c.a.alloc([]const u8, out.items.len);
    const names = p.libs.rows.items(.name);
    for (notes, out.items) |*n, x| n.* = if (x.rel.len == 0)
        try std.fmt.allocPrint(c.a, "lib {s}: {s}", .{ names[x.lib], x.why })
    else
        try std.fmt.allocPrint(c.a, "{s}/{s}: {s}", .{ names[x.lib], x.rel, x.why });
    return .{ .ok = .{ .lib_dir = lib_dir, .notes = notes, .problems = out.items } };
}

/// Each library row's directory; what is not there, or not fetched, is one of `out`.
fn libDirs(
    c: Ctx,
    p: *const Project,
    home: []const u8,
    root: []const u8,
    out: *std.ArrayList(Problem),
) Allocator.Error![]?[]const u8 {
    const a = c.a;
    const rows = p.libs.rows.slice();
    assert(rows.len <= doc.library.LIBS_MAX);
    const dirs = try a.alloc(?[]const u8, rows.len);
    for (dirs, rows.items(.source), rows.items(.subdir), 0..) |*d, s, sub, r| {
        var why: []const u8 = "";
        d.* = switch (s) {
            .project => root,
            .path => |path| blk: {
                const base = try from(a, home, root, path);
                const dir = if (sub) |x| try join(a, base, x) else base;
                const shown = if (sub) |x| try join(a, path, x) else path;
                if (!platform.fs.isDir(c.io, dir)) {
                    why = try std.fmt.allocPrint(a, "there is no folder {s}", .{shown});
                }
                break :blk dir;
            },
            .builtin, .map => null,
            .git, .url => blk: {
                const later = "{s} sources are not fetched yet";
                why = try std.fmt.allocPrint(a, later, .{s.word()});
                break :blk null;
            },
        };
        if (why.len > 0) try out.append(a, .{ .lib = @intCast(r), .why = why });
    }
    assert(dirs.len == rows.len);
    return dirs;
}

/// A manifest path: beside the manifest (`.schemify/...`) or from the cell root.
fn from(
    a: Allocator,
    home: []const u8,
    root: []const u8,
    p: []const u8,
) Allocator.Error![]const u8 {
    assert(home.len > 0);
    assert(root.len > 0);
    return join(a, if (doc.paths.besideManifest(p)) home else root, p);
}

/// pdk: `lib tech map <file>` indexed as a one-file listing. Returns a hard error text (a code
/// refusal); a read failure or an unloaded map is one of `out`.
fn techMap(
    c: Ctx,
    p: *Project,
    home: []const u8,
    root: []const u8,
    out: *std.ArrayList(Problem),
) Allocator.Error!?[]const u8 {
    assert(p.libs.rows.len > 0);
    const row = p.libs.find(doc.library.TECH_LIB) orelse return null;
    const path = switch (p.libs.rows.items(.source)[row]) {
        .map => |m| m,
        else => return null,
    };
    assert(path.len > 0);
    const bytes = switch (try platform.fs.read(c.io, c.a, try from(c.a, home, root, path))) {
        .ok => |b| b,
        .err => |e| {
            try out.append(c.a, .{ .lib = row, .why = e });
            return null;
        },
    };
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(c.gpa);
    const files = [_]File{.{ .path = "tech.map", .bytes = bytes }};
    _ = p.indexLibrary(c.gpa, doc.library.TECH_LIB, path, &files, &pd) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |ce| return try std.fmt.allocPrint(c.a, "lib tech: {s}", .{
            doc.Code.fromError(ce).asStr(),
        }),
    };
    if (p.techMap() == null) {
        try out.append(c.a, .{ .lib = row, .why = try p.explainTech(c.a, "nmos", "core") });
    }
    return null;
}

/// `lib core builtin` is implicit; its cells come from the binary and index clean.
fn core(c: Ctx, p: *Project) Allocator.Error!?[]const u8 {
    const row = p.libs.find("core").?; // doc always declares core
    if (p.libs.rows.items(.source)[row] != .builtin) return null;
    const lib = doc.core_lib.coreLibrary();
    var files: [32]File = undefined;
    assert(lib.len <= files.len);
    for (lib, 0..) |f, i| files[i] = .{ .path = f.name, .bytes = f.bytes };
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(c.gpa);
    _ = p.indexLibrary(c.gpa, "core", BUILTIN_DIR, files[0..lib.len], &pd) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |ce| return try std.fmt.allocPrint(c.a, "lib core: {s}", .{
            doc.Code.fromError(ce).asStr(),
        }),
    };
    assert(pd.items.len == 0); // the bundled core library is clean
    return null;
}
