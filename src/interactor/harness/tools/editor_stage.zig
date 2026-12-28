//! The stage port over an editor (`Ports.stage`): `editor` is
//! `@import("../../commands/editor.zig")`, passed by the caller so this module never imports it (as
//! `command.EditorDoor`). Cells are project-relative; the editor's documents are keyed by absolute
//! path under `root`. A cell the editor has not open is read here and opened in the editor before
//! it is staged. Pinned: the port points at the value.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ports = @import("ports.zig");
const NEW_CELL = @import("cell.zig").NEW_CELL;

/// Why a new design file may not be staged at project-relative `cell`: an empty, `.`, `..` or
/// `.schemify` segment, a stem that is not a cell name, a sibling of that stem with another design
/// extension (E020), a directory that does not exist. Null when the path may be created.
pub fn newPathRefusal(
    a: Allocator,
    io: std.Io,
    root: []const u8,
    cell: []const u8,
) Allocator.Error!?[]const u8 {
    assert(cell.len > 0);
    var segs = std.mem.splitScalar(u8, cell, '/');
    while (segs.next()) |seg| {
        const bad = seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..") or
            std.mem.eql(u8, seg, ".schemify") or std.mem.indexOfScalar(u8, seg, '\\') != null;
        if (bad) return try std.fmt.allocPrint(a, "{s}: a path with an empty, `.`, `..` or " ++
            "`.schemify` segment (or a `\\`) is refused", .{cell});
    }
    const stem = std.fs.path.stem(cell);
    const first = if (stem.len > 0) stem[0] else '0';
    var name_ok = std.ascii.isAlphabetic(first) or first == '_';
    for (stem) |c| name_ok = name_ok and (std.ascii.isAlphanumeric(c) or c == '_' or c == '-');
    if (!name_ok) {
        return try std.fmt.allocPrint(a, "{s}: `{s}` is not a cell name", .{ cell, stem });
    }
    const dir = std.fs.path.dirname(cell) orelse ".";
    const abs_dir = try std.fs.path.join(a, &.{ root, dir });
    var d = std.Io.Dir.cwd().openDir(io, abs_dir, .{}) catch
        return try std.fmt.allocPrint(a, "{s}: no such directory in the project", .{cell});
    defer d.close(io);
    const own = std.fs.path.extension(cell);
    for ([_][]const u8{ ".shcomp", ".shbench", ".shprim" }) |ext| {
        if (std.mem.eql(u8, own, ext)) continue;
        const sibling = try std.fmt.allocPrint(a, "{s}{s}", .{ stem, ext });
        d.access(io, sibling, .{}) catch continue;
        const taken = "{s}: E020 a {s} of that name is in the directory";
        return try std.fmt.allocPrint(a, taken, .{ cell, ext[1..] });
    }
    return null;
}

/// The text of an empty document of `cell`'s kind: a bench is its header, a cell its header and
/// its one schematic impl (`sch`, which `netlist.stage` then draws). Null for a primitive: it
/// needs a pin, a drawn record.
pub fn emptyDoc(cell: []const u8) ?[]const u8 {
    assert(cell.len > 0);
    if (std.mem.endsWith(u8, cell, ".shcomp")) return NEW_CELL;
    return if (std.mem.endsWith(u8, cell, ".shbench")) "schemify 1 shbench\n" else null;
}

pub fn EditorStage(comptime editor: type) type {
    return struct {
        e: *editor.Editor,
        reqs: *editor.apply.Reqs,
        /// The project directory, absolute.
        root: []const u8,
        /// Reads a cell the editor has not open (the editor does no I/O).
        io: std.Io,

        const Self = @This();

        pub fn port(s: *Self) ports.Stage {
            assert(std.fs.path.isAbsolute(s.root));
            return .{ .ctx = s, .run = runIt, .text = textIt, .overlay = overlayIt };
        }

        fn runIt(
            ctx: *anyopaque,
            cell: []const u8,
            ops: []const u8,
            label: []const u8,
        ) Allocator.Error!?[]const u8 {
            const s: *Self = @ptrCast(@alignCast(ctx));
            assert(cell.len > 0);
            const a = s.e.frame.allocator();
            const path = try std.fs.path.join(a, &.{ s.root, cell });
            if (s.e.session.docs.handleOf(&s.e.project, path) == null) {
                var fresh = false;
                const max: std.Io.Limit = .limited(64 << 20);
                const bytes = std.Io.Dir.cwd().readFileAlloc(s.io, path, a, max) catch |err|
                    switch (err) {
                        // A path naming no file stages a new document of its kind: an empty one in
                        // an existing directory, written on Accept.
                        error.FileNotFound => blk: {
                            fresh = true;
                            if (try newPathRefusal(a, s.io, s.root, cell)) |why| return why;
                            break :blk emptyDoc(cell) orelse
                                return try std.fmt.allocPrint(a, "{s}: {t}", .{ cell, err });
                        },
                        else => return try std.fmt.allocPrint(a, "{s}: {t}", .{ cell, err }),
                    };
                if (try editor.stage_port.open(s.e, a, path, cell, bytes)) |why| return why;
                // A new file: frame step 13 saves it once accepted, closes it when rejected.
                if (fresh) try editor.saving.markCreated(s.e, s.e.session.docs.handleOf(
                    &s.e.project,
                    path,
                ).?);
            }
            return editor.stage_port.stage(s.e, s.reqs, a, path, ops, label);
        }

        fn textIt(ctx: *anyopaque, a: Allocator, cell: []const u8) Allocator.Error!?[]const u8 {
            const s: *Self = @ptrCast(@alignCast(ctx));
            const path = try std.fs.path.join(a, &.{ s.root, cell });
            return editor.stage_port.text(s.e, a, path);
        }

        fn overlayIt(ctx: *anyopaque, a: Allocator) Allocator.Error!ports.Overlay {
            const s: *Self = @ptrCast(@alignCast(ctx));
            const cells = switch (try editor.stage_port.overlay(s.e, a)) {
                .ok => |x| x,
                .err => |why| return .{ .err = why },
            };
            const out = try a.alloc(ports.Cell, cells.len);
            for (out, cells) |*o, c| {
                const inside = std.mem.startsWith(u8, c.path, s.root) and
                    c.path.len > s.root.len and c.path[s.root.len] == '/';
                const path = if (inside) c.path[s.root.len + 1 ..] else c.path;
                o.* = .{ .path = path, .bytes = c.bytes };
            }
            return .{ .ok = out };
        }
    };
}
