//! The files of the open documents as other programs change them: looked at every `LOOK_MS` and
//! before a save, so that none writes over the other. What came is taken in (`externalChange`):
//! the document reloads, or its unsaved edits are merged with it, and where both changed one thing
//! the person is asked whose stands. The document of a deleted file becomes an unsaved one, for it
//! is the last copy. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const format = @import("../../entity/format/format.zig");
const Seen = @import("../../entity/session/docs.zig").Seen;
const ed = @import("editor.zig");
const opening = @import("opening.zig");
const saving = @import("saving.zig");
const Editor = ed.Editor;
const DocHandle = doc.open.DocHandle;

pub const LOOK_MS = 1000;

/// Looks at the files of the open documents, once the last time is long enough ago.
pub fn look(e: *Editor, io: std.Io) Allocator.Error!void {
    if (e.now_ms -| e.saves.looked_ms < LOOK_MS) return;
    e.saves.looked_ms = e.now_ms;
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
