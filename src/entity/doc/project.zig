//! The project: manifest libraries, lockfile, library index, cell resolution, the technology map
//! and its derived `tech:` cells, and the open documents (`open.zig`, edits in `requests.zig`,
//! saves in `sync.zig`, journal and idle work in `sidecar.zig`, previews in `stages.zig`).
//!
//! The project owns its arena of cell paths (`strings`), the id generator (`rng`, seeded by the
//! caller) and the change-log `origins` every document constructor draws from. Every method takes
//! the `gpa` the project was built with. Code failures are `CodeError`s (`Code.fromError` gives the
//! code).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");
const library = @import("library.zig");
const index = @import("index.zig");
const techmap = @import("techmap.zig");
const strings_mod = @import("strings.zig");
const changes = @import("changes.zig");
const code_mod = @import("code.zig");
const paths = @import("paths.zig");
const document = @import("document.zig");
const open_mod = @import("open.zig");
const requests = @import("requests.zig");
const stages_mod = @import("stages.zig");
const sidecar = @import("sidecar.zig");
const naming = @import("naming.zig");
const sync = @import("sync.zig");
const undo_budget = @import("undo_budget.zig");
const Sym = strings_mod.Sym;
const Document = document.Document;
const DocHandle = open_mod.DocHandle;
const CodeError = code_mod.CodeError;
const Error = Allocator.Error || CodeError;

/// Why a derived tech cell could not be built (texts in the project's tech arena).
const TechProblem = struct { class: []const u8, flavor: []const u8, why: []const u8 };

/// What deriving one tech cell gave: the cell, or why it could not be built (in the tech arena).
const Derived = union(enum) { built: Document, why: []const u8 };

/// The technology map as loaded: not yet, loaded, or its error text (`gpa`-owned).
const TechState = union(enum) { none, ok: techmap.TechMap, err: []u8 };

/// Why `reloadManifest` failed: a parse error (diagnostics in the caller's list) or an
/// open document's library is gone.
const ReloadError = format.ParseError || error{LibraryInUse};

/// The project (see module docs).
pub const Project = struct {
    strings: strings_mod.Strings = .{},
    libs: library.Libs,
    manifest: library.ManifestRest,
    lock: library.Locked,
    cells: library.Cells = .{},
    slots: std.ArrayList(open_mod.Slot) = .empty,
    rng: format.IdRng,
    origins: changes.Origins = .{},
    techmap: TechState = .none,
    tech_problems: std.ArrayList(TechProblem) = .empty,
    tech_arena: std.heap.ArenaAllocator.State = .{},

    pub const open = open_mod.open;
    pub const openIndexed = open_mod.openIndexed;
    pub const create = open_mod.create;
    pub const isNew = naming.isNew;
    pub const rename = naming.rename;
    pub const detach = naming.detach;
    pub const close = open_mod.close;
    pub const doc = open_mod.doc;
    pub const handles = open_mod.handles;
    pub const isDirty = open_mod.isDirty;
    pub const historyLen = open_mod.historyLen;
    pub const undoLabels = open_mod.undoLabels;
    pub const redundantOverrides = open_mod.redundantOverrides;
    pub const canonicalizeOverrides = open_mod.canonicalizeOverrides;
    pub const openRef = open_mod.openRef;
    pub const whyRefused = open_mod.whyRefused;
    pub const applyEdits = requests.applyEdits;
    pub const applied = requests.applied;
    pub const stages = requests.stages;
    pub const preview = stages_mod.preview;
    pub const previewDiff = stages_mod.previewDiff;
    pub const changeset = stages_mod.changeset;
    pub const takeJournal = sidecar.takeJournal;
    pub const idleStep = sidecar.idleStep;
    pub const idlePending = sidecar.idlePending;
    pub const settleJournal = sidecar.settleJournal;
    pub const hashPending = sidecar.hashPending;
    pub const recover = sync.recover;
    pub const discardRecovery = sync.discardRecovery;
    pub const save = sync.save;
    pub const saved = sync.saved;
    pub const externalChange = sync.externalChange;
    pub const conflicts = sync.conflicts;
    pub const fileGone = sync.fileGone;
    pub const revert = sync.revert;
    pub const recoverSame = sync.recoverSame;
    pub const resolveConflicts = sync.resolveConflicts;
    pub const setUndoBudget = undo_budget.setUndoBudget;

    /// Parses the manifest and lockfile (null: none). On `error.Invalid`, `diags` holds the
    /// reader's errors or one `E028` "wrong file kind or library source shape".
    pub fn init(
        gpa: Allocator,
        manifest: ?[]const u8,
        lock: ?[]const u8,
        seed: u64,
        diags: *std.ArrayList(format.Diagnostic),
    ) format.ParseError!Project {
        var m = try library.parseManifest(gpa, manifest, diags);
        errdefer {
            m.libs.deinit(gpa);
            m.rest.deinit(gpa);
        }
        const locked = try library.parseLock(gpa, lock, diags);
        const p: Project = .{
            .libs = m.libs,
            .manifest = m.rest,
            .lock = locked,
            .rng = .init(seed),
        };
        assert(p.libs.find("").? == 0);
        assert(p.libs.find("core") != null);
        return p;
    }

    /// Frees everything, open documents included.
    pub fn deinit(p: *Project, gpa: Allocator) void {
        assert(p.slots.items.len <= open_mod.DOCS_MAX);
        assert(p.slots.items.len <= open_mod.DOCS_MAX);
        for (p.slots.items) |*s| if (s.open) |o| open_mod.destroyOpen(gpa, o);
        p.slots.deinit(gpa);
        p.strings.deinit(gpa);
        p.libs.deinit(gpa);
        p.manifest.deinit(gpa);
        p.lock.deinit(gpa);
        p.cells.deinit(gpa);
        p.dropTech(gpa);
        p.tech_problems.deinit(gpa);
        var ta = p.tech_arena.promote(gpa);
        ta.deinit();
        p.* = undefined;
    }

    fn dropTech(p: *Project, gpa: Allocator) void {
        switch (p.techmap) {
            .none => {},
            .ok => |*m| m.deinit(gpa),
            .err => |e| gpa.free(e),
        }
        p.techmap = .none;
        assert(p.techmap == .none);
    }

    /// Re-reads the manifest and lockfile, keeping open documents (their library is
    /// remapped by name); empties the index and the technology map.
    pub fn reloadManifest(
        p: *Project,
        gpa: Allocator,
        manifest: ?[]const u8,
        lock: ?[]const u8,
        diags: *std.ArrayList(format.Diagnostic),
    ) ReloadError!void {
        var m = try library.parseManifest(gpa, manifest, diags);
        errdefer {
            m.libs.deinit(gpa);
            m.rest.deinit(gpa);
        }
        var locked = try library.parseLock(gpa, lock, diags);
        errdefer locked.deinit(gpa);
        for (p.slots.items) |s| {
            const o = s.open orelse continue;
            if (m.libs.find(p.libs.rows.items(.name)[o.lib]) == null) return error.LibraryInUse;
        }
        for (p.slots.items) |s| {
            const o = s.open orelse continue;
            o.lib = m.libs.find(p.libs.rows.items(.name)[o.lib]).?;
        }
        p.libs.deinit(gpa);
        p.manifest.deinit(gpa);
        p.lock.deinit(gpa);
        p.cells.deinit(gpa);
        p.libs = m.libs;
        p.manifest = m.rest;
        p.lock = locked;
        p.cells = .{};
        p.dropTech(gpa);
        p.tech_problems.clearRetainingCapacity();
        assert(p.libs.find("").? == 0);
        assert(p.cells.rows.len == 0);
    }

    /// Returns where a new cell file named `file` goes: as is when it holds a `/`, else
    /// `dir/file` for the first `place` glob that matches it (`.`: the root).
    pub fn place(p: *const Project, arena: Allocator, file: []const u8) Allocator.Error![]const u8 {
        assert(file.len > 0);
        if (std.mem.indexOfScalar(u8, file, '/') != null) return file;
        for (p.manifest.place) |gd| {
            if (!try paths.globMatch(arena, gd[0], file)) continue;
            assert(gd[0].len > 0); // a glob without `/`
            if (std.mem.eql(u8, gd[1], ".")) return file;
            // tidy: allow(allocation-in-loop) runs once: the loop returns on the first match
            return std.fmt.allocPrint(arena, "{s}/{s}", .{ gd[1], file });
        }
        return file;
    }

    /// Returns whether any `set nda true` record is present.
    pub fn nda(p: *const Project) bool {
        // ponytail: a linear scan; a manifest holds a handful of `set` records.
        for (p.manifest.sets) |a| {
            if (std.mem.eql(u8, a.name, "nda") and std.mem.eql(u8, a.value, "true")) return true;
        }
        assert(p.manifest.sets.len < 1 << 20);
        return false;
    }

    /// Indexes library `name`'s listing (`resolved`: what the app resolved its source to).
    /// Findings go to `diags`. `E001` unknown library. Asserts no path repeats.
    pub fn indexLibrary(
        p: *Project,
        gpa: Allocator,
        name: []const u8,
        resolved: []const u8,
        files: []const index.File,
        diags: *std.ArrayList(index.PathDiag),
    ) Error!library.LockStatus {
        const lib = p.libs.find(name) orelse return error.E001;
        assert(lib < p.libs.rows.len);
        const digests = try gpa.alloc(library.Digest, files.len);
        defer gpa.free(digests);
        for (digests, files) |*d, f| d.* = index.sha256(f.bytes);
        try index.indexCells(gpa, &p.cells, &p.strings, &p.origins, lib, files, digests, diags);
        const hash = try index.contentHash(gpa, files, digests);
        var la = p.libs.arena.promote(gpa);
        const res = la.allocator().dupe(u8, resolved);
        p.libs.arena = la.state;
        p.libs.rows.items(.hash)[lib] = hash;
        p.libs.rows.items(.resolved)[lib] = try res;
        const source = p.libs.rows.items(.source)[lib];
        if (source == .map) try p.loadTechmap(gpa, files);
        try p.deriveTech(gpa);
        assert(p.libs.rows.items(.hash)[lib] != null);
        return switch (source) {
            .project, .builtin => .unlocked,
            else => index.lockStatus(&p.lock, name, hash),
        };
    }

    fn loadTechmap(p: *Project, gpa: Allocator, files: []const index.File) Allocator.Error!void {
        p.dropTech(gpa);
        var why: std.ArrayList(u8) = .empty;
        errdefer why.deinit(gpa);
        if (files.len != 1) {
            assert(why.items.len == 0);
            try why.print(gpa, "{d} files listed for one tech map", .{files.len});
            p.techmap = .{ .err = try why.toOwnedSlice(gpa) };
            return;
        }
        if (techmap.TechMap.parse(gpa, files[0].bytes, &why)) |m| {
            why.deinit(gpa);
            p.techmap = .{ .ok = m };
        } else |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => p.techmap = .{ .err = try why.toOwnedSlice(gpa) },
        }
        assert(p.techmap != .none);
    }

    /// Returns the loaded technology map.
    pub fn techMap(p: *const Project) ?*const techmap.TechMap {
        return switch (p.techmap) {
            .ok => |*m| m,
            else => null,
        };
    }

    /// Returns the index row of `tech:<class>` of `flavor`; `E001` when not derived.
    pub fn resolveTech(p: *const Project, class: []const u8, flavor: []const u8) CodeError!u32 {
        const tech = p.libs.find(library.TECH_LIB) orelse return error.E001;
        assert(tech < p.libs.rows.len);
        const dir = p.strings.find(flavor) orelse return error.E001;
        const stem = p.strings.find(class) orelse return error.E001;
        const row = p.cells.find(tech, dir, stem, .shprim) orelse return error.E001;
        assert(p.cells.rows.items(.lib)[row] == tech);
        return row;
    }

    /// Explains why `tech:<class>` of `flavor` resolves or not (texts in `arena`).
    pub fn explainTech(
        p: *const Project,
        arena: Allocator,
        class: []const u8,
        flavor: []const u8,
    ) Allocator.Error![]const u8 {
        if (p.libs.find(library.TECH_LIB) == null) {
            return "no technology selected: pick a kit (pdk.use), or add " ++
                "`{ name = \"tech\", map = \"<tech.map>\" }` to `libs` in schemify.lua";
        }
        const m = switch (p.techmap) {
            .none => return "the technology map is not loaded",
            .err => |e| return std.fmt.allocPrint(
                arena,
                "the technology map does not load: {s}",
                .{e},
            ),
            .ok => |*m| m,
        };
        assert(m.class.len == m.flavor.len);
        if (techmap.coreSymbol(class) == null) {
            return std.fmt.allocPrint(
                arena,
                "`{s}` is not a technology class (nmos, pmos)",
                .{class},
            );
        }
        if (m.find(class, flavor) == null) return std.fmt.allocPrint(
            arena,
            "{s} has no {s} {s}",
            .{ m.pdk, flavor, class },
        );
        for (p.tech_problems.items) |tp| {
            if (std.mem.eql(u8, tp.class, class) and std.mem.eql(
                u8,
                tp.flavor,
                flavor,
            )) return tp.why;
        }
        assert(m.class.len > 0);
        return std.fmt.allocPrint(arena, "tech:{s} ({s}) resolves", .{ class, flavor });
    }

    /// For a derived tech row, the index row of the PDK cell it came from.
    pub fn techSource(p: *const Project, row: u32) ?u32 {
        assert(row < p.cells.rows.len);
        const tech = p.libs.find(library.TECH_LIB) orelse return null;
        if (p.cells.rows.items(.lib)[row] != tech) return null;
        const m = p.techMap() orelse return null;
        const flavor = p.strings.get(p.cells.rows.items(.dir)[row]);
        const class = p.strings.get(p.cells.rows.items(.stem)[row]);
        const mr = m.find(class, flavor) orelse return null;
        const pdk = p.resolveAt(0, .none, m.cell[mr]) catch return null;
        assert(p.cells.rows.items(.lib)[pdk] != tech);
        return pdk;
    }

    /// Pins library `name` in the lockfile at its indexed hash. `E001` unknown or never
    /// indexed, `E043` the project or builtin library.
    pub fn lockLibrary(p: *Project, gpa: Allocator, name: []const u8) Error!void {
        const lib = p.libs.find(name) orelse return error.E001;
        const row = p.libs.rows.get(lib);
        assert(std.mem.eql(u8, row.name, name));
        if (row.source == .project or row.source == .builtin) return error.E043;
        const hash = row.hash orelse return error.E001;
        const h = index.hex(hash);
        try p.lock.set(
            gpa,
            .{
                .ty = "lib",
                .name = name,
                .kind = row.source.word(),
                .resolved = row.resolved orelse "",
                .hash = &h,
            },
        );
        assert(p.lock.find("lib", name) != null);
    }

    /// Returns the lockfile text (`gpa`-owned).
    pub fn writeLock(p: *const Project, gpa: Allocator) Allocator.Error![]u8 {
        assert(p.lock.rows.len < 1 << 20);
        return p.lock.write(gpa);
    }

    /// Resolves `cellref` from open document `from`. `E040` stale, `E001` unresolved.
    pub fn resolve(p: *const Project, from: DocHandle, cellref: []const u8) CodeError!u32 {
        const o = p.openRef(from) orelse return error.E040;
        assert(o.lib < p.libs.rows.len);
        return p.resolveAt(o.lib, o.dir, cellref);
    }

    /// Resolves `cellref` from indexed cell `row`.
    pub fn resolveIn(p: *const Project, row: u32, cellref: []const u8) CodeError!u32 {
        assert(row < p.cells.rows.len);
        const r = try p.resolveAt(
            p.cells.rows.items(.lib)[row],
            p.cells.rows.items(.dir)[row],
            cellref,
        );
        assert(p.cells.rows.items(.kind)[r] != .shbench);
        return r;
    }

    /// Returns the open document of indexed cell `row`.
    pub fn openHandle(p: *const Project, row: u32) ?DocHandle {
        assert(row < p.cells.rows.len);
        const c = p.cells.rows.slice();
        const lib, const dir = .{ c.items(.lib)[row], c.items(.dir)[row] };
        return p.findOpen(lib, dir, c.items(.stem)[row], c.items(.kind)[row]);
    }

    /// Returns cell `row`'s interface: the open document if open, else the indexed symbol.
    pub fn interface(p: *const Project, row: u32) ?*const Document {
        if (p.openHandle(row)) |h| if (p.doc(h)) |d| return d;
        const i = &p.cells.rows.items(.iface)[row];
        return if (i.*) |*d| d else null;
    }

    /// Resolves `cellref` written in a document of library `lib`, directory `dir`.
    pub fn resolveAt(p: *const Project, lib0: u8, dir0: Sym, cellref: []const u8) CodeError!u32 {
        assert(lib0 < p.libs.rows.len);
        var lib = lib0;
        var dir = dir0;
        const cell = switch (library.CellRef.parse(cellref) orelse return error.E001) {
            .local => |c| c,
            .lib => |l| blk: {
                if (std.mem.eql(u8, l.lib, library.TECH_LIB)) return p.resolveTech(l.cell, "core");
                const row = p.libs.find(l.lib) orelse return error.E001;
                if (row == 0) return error.E001;
                lib = row;
                dir = p.strings.find("") orelse return error.E001;
                break :blk l.cell;
            },
        };
        assert(lib < p.libs.rows.len);
        const stem = p.strings.find(cell) orelse return error.E001;
        const row = p.cells.find(lib, dir, stem, .shcomp) orelse
            p.cells.find(lib, dir, stem, .shprim) orelse return error.E001;
        assert(p.cells.rows.items(.kind)[row] != .shbench);
        return row;
    }

    /// Returns the open document of (lib, dir, stem, kind).
    pub fn findOpen(
        p: *const Project,
        lib: u8,
        dir: Sym,
        stem: Sym,
        kind: format.FileKind,
    ) ?DocHandle {
        for (p.slots.items, 0..) |s, i| {
            const o = s.open orelse continue;
            if (o.lib == lib and o.dir == dir and o.stem == stem and o.doc.kind == kind) {
                return .{ .index = @intCast(i), .generation = s.generation };
            }
        }
        assert(p.slots.items.len <= open_mod.DOCS_MAX);
        return null;
    }

    fn deriveTech(p: *Project, gpa: Allocator) Allocator.Error!void {
        const tech = p.libs.find(library.TECH_LIB) orelse return;
        p.cells.retainNotLib(gpa, tech);
        p.tech_problems.clearRetainingCapacity();
        var ta = p.tech_arena.promote(gpa);
        _ = ta.reset(.retain_capacity);
        defer p.tech_arena = ta.state;
        const m = p.techMap() orelse return;
        assert(p.tech_problems.items.len == 0);
        for (0..m.class.len) |row| try p.deriveRow(gpa, ta.allocator(), tech, m, row);
        assert(p.tech_problems.items.len <= m.class.len);
        for (p.tech_problems.items) |tp| assert(tp.why.len > 0);
    }

    fn deriveRow(
        p: *Project,
        gpa: Allocator,
        ar: Allocator,
        tech: u8,
        m: *const techmap.TechMap,
        row: usize,
    ) Allocator.Error!void {
        assert(row < m.class.len);
        const class = m.class[row];
        const flavor = m.flavor[row];
        assert(class.len > 0); // a class word, read by the format reader
        const sym = techmap.coreSymbol(class) orelse return; // a class core does not resolve yet
        switch (try p.deriveCell(gpa, ar, m, row, sym)) {
            .why => |why| try p.tech_problems.append(
                gpa,
                .{ .class = class, .flavor = flavor, .why = why },
            ),
            .built => |built| {
                var d = built;
                errdefer d.deinit(gpa);
                const text = try d.canonical(gpa);
                defer gpa.free(text);
                const dir = try p.strings.intern(gpa, flavor);
                const stem = try p.strings.intern(gpa, class);
                try p.cells.pushRow(
                    gpa,
                    .{
                        .lib = tech,
                        .dir = dir,
                        .stem = stem,
                        .kind = .shprim,
                        .hash = index.sha256(text),
                        .iface = d,
                    },
                );
            },
        }
    }

    /// Builds the tech cell of map row `row` from core symbol `sym` and the PDK cell, or says
    /// why not (text in `ar`): a missing interface, an unresolved cell, a derive failure.
    fn deriveCell(
        p: *Project,
        gpa: Allocator,
        ar: Allocator,
        m: *const techmap.TechMap,
        row: usize,
        sym: []const u8,
    ) Allocator.Error!Derived {
        assert(row < m.class.len);
        assert(techmap.coreSymbol(m.class[row]) != null);
        const core_ref = try std.fmt.allocPrint(ar, "core:{s}", .{sym});
        const core = p.resolveAt(0, .none, core_ref) catch null;
        const pdk = p.resolveAt(0, .none, m.cell[row]) catch null;
        var why: std.ArrayList(u8) = .empty;
        if (core == null) {
            try why.print(ar, "core:{s} is not indexed", .{sym});
            return .{ .why = why.items };
        }
        if (pdk == null) {
            try why.print(
                ar,
                "{s} cell `{s}` not found (is its library in schemify.lua?)",
                .{ m.pdk, m.cell[row] },
            );
            return .{ .why = why.items };
        }
        const ifaces = p.cells.rows.items(.iface);
        const ci = &ifaces[core.?];
        const pi = &ifaces[pdk.?];
        if (ci.* == null or pi.* == null) {
            try why.print(ar, "`{s}` has no readable symbol", .{m.cell[row]});
            return .{ .why = why.items };
        }
        var w2: std.ArrayList(u8) = .empty;
        defer w2.deinit(gpa);
        const origin = p.origins.take();
        const derived = techmap.derive(gpa, origin, m, row, &ci.*.?, &pi.*.?, &w2);
        const built = derived catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => {
                try why.appendSlice(ar, w2.items);
                return .{ .why = why.items };
            },
        };
        return .{ .built = built };
    }
};
