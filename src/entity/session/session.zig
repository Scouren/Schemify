//! The editing session's tables: the project root, one directory per library row, the
//! open-documents table, the tabs, the recovery offers waiting for the user, the untitled counter
//! and the recent files. Module root of `entity/session`.
//!
//! The project itself (`doc.project.Project`) and every file read, write and save queue are the
//! interactor's; the `Session::load`, `open_*`, `save*`, `flush_journal` and `reindex` are
//! interactor/platform work over these tables. Invariants: `lib_dir[0]` is the project library and
//! is local; `recovery` names only documents with a `docs` row. Allocation failure is the only
//! error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const DocHandle = doc.open.DocHandle;
const Problem = doc.index.Problem;

pub const docs = @import("docs.zig");
pub const tabs = @import("tabs.zig");
pub const work = @import("work.zig");
pub const recent = @import("recent.zig");
pub const Docs = docs.Docs;
pub const Tabs = tabs.Tabs;
pub const Recent = recent.Recent;
pub const View = tabs.View;

/// Library rows (`u8` row; row 0 is the project).
pub const LIBS_MAX = 256;

/// A crash-recovery offer: `records` journal records of `doc` can be replayed.
pub const Offer = struct { doc: DocHandle, records: u32 };

/// The session's tables.
pub const Session = struct {
    root: []u8,
    /// One directory per library row; null for a library that is not on disk.
    lib_dir: std.ArrayList(?[]u8) = .empty,
    docs: Docs = .{},
    tabs: Tabs = .{},
    recent: Recent = .{},
    recovery: std.ArrayList(Offer) = .empty,
    /// The files and libraries that cannot be used, which the Explorer marks (`gpa`-owned).
    problems: std.ArrayList(Problem) = .empty,
    /// The next `untitled<N>` number.
    untitled: u32 = 0,

    /// A session over the project at `root` (copied) with library directories `dirs`
    /// (copied; `dirs[0]` the project library, asserted local).
    pub fn init(gpa: Allocator, root: []const u8, dirs: []const ?[]const u8) !Session {
        assert(dirs.len >= 1);
        assert(dirs.len <= LIBS_MAX);
        assert(dirs[0] != null);
        var s: Session = .{ .root = try gpa.dupe(u8, root) };
        errdefer s.deinit(gpa);
        try s.setLibDirs(gpa, dirs);
        assert(s.lib_dir.items.len == dirs.len);
        return s;
    }

    /// Frees every table.
    pub fn deinit(s: *Session, gpa: Allocator) void {
        assert(s.lib_dir.items.len <= LIBS_MAX);
        assert(s.recovery.items.len <= doc.open.DOCS_MAX);
        s.freeLibDirs(gpa);
        s.lib_dir.deinit(gpa);
        s.docs.deinit(gpa);
        s.tabs.deinit(gpa);
        s.recent.deinit(gpa);
        s.recovery.deinit(gpa);
        s.dropProblems(gpa, null, "");
        s.problems.deinit(gpa);
        gpa.free(s.root);
        s.* = undefined;
    }

    /// Replaces the library directories (a reload re-resolves them).
    pub fn setLibDirs(s: *Session, gpa: Allocator, dirs: []const ?[]const u8) !void {
        assert(dirs.len >= 1);
        assert(dirs.len <= LIBS_MAX);
        assert(dirs[0] != null);
        s.freeLibDirs(gpa);
        s.lib_dir.clearRetainingCapacity();
        try s.lib_dir.ensureTotalCapacity(gpa, dirs.len);
        for (dirs) |d| s.lib_dir.appendAssumeCapacity(if (d) |x| try gpa.dupe(u8, x) else null);
        assert(s.lib_dir.items.len == dirs.len);
    }

    /// The project library's directory (local by construction).
    pub fn cellRoot(s: *const Session) []const u8 {
        assert(s.lib_dir.items[0] != null);
        assert(s.lib_dir.items.len >= 1);
        return s.lib_dir.items[0].?;
    }

    /// Library row `lib`'s directory, if it is on disk.
    pub fn libDir(s: *const Session, lib: u8) ?[]const u8 {
        assert(s.lib_dir.items.len >= 1);
        if (lib >= s.lib_dir.items.len) return null;
        assert(s.lib_dir.items.len <= LIBS_MAX);
        return s.lib_dir.items[lib];
    }

    /// The next untitled file name, `untitled<N>.<ext>` into `buf`. Null when the counter
    /// would overflow.
    pub fn nextUntitled(s: *Session, buf: []u8, ext: []const u8) ?[]const u8 {
        assert(buf.len > 0);
        assert(ext.len > 0);
        const n = std.math.add(u32, s.untitled, 1) catch return null;
        const name = std.fmt.bufPrint(buf, "untitled{d}.{s}", .{ n, ext }) catch return null;
        s.untitled = n;
        return name;
    }

    /// Offers the recovery of `records` journal records of `h` (replacing an older offer).
    pub fn offerRecovery(s: *Session, gpa: Allocator, h: DocHandle, records: u32) !void {
        assert(records > 0);
        assert(s.docs.row(h) != null);
        _ = s.takeOffer(h);
        try s.recovery.append(gpa, .{ .doc = h, .records = records });
    }

    /// Removes and returns `h`'s recovery offer (the user decided).
    pub fn takeOffer(s: *Session, h: DocHandle) ?Offer {
        assert(s.recovery.items.len <= s.docs.len());
        assert(s.recovery.items.len <= doc.open.DOCS_MAX);
        for (s.recovery.items, 0..) |o, i| {
            if (o.doc.eql(h)) return s.recovery.orderedRemove(i);
        }
        return null;
    }

    /// Adds what is wrong with file `x.rel` of library `x.lib` (copied).
    pub fn addProblem(s: *Session, gpa: Allocator, x: Problem) Allocator.Error!void {
        s.dropProblems(gpa, x.lib, x.rel);
        try s.problems.ensureUnusedCapacity(gpa, 1);
        const rel = try gpa.dupe(u8, x.rel);
        errdefer gpa.free(rel);
        s.problems.appendAssumeCapacity(.{
            .lib = x.lib,
            .rel = rel,
            .why = try gpa.dupe(u8, x.why),
        });
    }

    /// Forgets the problems of library `lib` (null: of all), or of its file `rel` alone.
    pub fn dropProblems(s: *Session, gpa: Allocator, lib: ?u8, rel: []const u8) void {
        var i = s.problems.items.len;
        while (i > 0) {
            i -= 1;
            const x = s.problems.items[i];
            if (lib) |l| if (x.lib != l) continue;
            if (rel.len > 0 and !std.mem.eql(u8, rel, x.rel)) continue;
            gpa.free(x.rel);
            gpa.free(x.why);
            _ = s.problems.orderedRemove(i);
        }
    }

    /// What is wrong with file `rel` of library row `lib`, or with the library (`rel` "").
    pub fn problem(s: *const Session, lib: u8, rel: []const u8) ?[]const u8 {
        for (s.problems.items) |x| {
            if (x.lib == lib and std.mem.eql(u8, x.rel, rel)) return x.why;
        }
        return null;
    }

    fn freeLibDirs(s: *Session, gpa: Allocator) void {
        assert(s.lib_dir.items.len <= LIBS_MAX);
        assert(s.lib_dir.items.len <= s.lib_dir.capacity);
        for (s.lib_dir.items) |d| if (d) |x| gpa.free(x);
    }
};

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Session);
    std.testing.refAllDecls(Tabs);
    std.testing.refAllDecls(Docs);
    std.testing.refAllDecls(Recent);
    _ = @import("session_test.zig");
}
