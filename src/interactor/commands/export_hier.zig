//! The hierarchical PDF: one page per schematic from the active cell down, breadth first, each cell
//! once, every page that cell's scene built offscreen with the editor's symbol cache. Cells not
//! open are read here (the pump has `io`) and stay open as documents without a tab

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const exports = @import("../../entity/exports/exports.zig");
const scene = @import("../../entity/scene/scene.zig");
const ed = @import("editor.zig");
const canvas_ops = @import("canvas_ops.zig");
const opening = @import("opening.zig");
const Editor = ed.Editor;
const DocHandle = doc.open.DocHandle;

/// Cells one hierarchical export reaches at most.
pub const CELLS_MAX = 256;

/// The document of indexed cell `row`, read with `io` when it is not open; null (said) when
/// its file cannot be read or does not open.
fn openCell(e: *Editor, io: std.Io, row: u32) Allocator.Error!?DocHandle {
    assert(row < e.project.cells.rows.len);
    if (e.project.openHandle(row)) |h| return h;
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const f = try opening.cellFile(e, arena.allocator(), row);
    const bytes = if (f.path) |p|
        std.Io.Dir.cwd().readFileAlloc(io, p, e.gpa, .limited(opening.READ_MAX)) catch |err| {
            try e.sayf("export: {s}: {t}", .{ p, err });
            return null;
        }
    else if (doc.core_lib.coreFile(stemOf(f.rel))) |b|
        try e.gpa.dupe(u8, b)
    else
        return null;
    defer e.gpa.free(bytes);
    const at = f.path orelse try std.fs.path.join(arena.allocator(), &.{ "<builtin>/core", f.rel });
    return opening.openBytes(e, f.lib, at, f.rel, bytes, null);
}

fn stemOf(rel: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, rel, '.')) |i| rel[0..i] else rel;
}

/// `top` and the schematics below it, each once, top first.
fn docs(e: *Editor, io: std.Io, a: Allocator, top: DocHandle) Allocator.Error![]DocHandle {
    var out: std.ArrayList(DocHandle) = .empty;
    try out.append(a, top);
    var i: usize = 0;
    while (i < out.items.len and out.items.len < CELLS_MAX) : (i += 1) { // bound: CELLS_MAX
        const from = out.items[i];
        const d = e.project.doc(from) orelse continue;
        // Copies: opening a cell may move the project's tables.
        const refs = try a.alloc([]const u8, d.instances.len);
        for (refs, d.instances.items(.cell)) |*r, c| r.* = try a.dupe(u8, d.strings.get(c));
        std.mem.sort([]const u8, refs, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        for (refs, 0..) |r, k| {
            if (k > 0 and std.mem.eql(u8, refs[k - 1], r)) continue;
            const row = e.project.resolve(from, r) catch continue;
            if (e.project.cells.rows.items(.kind)[row] != .shcomp) continue;
            const child = try openCell(e, io, row) orelse continue;
            var seen = false;
            for (out.items) |o| seen = seen or o.eql(child);
            if (!seen and out.items.len < CELLS_MAX) try out.append(a, child);
        }
    }
    assert(out.items[0].eql(top));
    return out.items;
}

/// The PDF of the hierarchy of `top`, one page per drawn schematic; null (said) when nothing
/// is drawn. `a`-owned.
pub fn pdf(
    e: *Editor,
    io: std.Io,
    a: Allocator,
    top: DocHandle,
    look: exports.Look,
    page: exports.Page,
) Allocator.Error!?[]u8 {
    const list = try docs(e, io, a, top);
    assert(list.len > 0);
    const scenes = try a.alloc(scene.Scene, list.len);
    var built: usize = 0;
    defer for (scenes[0..built]) |*s| s.deinit(e.gpa);
    var pages: std.ArrayList(exports.Drawing) = .empty;
    for (list, scenes) |h, *sc| {
        sc.* = .{};
        built += 1;
        try canvas_ops.refreshSymbols(e, h);
        const src: scene.Src = .{
            .project = &e.project,
            .h = h,
            .syms = &e.syms,
            .epoch = e.generation,
            .look = canvas_ops.look(e),
        };
        try scene.build(sc, e.gpa, src, .schematic);
        const b = exports.bounds(&sc.prims) orelse continue;
        try pages.append(a, .{ .prims = &sc.prims, .bounds = exports.padded(b, 10 * scene.UNIT) });
    }
    if (pages.items.len == 0) {
        try e.say("export: nothing to export");
        return null;
    }
    return try exports.pdf(a, pages.items, look, page);
}
