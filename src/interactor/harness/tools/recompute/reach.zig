//! The cell files a cell or bench reaches, read from their text: every `inst` row's reference
//! followed to its file (`./cell` beside the file, `lib:cell` in the manifest's `path`
//! library), whatever config picks it. A superset of what one elaboration opens, at the cost
//! of reading each file once: what a verdict binds and what makes a run stale. A kit file or
//! one outside the project is not followed (`Rc.read` refuses it), nor are `core:` and `tech:`.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in an arena

const std = @import("std");
const assert = std.debug.assert;
const doc = @import("../../../../entity/doc/doc.zig");
const platform = @import("../../../platform/platform.zig");
const Rc = @import("recompute.zig").Rc;
const format = @import("../../../../entity/format/format.zig");
const project_file = @import("../../../spines/project_file.zig");

/// Cell files one closure holds.
const FILES_MAX: usize = 1 << 12;

/// A reached file: its project-relative path and bytes.
pub const File = struct { rel: []const u8, bytes: []const u8 };

/// The manifest's cell directories, project-relative: `(name, dir)`, the project's own first
/// (name ""). Libraries elsewhere are left out.
pub fn libs(rc: *const Rc) ![]const [2][]const u8 {
    const a = rc.a;
    const lua = try rc.text(project_file.FILE);
    var text = try rc.text(project_file.OLD);
    if (lua.len > 0) switch (try project_file.records(a, project_file.FILE, lua)) {
        .ok => |t| text = t,
        .err => return &.{.{ "", "." }},
    };
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    const bytes: ?[]const u8 = if (text.len > 0) text else null;
    const m = doc.library.parseManifest(a, bytes, &diags) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{.{ "", "." }},
    };
    var out: std.ArrayList([2][]const u8) = .empty;
    const root = m.rest.root orelse ".";
    if (std.fs.path.isAbsolute(root)) return &.{.{ "", "." }};
    try out.append(a, .{ "", root });
    const rows = m.libs.rows.slice();
    for (rows.items(.name), rows.items(.source), rows.items(.subdir)) |name, source, sub| {
        if (source != .path or std.fs.path.isAbsolute(source.path)) continue;
        const home = if (doc.paths.besideManifest(source.path)) "." else root;
        const dir = try std.fs.path.join(a, &.{ home, source.path, sub orelse "." });
        try out.append(a, .{ name, dir });
    }
    assert(out.items.len >= 1);
    return out.items;
}

/// The directory and cell name of `ref` in file `rel`; null for a library that is not followed.
pub fn dirOf(
    dirs: []const [2][]const u8,
    rel: []const u8,
    ref: doc.library.CellRef,
) ?[2][]const u8 {
    assert(rel.len > 0);
    switch (ref) {
        .local => |c| return .{ std.fs.path.dirname(rel) orelse ".", c },
        .lib => |x| for (dirs) |d| {
            if (d[0].len > 0 and std.mem.eql(u8, d[0], x.lib)) return .{ d[1], x.cell };
        } else return null,
    }
}

/// `from` and every cell file it reaches, in the order found; a file that does not read is
/// left out.
pub fn files(rc: *const Rc, from: []const u8) ![]const File {
    assert(from.len > 0);
    const a = rc.a;
    const dirs = try libs(rc);
    var out: std.ArrayList(File) = .empty;
    var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
    try seen.put(a, try platform.paths.normal(a, from), {});
    var i: usize = 0;
    // Bounded by FILES_MAX: each pass reads one path, and a path is added once.
    while (i < seen.count() and i < FILES_MAX) : (i += 1) {
        const rel = seen.keys()[i];
        const bytes = switch (try rc.read(rel)) {
            .ok => |b| b,
            .err => continue,
        };
        try out.append(a, .{ .rel = rel, .bytes = bytes });
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |l| {
            if (!std.mem.startsWith(u8, l, "inst ")) continue;
            var w = std.mem.tokenizeAny(u8, l[5..], " \t\r");
            _ = w.next();
            const ref = doc.library.CellRef.parse(w.next() orelse continue) orelse continue;
            const dir, const cell = dirOf(dirs, rel, ref) orelse continue;
            for ([_][]const u8{ "shcomp", "shprim" }) |ext| {
                const p = try std.fmt.allocPrint(a, "{s}/{s}.{s}", .{ dir, cell, ext });
                try seen.put(a, try platform.paths.normal(a, p), {});
            }
        }
    }
    return out.items;
}

/// The newest modification time of `from` and the cell files it reaches; null when none is
/// there.
pub fn newest(rc: *const Rc, from: []const u8) !?i96 {
    var last: ?i96 = null;
    for (try files(rc, from)) |f| {
        const t = try rc.mtime(f.rel) orelse continue;
        if (last == null or t > last.?) last = t;
    }
    return last;
}
