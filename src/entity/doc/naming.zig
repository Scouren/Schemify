//! The name of an open document: whether it has one of its own yet, another one, and going on under
//! another (Save as). Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const open_mod = @import("open.zig");
const sidecar = @import("sidecar.zig");
const Project = @import("project.zig").Project;
const DocHandle = open_mod.DocHandle;

/// Whether no file ever held `h`, nor a journal: its name is free to change.
pub fn isNew(p: *const Project, h: DocHandle) bool {
    const o = p.openRef(h) orelse return false;
    return o.disk.len == 0 and !o.journal.started;
}

/// Document `h` goes on as one no file holds yet, with its text and its history: Save as gives it
/// another name.
pub fn detach(p: *Project, gpa: Allocator, h: DocHandle) Allocator.Error!void {
    const o = p.openRef(h).?;
    assert(!open_mod.refused(o));
    o.journal.deinit(gpa);
    o.journal = .{};
    gpa.free(o.disk);
    o.disk = &.{};
    sidecar.rehash(o);
    o.saved_depth = null;
    assert(isNew(p, h));
}

/// Gives document `h` the name `relpath` in library row `lib`.
pub fn rename(
    p: *Project,
    gpa: Allocator,
    h: DocHandle,
    lib: u8,
    relpath: []const u8,
) Allocator.Error!void {
    assert(relpath.len > 0);
    const o = p.openRef(h).?;
    o.lib = lib;
    o.dir = try p.strings.intern(gpa, std.fs.path.dirname(relpath) orelse "");
    o.stem = try p.strings.intern(gpa, std.fs.path.stem(relpath));
}
