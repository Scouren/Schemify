//! The open-documents table: one row per document the session opened, with its file path, journal
//! path and change epoch.
//!
//! Columns `handle`, `path`, `journal`, `epoch`, always the same length, ≤ `doc.open.DOCS_MAX`.
//! Rows are never removed: a closed document keeps its row, so `handleOf` returns the live
//! row only. The paths are owned (`gpa`). `epoch` wraps on every commit, undo, redo,
//! reload, recovery decision and compaction (`bump`); the scene and symbol caches key on
//! it. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const DocHandle = doc.open.DocHandle;

/// The open-documents table.
pub const Docs = struct {
    handle: std.ArrayList(DocHandle) = .empty,
    path: std.ArrayList([]u8) = .empty,
    journal: std.ArrayList([]u8) = .empty,
    epoch: std.ArrayList(u32) = .empty,

    /// Frees the rows.
    pub fn deinit(d: *Docs, gpa: Allocator) void {
        assert(d.len() <= doc.open.DOCS_MAX);
        for (d.path.items, d.journal.items) |p, j| {
            gpa.free(p);
            gpa.free(j);
        }
        d.handle.deinit(gpa);
        d.path.deinit(gpa);
        d.journal.deinit(gpa);
        d.epoch.deinit(gpa);
        d.* = undefined;
    }

    /// The number of rows (live and closed).
    pub fn len(d: *const Docs) usize {
        const n = d.handle.items.len;
        assert(d.path.items.len == n);
        assert(d.journal.items.len == n);
        assert(d.epoch.items.len == n);
        return n;
    }

    /// Adds a row for `h` opened from `path` with journal `journal` (both copied).
    /// Asserts `h` has no row yet and the table is below `DOCS_MAX`.
    pub fn add(
        d: *Docs,
        gpa: Allocator,
        h: DocHandle,
        path: []const u8,
        journal: []const u8,
    ) !void {
        assert(d.row(h) == null);
        assert(d.len() < doc.open.DOCS_MAX);
        try d.handle.ensureUnusedCapacity(gpa, 1);
        try d.path.ensureUnusedCapacity(gpa, 1);
        try d.journal.ensureUnusedCapacity(gpa, 1);
        try d.epoch.ensureUnusedCapacity(gpa, 1);
        const p = try gpa.dupe(u8, path);
        errdefer gpa.free(p);
        const j = try gpa.dupe(u8, journal);
        d.handle.appendAssumeCapacity(h);
        d.path.appendAssumeCapacity(p);
        d.journal.appendAssumeCapacity(j);
        d.epoch.appendAssumeCapacity(0);
        assert(d.row(h).? == d.len() - 1);
    }

    /// The row of `h`, if the session opened it.
    pub fn row(d: *const Docs, h: DocHandle) ?usize {
        assert(d.handle.items.len <= doc.open.DOCS_MAX);
        const n = d.len();
        for (d.handle.items, 0..) |x, i| {
            if (x.eql(h)) {
                assert(i < n);
                return i;
            }
        }
        return null;
    }

    /// The live document opened from `path` (`project` says which handles are live).
    pub fn handleOf(
        d: *const Docs,
        project: *const doc.project.Project,
        path: []const u8,
    ) ?DocHandle {
        assert(d.path.items.len == d.len());
        var found: ?DocHandle = null;
        for (d.path.items, d.handle.items) |p, h| {
            if (!std.mem.eql(u8, p, path) or doc.open.doc(project, h) == null) continue;
            assert(found == null); // one open document per file
            found = h;
        }
        return found;
    }

    /// The file `h` was opened from.
    pub fn pathOf(d: *const Docs, h: DocHandle) ?[]const u8 {
        assert(d.len() <= doc.open.DOCS_MAX);
        const i = d.row(h) orelse return null;
        assert(d.path.items[i].len > 0);
        return d.path.items[i];
    }

    /// The journal file of `h`.
    pub fn journalOf(d: *const Docs, h: DocHandle) ?[]const u8 {
        assert(d.len() <= doc.open.DOCS_MAX);
        const i = d.row(h) orelse return null;
        assert(i < d.journal.items.len);
        return d.journal.items[i];
    }

    /// The file name of `h` (its path's last component), `?` when it has no row.
    pub fn name(d: *const Docs, h: DocHandle) []const u8 {
        assert(d.len() <= doc.open.DOCS_MAX);
        assert(d.path.items.len == d.handle.items.len);
        const p = d.pathOf(h) orelse return "?";
        const base = std.fs.path.basename(p);
        return if (base.len == 0) "?" else base;
    }

    /// The change epoch of `h`; 0 when it has no row.
    pub fn epochOf(d: *const Docs, h: DocHandle) u32 {
        assert(d.len() <= doc.open.DOCS_MAX);
        const i = d.row(h) orelse return 0;
        assert(i < d.epoch.items.len);
        return d.epoch.items[i];
    }

    /// Bumps `h`'s epoch (wrapping); nothing when it has no row.
    pub fn bump(d: *Docs, h: DocHandle) void {
        assert(d.len() <= doc.open.DOCS_MAX);
        const i = d.row(h) orelse return;
        const before = d.epoch.items[i];
        d.epoch.items[i] +%= 1;
        assert(d.epoch.items[i] != before);
    }
};
