//! The project manifest and lockfile -> the library table (`Libs`), the lock rows (`Locked`) and
//! the rest of the manifest (`ManifestRest`); the cell index table (`Cells`) and cell references
//! (`CellRef`). Indexing a listing is in `index.zig`.
//!
//! Each table owns one arena for its texts (`deinit`); `Cells` owns its interface documents.
//! Capacities: `LIBS_MAX` libraries, `CELLS_MAX` cells (asserted). A manifest or lockfile of the
//! wrong kind or shape is one `E028` diagnostic.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");
const paths = @import("paths.zig");
const record = @import("record.zig");
const code_mod = @import("code.zig");
const strings_mod = @import("strings.zig");
const document = @import("document.zig");
const Sym = strings_mod.Sym;
const RecordBuf = record.RecordBuf;
const FileKind = format.FileKind;
const Arena = std.heap.ArenaAllocator;

/// The library name reserved for the technology map.
pub const TECH_LIB = "tech";
/// Libraries per project.
pub const LIBS_MAX: usize = 1 << 8;
/// Indexed cells per project.
pub const CELLS_MAX: usize = 1 << 16;
/// A sha256 digest.
pub const Digest = [32]u8;

/// Where a library comes from.
const LibSource = union(enum) {
    project,
    builtin,
    path: []const u8,
    git: struct { url: []const u8, rev: []const u8 },
    url: struct { url: []const u8, sha256: []const u8 },
    map: []const u8,

    /// Returns the manifest word.
    pub fn word(s: LibSource) []const u8 {
        const w = @tagName(s);
        assert(w.len > 0);
        return w;
    }
};

/// One library row. Row 0 is the project (name `""`).
const LibRow = struct {
    name: []const u8,
    source: LibSource,
    subdir: ?[]const u8 = null,
    /// Content hash of the last indexed listing.
    hash: ?Digest = null,
    /// What the app resolved the source to.
    resolved: ?[]const u8 = null,
};

/// The library table.
pub const Libs = struct {
    rows: std.MultiArrayList(LibRow) = .{},
    arena: Arena.State = .{},

    /// Frees the table.
    pub fn deinit(l: *Libs, gpa: Allocator) void {
        assert(l.rows.len <= LIBS_MAX);
        l.rows.deinit(gpa);
        var a = l.arena.promote(gpa);
        a.deinit();
        l.* = undefined;
    }

    /// Returns the row of library `name` (linear).
    pub fn find(l: *const Libs, name: []const u8) ?u8 {
        assert(l.rows.len <= LIBS_MAX);
        for (l.rows.items(.name), 0..) |n, i| if (std.mem.eql(u8, n, name)) return @intCast(i);
        return null;
    }

    fn push(l: *Libs, gpa: Allocator, row: LibRow) Allocator.Error!void {
        assert(l.rows.len < LIBS_MAX);
        try l.rows.append(gpa, row);
        assert(l.rows.len > 0);
    }
};

/// One lockfile row (all texts; `hash` lowercase hex).
const LockRow = struct {
    ty: []const u8,
    name: []const u8,
    kind: []const u8,
    resolved: []const u8,
    hash: []const u8,
};

/// The lockfile rows.
pub const Locked = struct {
    rows: std.MultiArrayList(LockRow) = .{},
    arena: Arena.State = .{},

    /// Frees the table.
    pub fn deinit(l: *Locked, gpa: Allocator) void {
        assert(l.rows.len < 1 << 30);
        l.rows.deinit(gpa);
        var a = l.arena.promote(gpa);
        a.deinit();
        l.* = undefined;
    }

    /// Returns the row of (`ty`, `name`).
    pub fn find(l: *const Locked, ty: []const u8, name: []const u8) ?usize {
        const s = l.rows.slice();
        assert(ty.len > 0);
        for (s.items(.ty), s.items(.name), 0..) |t, n, i| {
            if (std.mem.eql(u8, t, ty) and std.mem.eql(u8, n, name)) return i;
        }
        assert(s.len == l.rows.len);
        return null;
    }

    /// Adds or replaces the row of (`ty`, `name`).
    pub fn set(l: *Locked, gpa: Allocator, row: LockRow) Allocator.Error!void {
        var a = l.arena.promote(gpa);
        defer l.arena = a.state;
        const ar = a.allocator();
        const copy: LockRow = .{
            .ty = try ar.dupe(u8, row.ty),
            .name = try ar.dupe(u8, row.name),
            .kind = try ar.dupe(u8, row.kind),
            .resolved = try ar.dupe(u8, row.resolved),
            .hash = try ar.dupe(u8, row.hash),
        };
        const before = l.rows.len;
        if (l.find(row.ty, row.name)) |r| l.rows.set(r, copy) else try l.rows.append(gpa, copy);
        assert(l.rows.len <= before + 1);
        assert(l.find(row.ty, row.name) != null);
    }

    /// Returns the lockfile text (`gpa`-owned); the writer sorts by (type, name).
    pub fn write(l: *const Locked, gpa: Allocator) Allocator.Error![]u8 {
        var d = try format.Document.init(gpa, .lock);
        defer d.deinit(gpa);
        assert(l.rows.len < 1 << 30);
        for (0..l.rows.len) |i| {
            const r = l.rows.get(i);
            _ = try d.beginRecord(gpa, .locked);
            for ([_][]const u8{
                r.ty,
                r.name,
                r.kind,
                r.resolved,
                r.hash,
            }) |f| try d.pushField(gpa, f);
        }
        assert(d.recordCount() == l.rows.len + 1);
        const text = try format.write(gpa, &d);
        assert(std.mem.startsWith(u8, text, "schemify 1 lock\n"));
        return text;
    }
};

/// Whether a library's index matches its lockfile row.
pub const LockStatus = union(enum) { unlocked, match, mismatch: []const u8 };

/// One indexed cell. `dir`/`stem` are in the project arena; `iface` holds ranks 0-2 of a
/// cell (null for benches and unparseable symbols).
pub const CellRow = struct {
    hash: Digest,
    iface: ?document.Document,
    dir: Sym,
    stem: Sym,
    lib: u8,
    kind: FileKind,
    /// What a bench says about itself (`doc`): it has no interface to ask.
    about: ?Sym = null,

    /// What the cell says about itself in its header; empty when nothing.
    pub fn text(c: *const CellRow, strings: *const strings_mod.Strings) []const u8 {
        if (c.iface) |*x| return x.headerValue("doc") orelse "";
        return if (c.about) |s| strings.get(s) else "";
    }
};

/// The library index. Row indices are invalid after any `indexLibrary`.
pub const Cells = struct {
    rows: std.MultiArrayList(CellRow) = .{},

    /// Frees the rows and their interfaces.
    pub fn deinit(c: *Cells, gpa: Allocator) void {
        assert(c.rows.len <= CELLS_MAX);
        for (c.rows.items(.iface)) |*i| if (i.*) |*d| d.deinit(gpa);
        c.rows.deinit(gpa);
        c.* = undefined;
    }

    /// Drops every row of `lib`, keeping order.
    pub fn retainNotLib(c: *Cells, gpa: Allocator, lib: u8) void {
        assert(c.rows.len <= CELLS_MAX);
        // One compacting pass: a row-by-row `orderedRemove` would shift the tail per row.
        // A row is copied only when it moves down; a dropped row's cell is freed in place.
        const col = c.rows.slice();
        var kept: usize = 0;
        for (col.items(.lib), col.items(.iface), 0..) |l, *iface, i| {
            if (l == lib) {
                if (iface.*) |*d| d.deinit(gpa);
                continue;
            }
            if (kept != i) c.rows.set(kept, c.rows.get(i));
            kept += 1;
        }
        c.rows.shrinkRetainingCapacity(kept);
        for (c.rows.items(.lib)) |l| assert(l != lib);
    }

    /// Appends a row (owning `row.iface`).
    pub fn pushRow(c: *Cells, gpa: Allocator, row: CellRow) Allocator.Error!void {
        assert(c.rows.len < CELLS_MAX);
        try c.rows.append(gpa, row);
        assert(c.rows.len > 0);
    }

    /// Returns the row of (lib, dir, stem, kind). ponytail: linear scan; a sorted index
    /// if a project ever indexes enough cells for it to show.
    pub fn find(c: *const Cells, lib: u8, dir: Sym, stem: Sym, kind: FileKind) ?u32 {
        const s = c.rows.slice();
        for (s.items(.lib), s.items(.dir), s.items(.stem), s.items(.kind), 0..) |l, d, st, k, i| {
            if (l == lib and d == dir and st == stem and k == kind) return @intCast(i);
        }
        assert(s.len <= CELLS_MAX);
        return null;
    }
};

/// A parsed cell reference.
pub const CellRef = union(enum) {
    lib: struct { lib: []const u8, cell: []const u8 },
    local: []const u8,

    /// Parses `./cell` or `lib:cell` (parts non-empty, without `/` or `:`).
    pub fn parse(t: []const u8) ?CellRef {
        if (std.mem.startsWith(u8, t, "./")) {
            const cell = t[2..];
            assert(cell.len + 2 == t.len);
            return if (part(cell)) .{ .local = cell } else null;
        }
        const colon = std.mem.indexOfScalar(u8, t, ':') orelse return null;
        const lib = t[0..colon];
        const cell = t[colon + 1 ..];
        if (!part(lib) or !part(cell)) return null;
        assert(lib.len + cell.len + 1 == t.len);
        return .{ .lib = .{ .lib = lib, .cell = cell } };
    }

    fn part(s: []const u8) bool {
        return s.len > 0 and std.mem.indexOfAny(u8, s, "/:") == null;
    }
};

/// The manifest besides its libraries. Texts in `arena`.
pub const ManifestRest = struct {
    init: ?[]const u8 = null,
    root: ?[]const u8 = null,
    plugins: []RecordBuf = &.{},
    sets: []code_mod.Assignment = &.{},
    place: [][2][]const u8 = &.{},
    arena: Arena.State = .{},

    /// Frees the texts.
    pub fn deinit(m: *ManifestRest, gpa: Allocator) void {
        assert(m.place.len < 1 << 20);
        var a = m.arena.promote(gpa);
        a.deinit();
        m.* = undefined;
    }
};

/// A parsed manifest.
pub const Manifest = struct { libs: Libs, rest: ManifestRest };

/// Parses the manifest (null: none, only the project and builtin `core`). On
/// `error.Invalid`, `diags` holds the reader's errors or one `E028`.
pub fn parseManifest(
    gpa: Allocator,
    bytes: ?[]const u8,
    diags: *std.ArrayList(format.Diagnostic),
) format.ParseError!Manifest {
    var la: Arena = .init(gpa);
    errdefer la.deinit();
    var ra: Arena = .init(gpa);
    errdefer ra.deinit();
    var libs: Libs = .{};
    errdefer libs.rows.deinit(gpa);
    var rest: ManifestRest = .{};
    try libs.push(gpa, .{ .name = "", .source = .project });
    if (bytes) |src| {
        try readManifest(gpa, la.allocator(), ra.allocator(), src, &libs, &rest, diags);
    } else {
        try libs.push(gpa, .{ .name = "core", .source = .builtin });
    }
    libs.arena = la.state;
    rest.arena = ra.state;
    assert(libs.rows.items(.source)[0] == .project);
    assert(libs.find("core") != null);
    return .{ .libs = libs, .rest = rest };
}

// tidy: allow(too-many-parameters) two arenas and two output tables of one parse
fn readManifest(
    gpa: Allocator,
    la_ar: Allocator,
    ra_ar: Allocator,
    src: []const u8,
    libs: *Libs,
    rest: *ManifestRest,
    diags: *std.ArrayList(format.Diagnostic),
) format.ParseError!void {
    var d = try format.parse(gpa, src, diags);
    defer d.deinit(gpa);
    if (d.fileKind() != .project) return notKind(gpa, diags);
    try readHeader(gpa, ra_ar, &d, rest, diags);
    var core_declared = false;
    var plugins: std.ArrayList(RecordBuf) = .empty;
    var sets: std.ArrayList(code_mod.Assignment) = .empty;
    try plugins.ensureTotalCapacity(ra_ar, d.recordCount());
    try sets.ensureTotalCapacity(ra_ar, d.recordCount());
    for (1..d.recordCount()) |ri| {
        const r: u32 = @intCast(ri);
        switch (d.recordKind(r)) {
            .lib => {
                const row = try libRow(gpa, la_ar, &d, r, diags);
                core_declared = core_declared or std.mem.eql(u8, row.name, "core");
                try libs.push(gpa, row);
            },
            .plugin => plugins.appendAssumeCapacity(try RecordBuf.fromFormat(ra_ar, &d, r)),
            .set => sets.appendAssumeCapacity(.{
                // tidy: allow(allocation-in-loop) each set record owns its texts in the arena
                .name = try ra_ar.dupe(u8, d.field(r, 0).?),
                // tidy: allow(allocation-in-loop) each set record owns its texts in the arena
                .value = try ra_ar.dupe(u8, d.field(r, 1).?),
            }),
            else => {},
        }
    }
    assert(plugins.items.len < d.recordCount());
    assert(sets.items.len < d.recordCount());
    rest.plugins = plugins.items;
    rest.sets = sets.items;
    if (!core_declared) try libs.push(gpa, .{ .name = "core", .source = .builtin });
    assert(libs.rows.len >= 2);
}

fn readHeader(
    gpa: Allocator,
    ar: Allocator,
    d: *const format.Document,
    rest: *ManifestRest,
    diags: *std.ArrayList(format.Diagnostic),
) format.ParseError!void {
    if (d.findAttr(0, "init")) |a| if (d.attrValue(a, 0)) |v| {
        rest.init = try ar.dupe(u8, v);
    };
    if (d.findAttr(0, "root")) |a| if (d.attrValue(a, 0)) |v| {
        rest.root = try ar.dupe(u8, v);
    };
    if (rest.root) |r| if (!paths.relative(r, true)) return notKind(gpa, diags);
    assert(d.fileKind() == .project);
    var place: std.ArrayList([2][]const u8) = .empty;
    const range = d.attrs(0);
    try place.ensureTotalCapacity(ar, range.len());
    for (range.start..range.end) |ai| {
        const a: u32 = @intCast(ai);
        if (!std.mem.eql(u8, d.attrKey(a), "place")) continue;
        const v = d.attrValues(a);
        if (v.len() != 2) return notKind(gpa, diags);
        const glob = v.get(0);
        const dir = v.get(1);
        if (std.mem.indexOfScalar(u8, glob, '/') != null) return notKind(gpa, diags);
        if (!std.mem.eql(u8, dir, ".") and !paths.relative(dir, false)) return notKind(gpa, diags);
        // tidy: allow(allocation-in-loop) each place rule owns its texts in the arena
        place.appendAssumeCapacity(.{ try ar.dupe(u8, glob), try ar.dupe(u8, dir) });
    }
    rest.place = place.items;
    assert(rest.place.len <= range.len());
}

fn libRow(
    gpa: Allocator,
    ar: Allocator,
    d: *const format.Document,
    r: u32,
    diags: *std.ArrayList(format.Diagnostic),
) format.ParseError!LibRow {
    const f = d.fieldTexts(r);
    assert(f.len() >= 3);
    const kind = f.get(1);
    const extra: ?[]const u8 = if (f.len() > 3) f.get(3) else null;
    const arg = try ar.dupe(u8, f.get(2));
    const eq = std.mem.eql;
    const source: LibSource = if (eq(u8, kind, "path") and extra == null)
        .{ .path = arg }
    else if (eq(u8, kind, "git") and extra != null)
        .{ .git = .{ .url = arg, .rev = try ar.dupe(u8, extra.?) } }
    else if (eq(u8, kind, "url") and extra != null)
        .{ .url = .{ .url = arg, .sha256 = try ar.dupe(u8, extra.?) } }
    else if (eq(u8, kind, "map") and extra == null)
        .{ .map = arg }
    else
        return notKind(gpa, diags);
    const name = f.get(0);
    if (eq(u8, name, TECH_LIB) != (source == .map)) return notKind(gpa, diags);
    var subdir: ?[]const u8 = null;
    if (d.findAttr(r, "subdir")) |a| if (d.attrValue(a, 0)) |v| {
        subdir = try ar.dupe(u8, v);
    };
    assert(name.len > 0); // a word, checked by the format reader
    return .{ .name = try ar.dupe(u8, name), .source = source, .subdir = subdir };
}

/// Parses the lockfile (null: empty). Errors as `parseManifest`.
pub fn parseLock(
    gpa: Allocator,
    bytes: ?[]const u8,
    diags: *std.ArrayList(format.Diagnostic),
) format.ParseError!Locked {
    var lock: Locked = .{};
    errdefer lock.deinit(gpa);
    const src = bytes orelse return lock;
    var d = try format.parse(gpa, src, diags);
    defer d.deinit(gpa);
    if (d.fileKind() != .lock) return notKind(gpa, diags);
    for (1..d.recordCount()) |ri| {
        const f = d.fieldTexts(@intCast(ri));
        assert(f.len() == 5); // the reader checked the shape
        try lock.set(
            gpa,
            .{
                .ty = f.get(0),
                .name = f.get(1),
                .kind = f.get(2),
                .resolved = f.get(3),
                .hash = f.get(4),
            },
        );
    }
    assert(lock.rows.len < d.recordCount());
    return lock;
}

/// Returns `error.Invalid` with the one-line "wrong kind or shape" diagnostic.
fn notKind(gpa: Allocator, diags: *std.ArrayList(format.Diagnostic)) format.ParseError {
    diags.clearRetainingCapacity();
    try diags.append(gpa, .{
        .code = .E028,
        .line = 1,
        .col = 1,
        .record = format.NO_RECORD,
        .detail = "wrong file kind or library source shape",
    });
    assert(diags.items.len == 1);
    return error.Invalid;
}

test "cell refs parse" {
    const r = CellRef.parse("sky130:nfet_01v8").?;
    try std.testing.expectEqualStrings("sky130", r.lib.lib);
    try std.testing.expectEqualStrings("nfet_01v8", r.lib.cell);
    try std.testing.expectEqualStrings("ota5t", CellRef.parse("./ota5t").?.local);
    for ([_][]const u8{ "ota", "a:b:c", "./a/b", ":x", "x:", "./", "../x" }) |bad| {
        try std.testing.expectEqual(null, CellRef.parse(bad));
    }
}
