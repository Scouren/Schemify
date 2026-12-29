//! The files of the project as other programs change them. The open documents' are looked at every
//! `LOOK_MS` and before a save, so that none writes over the other. What came is taken in
//! (`externalChange`): the document reloads, or its unsaved edits are merged with it, and where
//! both changed one thing the person is asked whose stands. The document of a deleted file becomes
//! an unsaved one, for it is the last copy. A library is indexed again when a cell came to one of
//! its folders, went or became another (`watch`), so the Explorer and the choosers list what is
//! there. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const format = @import("../../entity/format/format.zig");
const Seen = @import("../../entity/session/docs.zig").Seen;
const ed = @import("editor.zig");
const opening = @import("opening.zig");
const saving = @import("saving.zig");
const platform = @import("../platform/platform.zig");
const spines = @import("../spines/spines.zig");
const Editor = ed.Editor;
const DocHandle = doc.open.DocHandle;

pub const LOOK_MS = 1000;

/// A folder of library row `lib` (`path` `gpa`-owned) as it was last: when an entry of it came or
/// went, and what cells and folders it held (`holds`).
pub const Folder = struct { lib: u8, path: []u8, ns: i96, sum: u64 };

/// Looks at the libraries' folders and the files of the open documents, once the last time is long
/// enough ago.
pub fn look(e: *Editor, io: std.Io) Allocator.Error!void {
    if (e.now_ms -| e.saves.looked_ms < LOOK_MS) return;
    e.saves.looked_ms = e.now_ms;
    try lookAtFolders(e, io);
    for (e.session.docs.handle.items, 0..) |h, i| {
        const o = e.project.openRef(h) orelse continue; // closed
        if (o.disk.len == 0 or o.conflict != null or e.saves.isSaving(h)) continue;
        const path = e.session.docs.path.items[i];
        if (path[0] != '/') continue; // the binary's own
        const seen = &e.session.docs.seen.items[i];
        const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| {
            if (err != error.FileNotFound or seen.gone) continue;
            seen.* = .{ .gone = true };
            e.project.fileGone(h);
            e.changed(h);
            try e.sayf("{s} was deleted on disk: Ctrl+S writes it again", .{
                e.session.docs.name(h),
            });
            continue;
        };
        const now: Seen = .{ .ns = st.mtime.nanoseconds, .size = st.size };
        if (std.meta.eql(seen.*, now)) continue;
        seen.* = now;
        const bytes = try read(e, io, path) orelse continue;
        defer e.gpa.free(bytes);
        if (!std.mem.eql(u8, bytes, o.disk)) _ = try take(e, h, bytes);
    }
}

// ponytail: a cell written over in place, in no editor that makes a temporary file beside it, is
// seen with the next change of its folder; a look at every file would find it at a cost per cell.
fn lookAtFolders(e: *Editor, io: std.Io) Allocator.Error!void {
    var any = false;
    for (e.saves.folders.items) |*f| {
        const ns = changedAt(io, f.path);
        const bad = for (e.session.problems.items) |x| {
            if (x.lib == f.lib and x.rel.len > 0) break true; // somebody may be mending it
        } else false;
        if (ns == f.ns and !bad) continue;
        f.ns = ns; // a save of an open document does this too, and leaves the sum
        const sum = try holds(e, io, f.path);
        if (sum == f.sum) continue;
        try saving.reindex(e, f.lib);
        any = true;
    }
    if (any) try watch(e, io); // there may be other folders now; the index reads after it
}

/// Notes the folders of every library as they are. Call it after the libraries' own folders
/// changed; what changes from here on is noticed.
pub fn watch(e: *Editor, io: std.Io) Allocator.Error!void {
    e.saves.dropFolders(e.gpa);
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for (e.session.lib_dir.items, 0..) |d, lib| {
        var all: std.ArrayList([]const u8) = .empty;
        const dir = try platform.paths.normal(a, d orelse continue);
        try platform.fs.listFolders(io, a, dir, try nested(a, e, dir), &all);
        try e.saves.folders.ensureUnusedCapacity(e.gpa, all.items.len);
        for (all.items) |path| {
            const ns = changedAt(io, path);
            const sum = try holds(e, io, path);
            const own = try e.gpa.dupe(u8, path);
            e.saves.folders.appendAssumeCapacity(.{
                .lib = @intCast(lib),
                .path = own,
                .ns = ns,
                .sum = sum,
            });
        }
    }
}

/// The folders of the other libraries, which the library in `dir` leaves to them.
pub fn nested(a: Allocator, e: *const Editor, dir: []const u8) Allocator.Error![]const []const u8 {
    const dirs = e.session.lib_dir.items;
    var out: std.ArrayList([]const u8) = try .initCapacity(a, dirs.len);
    for (dirs[1..]) |d| {
        const other = try platform.paths.normal(a, d orelse continue);
        if (!std.mem.eql(u8, other, dir)) out.appendAssumeCapacity(other);
    }
    return out.items;
}

/// When an entry of folder `path` came or went; 0: it is gone.
fn changedAt(io: std.Io, path: []const u8) i96 {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return 0;
    return st.mtime.nanoseconds;
}

/// A hash of the cells and folders in `dir`: their names, and of a cell no document is open of also
/// its size and time.
fn holds(e: *const Editor, io: std.Io, dir: []const u8) Allocator.Error!u64 {
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var h: std.hash.Wyhash = .init(0);
    for (try platform.fs.children(io, a, dir)) |name| {
        const path = try std.fs.path.join(a, &.{ dir, name });
        const cell = spines.load.isCellFile(name);
        if (!cell and (name[0] == '.' or !platform.fs.isDir(io, path))) continue;
        h.update(name);
        h.update("/");
        if (!cell or e.session.docs.handleOf(&e.project, path) != null) continue;
        const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch continue; // a link to nowhere
        h.update(std.mem.asBytes(&st.mtime.nanoseconds));
        h.update(std.mem.asBytes(&st.size));
    }
    return h.final();
}

/// Before document `h` is written to `path`: why it may not be, since another program wrote the
/// file; what it wrote is in the document then. Null: nobody did, or the file is gone.
pub fn newer(e: *Editor, io: std.Io, h: DocHandle, path: []const u8) Allocator.Error!?[]const u8 {
    const o = e.project.openRef(h) orelse return null;
    const bytes = try read(e, io, path) orelse return null;
    defer e.gpa.free(bytes);
    if (std.mem.eql(u8, bytes, o.disk)) return null;
    return switch (try take(e, h, bytes)) {
        .unreadable => "another program wrote it, and what it wrote does not parse",
        .conflict => "another program changed the same things",
        else => "another program changed it: its changes are in, look and save again",
    };
}

fn read(e: *Editor, io: std.Io, path: []const u8) Allocator.Error!?[]u8 {
    const max: std.Io.Limit = .limited(opening.READ_MAX);
    return std.Io.Dir.cwd().readFileAlloc(io, path, e.gpa, max) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// The file of `h` holds `bytes`: takes them in and says what came of it.
pub fn take(e: *Editor, h: DocHandle, bytes: []const u8) Allocator.Error!doc.sync.External {
    assert(e.project.doc(h) != null);
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(e.gpa);
    const name = e.session.docs.name(h);
    const r = e.project.externalChange(e.gpa, arena.allocator(), h, bytes, &diags) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |c| {
                try e.sayf("{s}: {s}", .{ name, doc.Code.fromError(c).meaning() });
                return .unreadable;
            },
        };
    switch (r) {
        .unchanged => try e.sayf("{s} is as it is on disk", .{name}),
        .unreadable => try e.sayf("{s} changed on disk to what does not parse", .{name}),
        .reloaded => try e.sayf("reloaded {s}", .{name}),
        .merged => try e.sayf("{s} changed on disk: merged with your edits", .{name}),
        .conflict => |n| try e.session.offerRecovery(e.gpa, h, n),
    }
    if (r == .unchanged or r == .unreadable) return r;
    e.changed(h);
    if (r != .conflict) try saving.flushJournal(e, h);
    return r;
}

/// The person's answer where both changed one thing: their edits stand, or the file's do.
pub fn settle(e: *Editor, h: DocHandle, mine: bool) Allocator.Error!void {
    const blocks = e.project.conflicts(h) orelse return;
    const all = try e.gpa.alloc(doc.sync.Choice, blocks.len);
    defer e.gpa.free(all);
    @memset(all, if (mine) .ours else .theirs);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(e.gpa);
    const name = e.session.docs.name(h);
    _ = e.project.resolveConflicts(e.gpa, h, all, &diags) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return e.sayf("{s}: not merged ({t})", .{ name, err }),
    };
    e.changed(h);
    try saving.flushJournal(e, h);
    try e.sayf("{s}: merged, {s}", .{
        name, if (mine) "your edits stand" else "the file's changes stand",
    });
}
