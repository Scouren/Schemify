//! The window app's half of File → Export PNG: the editor queues each request (`export_cmd.Png`:
//! the world box, the pixel size, the palette); this draws the scene's canvas table with the
//! offscreen raster (the same path the agent's image tools use) and writes the PNG. The grid and
//! overlays are not drawn, only the primitives. Failure is a status line, never an error;
//! allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const lcgf_app = @import("lcgf_app");
const editor = @import("interactor/commands/editor.zig");
const platform = @import("interactor/platform/platform.zig");
const raster = @import("presenter/raster/raster.zig");

const Editor = editor.Editor;

comptime {
    assert(editor.export_cmd.PNG_MAX_PX == raster.IMAGE_MAX);
}

/// Draws every queued PNG of `e`, its texts in the window's fonts (`labels`), and writes it with
/// `io` (the pump's `exportBytes`).
pub fn pump(e: *Editor, io: std.Io, labels: lcgf_app.Labels) Allocator.Error!void {
    const q = &e.saves.pending.exports.pngs;
    assert(q.items.len <= 1 << 16);
    while (q.pop()) |job| {
        defer e.gpa.free(job.path);
        var prims = try e.scene.prims.clone(e.gpa);
        defer prims.deinit(e.gpa);
        const png = raster.cameraImage(e.gpa, &prims, .{
            .cam = job.cam,
            .w = job.w,
            .h = job.h,
            .pal = &job.pal,
            .grid = job.grid,
            .labels = labels,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try e.sayf("export: {t}", .{err});
                continue;
            },
        };
        defer e.gpa.free(png);
        try editor.export_cmd.written(e, io, job.path, png);
    }
}
