//! The selection's marks on the canvas. Remade only when the selection, the scene, the document or
//! the colour moved; an idle frame costs one hash of the selected keys.
//!
//! Not drawn here: selected texts' outlines and the move, place and wire previews
//! (`gesture_preview.zig`), the rubber band (`presenter_canvas.overlay`).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const canvas = @import("entity/canvas/canvas.zig");
const scene = @import("entity/scene/scene.zig");
const editor = @import("interactor/commands/editor.zig");

/// The marks of one editor's selection and what they were built from.
pub const SelMarks = struct {
    marks: canvas.Marks = .{},
    /// Hash of (scene generation, document generation, colour, selected keys) at the build.
    built: u64 = 0,
    ready: bool = false,

    /// Frees the table.
    pub fn deinit(s: *SelMarks, gpa: Allocator) void {
        s.marks.deinit(gpa);
        s.* = .{};
    }

    /// Brings the marks up to date with `e`'s selection in `color`; a rebuilt table is stamped
    /// into `epochs` (the presenter follows its log).
    pub fn refresh(s: *SelMarks, e: *editor.Editor, color: u32, epochs: *u64) Allocator.Error!void {
        if (e.scene.built == null) return;
        const keys = e.selected();
        var h: std.hash.Wyhash = .init(0);
        h.update(std.mem.asBytes(&e.scene.generation));
        h.update(std.mem.asBytes(&e.generation));
        h.update(std.mem.asBytes(&color));
        h.update(std.mem.sliceAsBytes(keys));
        const now = h.final();
        if (s.ready and now == s.built) return;
        var a: std.heap.ArenaAllocator = .init(e.gpa);
        defer a.deinit();
        var objs: std.ArrayList(u32) = .empty;
        for (keys) |k| if (e.scene.find(k)) |o| try objs.append(a.allocator(), o);
        var sel: scene.Selected = .{};
        defer sel.deinit(e.gpa);
        try sel.set(e.gpa, e.scene.objs.len(), objs.items);
        var rows: std.ArrayList(scene.select.PrimRow) = .empty;
        defer rows.deinit(e.gpa);
        try scene.selectedPrims(&e.scene, e.gpa, &sel, &rows);
        try scene.marks(e.gpa, rows.items, color, &s.marks);
        s.marks.stamp(epochs);
        s.built = now;
        s.ready = true;
        assert(s.marks.rows.len <= rows.items.len);
    }
};
