//! Opening a design: a cell file -> the project around it, loaded -> the file opened in the library
//! whose directory holds it (deepest wins) -> `Opened`. Then `elaborateAll`, which opens every cell
//! elaboration asks for and elaborates again, over any `Cells` (this `Opened`, or the editor's
//! session).
//!
//! `Cells` is a comptime duck type, never a vtable: a pointer to a type with
//! `projectRef(*const T) *const Project` and `openRow(*T, u32) Allocator.Error!?[]const u8`
//! (null: opened; else the error text). `checkCells` states the contract at compile time.
//!
//! Memory: `Opened.project` in `gpa` (`deinit`); notes, directories and every error text
//! in the caller's arena `a`, which outlives the `Opened`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const doc = @import("../../entity/doc/doc.zig");
const format = @import("../../entity/format/format.zig");
const elab = @import("../../entity/elab/elab.zig");
const platform = @import("../platform/platform.zig");
const load = @import("load.zig");
const paths = platform.paths;
const Project = doc.project.Project;
const DocHandle = doc.open.DocHandle;
const Res = platform.Res;
const Ctx = load.Ctx;

/// A project loaded from disk with one cell file open.
pub const Opened = struct {
    io: Io,
    gpa: Allocator,
    /// Holds `lib_dir`, `notes` and `openRow`'s error texts.
    a: Allocator,
    project: Project,
    /// Directory per library row (`Loaded.lib_dir`).
    lib_dir: []const ?[]const u8,
    /// Load notes: unfetched libraries, index findings.
    notes: []const []const u8,
    top: DocHandle,
    /// The unsaved edits `Ctx.journal` holds of it: it refuses edits until they are settled.
    recovery: doc.open.Recovery = .none,
    /// Cell files that exist only for this open (`load.Extra`), which `openRow` serves.
    extra: []const load.Extra = &.{},

    /// Frees the project (open documents included).
    pub fn deinit(o: *Opened) void {
        assert(o.project.libs.rows.len > 0);
        assert(o.lib_dir.len == o.project.libs.rows.len);
        o.project.deinit(o.gpa);
        o.* = undefined;
    }

    /// The project elaboration reads (`Cells`).
    pub fn projectRef(o: *const Opened) *const Project {
        assert(o.project.doc(o.top) != null);
        assert(o.lib_dir.len == o.project.libs.rows.len);
        return &o.project;
    }

    /// Opens indexed cell `row` (`Cells`): null when opened, else `<rel>: <read error>` or
    /// `<lib>:<rel>: cannot open: <why>`.
    pub fn openRow(o: *Opened, row: u32) Allocator.Error!?[]const u8 {
        assert(row < o.project.cells.rows.len);
        assert(o.lib_dir.len == o.project.libs.rows.len);
        var scratch: std.heap.ArenaAllocator = .init(o.gpa);
        defer scratch.deinit();
        const c: Ctx = .{ .io = o.io, .gpa = o.gpa, .a = scratch.allocator(), .extra = o.extra };
        const lib = o.project.cells.rows.items(.lib)[row];
        const rel = try load.cellRelpath(o.a, &o.project, row);
        const cb = switch (try load.cellBytes(c, o.lib_dir, &o.project, lib, rel)) {
            .ok => |x| x,
            .err => |e| return try std.fmt.allocPrint(o.a, "{s}: {s}", .{ rel, e }),
        };
        const name = o.project.libs.rows.items(.name)[lib];
        var diags: std.ArrayList(format.Diagnostic) = .empty;
        defer diags.deinit(o.gpa);
        const opened = o.project.open(o.gpa, name, rel, cb.bytes, null, &diags) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            const why = try openText(o.a, e, diags.items);
            return try std.fmt.allocPrint(o.a, "{s}:{s}: cannot open: {s}", .{ name, rel, why });
        };
        o.gpa.free(opened.diags);
        assert(o.project.openHandle(row) != null);
        return null;
    }
};

/// What `openIn` gives: the opened design, or why not (the CLI exits 2 on `io`, 1 on
/// `design`).
pub const OpenRes = union(enum) { ok: Opened, io: []const u8, design: []const u8 };

/// Fails to compile unless `T` is a `Cells` type.
fn checkCells(comptime T: type) void {
    const P = @TypeOf(T.projectRef);
    const O = @TypeOf(T.openRow);
    comptime assert(@typeInfo(P).@"fn".return_type.? == *const Project);
    comptime assert(@typeInfo(O).@"fn".return_type.? == Allocator.Error!?[]const u8);
}

comptime {
    checkCells(Opened);
}

/// `openIn` in the project found above `file` (`load.projectRoot`); `file` resolves
/// against `cwd`.
pub fn openFile(
    ctx: *const platform.Context,
    a: Allocator,
    cwd: []const u8,
    file: []const u8,
    seed: u64,
) Allocator.Error!OpenRes {
    return openFileOver(ctx, a, cwd, file, seed, &.{});
}

/// As `openFile`, with the cell files of `extra` (which outlive the opened project) in place of
/// those on disk.
// tidy: allow(too-many-parameters) as `openFile`, and the files it sees
pub fn openFileOver(
    ctx: *const platform.Context,
    a: Allocator,
    cwd: []const u8,
    file: []const u8,
    seed: u64,
    extra: []const load.Extra,
) Allocator.Error!OpenRes {
    assert(file.len > 0);
    assert(cwd.len > 0);
    const root = try load.projectRoot(ctx, a, cwd, file);
    const c: Ctx = .{ .io = ctx.io, .gpa = ctx.gpa, .a = a, .extra = extra };
    return openIn(c, cwd, root, file, seed);
}

/// Loads the project whose manifest is in `root` and opens `file` (resolved against
/// `cwd`) in the library whose directory holds it, the strictly deepest; on a tie the
/// first row. Read once when a library indexed it (`openIndexed`).
pub fn openIn(
    c: Ctx,
    cwd: []const u8,
    root: []const u8,
    file: []const u8,
    seed: u64,
) Allocator.Error!OpenRes {
    return openInText(c, cwd, root, file, seed, null);
}

/// As `openIn`; with `text`, `file` need not exist: the document is opened from `text` (a cell
/// about to be created, `netlist.import`). Nothing is written.
pub fn openInText(
    c: Ctx,
    cwd: []const u8,
    root: []const u8,
    file: []const u8,
    seed: u64,
    text: ?[]const u8,
) Allocator.Error!OpenRes {
    assert(cwd.len > 0);
    assert(cwd[0] == '/');
    const abs = try paths.absolute(c.a, cwd, file);
    const root_abs = try paths.absolute(c.a, cwd, root);
    var loaded = switch (try load.load(c, root_abs, seed, abs)) {
        .ok => |l| l,
        .err => |e| return .{ .io = e },
    };
    const hold = try deepest(c.a, loaded.lib_dir, abs);
    const at = hold orelse {
        if (loaded.kept) |k| c.gpa.free(k);
        loaded.project.deinit(c.gpa);
        const why = "outside every library of the project at {s}";
        return .{ .io = try std.fmt.allocPrint(c.a, why, .{root}) };
    };
    assert(at.rel.len > 0); // the file is not its library's directory
    const name = loaded.project.libs.rows.items(.name)[at.row];
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(c.gpa);
    const res = if (loaded.kept) |bytes|
        loaded.project.openIndexed(c.gpa, name, at.rel, bytes, c.journal, &diags)
    else if (text) |b|
        loaded.project.open(c.gpa, name, at.rel, b, null, &diags)
    else switch (try platform.fs.read(c.io, c.a, abs)) {
        .ok => |b| loaded.project.open(c.gpa, name, at.rel, b, c.journal, &diags),
        .err => |e| {
            loaded.project.deinit(c.gpa);
            return .{ .io = try std.fmt.allocPrint(c.a, "{s}{s}", .{ file, e[abs.len..] }) };
        },
    };
    const opened = res catch |e| {
        loaded.project.deinit(c.gpa);
        if (e == error.OutOfMemory) return error.OutOfMemory;
        const why = try openText(c.a, e, diags.items);
        return .{ .design = try std.fmt.allocPrint(c.a, "cannot open: {s}", .{why}) };
    };
    c.gpa.free(opened.diags);
    assert(loaded.project.doc(opened.handle) != null);
    return .{ .ok = .{
        .io = c.io,
        .gpa = c.gpa,
        .a = c.a,
        .project = loaded.project,
        .lib_dir = loaded.lib_dir,
        .notes = loaded.notes,
        .top = opened.handle,
        .recovery = opened.recovery,
        .extra = c.extra,
    } };
}

/// Elaborates `top`, opening every cell elaboration asks for and elaborating again, at most
/// once per indexed cell plus one. Errors: a cell cannot be opened, or elaboration keeps
/// asking (a bug in the opener). Asserts `top` is open in `cells`' project.
pub fn elaborateAll(
    gpa: Allocator,
    cells: anytype,
    top: DocHandle,
    req: elab.Request,
    funcs: elab.Funcs,
) Allocator.Error!Res(elab.Elab) {
    comptime checkCells(@typeInfo(@TypeOf(cells)).pointer.child);
    assert(cells.projectRef().doc(top) != null);
    const rounds = cells.projectRef().cells.rows.len + 1;
    for (0..rounds) |_| {
        var e = try elab.elaborateTop(gpa, cells.projectRef(), top, req, funcs);
        if (e.needs_open.items.len == 0) return .{ .ok = e };
        defer e.deinit(gpa);
        const rows = cells.projectRef().cells.rows.len;
        for (e.needs_open.items) |row| {
            assert(row < rows); // elab asks for indexed cell rows only
            if (try cells.openRow(row)) |why| return .{ .err = why };
        }
    }
    return .{ .err = "elaboration kept asking for more cells" };
}

/// The name a run's `bench` sidecar records for the bench at `path` (absolute):
/// `lib:dir/stem`, `dir/stem` when only the unnamed library has it (a project's folder may be a
/// named library too, and the index lists either first); null when no cell row's file is `path`.
/// One join and compare per indexed cell.
pub fn benchName(
    a: Allocator,
    p: *const Project,
    lib_dir: []const ?[]const u8,
    path: []const u8,
) Allocator.Error!?[]const u8 {
    assert(path.len > 0);
    assert(path[0] == '/');
    const libs = p.cells.rows.items(.lib);
    var bare: ?[]const u8 = null;
    for (libs, 0..) |lib, r| {
        if (lib >= lib_dir.len) continue;
        const dir = lib_dir[lib] orelse continue;
        const rel = try load.cellRelpath(a, p, @intCast(r));
        if (paths.order(try load.join(a, dir, rel), path) != .eq) continue;
        const name = p.libs.rows.items(.name)[lib];
        const stem = rel[0..std.mem.lastIndexOfScalar(u8, rel, '.').?];
        assert(stem.len > 0); // a cell file has a stem
        if (name.len > 0) return try std.fmt.allocPrint(a, "{s}:{s}", .{ name, stem });
        bare = stem;
    }
    return bare;
}

// ---- private ----

const Holder = struct { row: u8, rel: []const u8 };

/// The library row whose directory holds `abs` most deeply (first row on a tie).
fn deepest(a: Allocator, lib_dir: []const ?[]const u8, abs: []const u8) Allocator.Error!?Holder {
    assert(lib_dir.len <= doc.library.LIBS_MAX);
    assert(abs[0] == '/');
    var best: ?Holder = null;
    var best_depth: usize = 0;
    for (lib_dir, 0..) |d, row| {
        const dir = try paths.normal(a, d orelse continue);
        const rel = (try paths.relPath(a, dir, abs)) orelse continue;
        var it = std.mem.tokenizeScalar(u8, dir, '/');
        var depth: usize = 0;
        while (it.next()) |_| depth += 1;
        if (best != null and depth <= best_depth) continue;
        best = .{ .row = @intCast(row), .rel = rel };
        best_depth = depth;
    }
    return best;
}

/// Why `doc` refused to open a file: the first parse diagnostic, else the code or error name.
fn openText(
    a: Allocator,
    e: doc.open.OpenError,
    diags: []const format.Diagnostic,
) Allocator.Error![]const u8 {
    assert(@errorName(e).len > 0);
    assert(e != error.OutOfMemory);
    if (e == error.Invalid and diags.len > 0) {
        return std.fmt.allocPrint(a, "Parse({f})", .{diags[0]});
    }
    return @errorName(e);
}
