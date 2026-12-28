//! The hierarchy the netlist commands read: the active tab's level stack, and the active tab's
//! cells elaborated whole in a dialect, opening every cell the elaboration asks for through the
//! editor's own project (as the simulator's start does). Needs the platform context the app lends
//! (`sim_cmd.attach`). Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const platform = @import("../platform/platform.zig");
const session_mod = @import("../../entity/session/session.zig");
const spines = @import("../spines/spines.zig");
const ed = @import("editor.zig");
const elab_step = @import("elab_step.zig");
const opening = @import("opening.zig");
const Editor = ed.Editor;
const Level = session_mod.tabs.Level;

/// The levels of the active tab, top cell first (empty with no tab).
pub fn stack(e: *const Editor) []const Level {
    const t = &e.session.tabs;
    if (t.tabs.items.len == 0) return &.{};
    return t.levelsOf(t.tabs.items[t.active]);
}

/// The hierarchy path of the shown level: `/x1/x2` (empty at the top), the instance path
/// elab and the name map use. In `a`.
pub fn levelPrefix(a: Allocator, e: *const Editor) Allocator.Error![]const u8 {
    const levels = stack(e);
    var out: std.ArrayList(u8) = .empty;
    if (levels.len > 1) for (levels[1..]) |l| {
        try out.append(a, '/');
        try out.appendSlice(a, l.inst);
    };
    assert((out.items.len == 0) == (levels.len <= 1));
    return out.items;
}

/// Opens the cells a bench reaches in the editor's own project (`Cells` of `spines.open`).
pub const Cells = struct {
    e: *Editor,
    ctx: *const platform.Context,
    a: Allocator,
    dirs: []const ?[]const u8,

    /// The opener of `e`'s project; `a` holds the library directories and the refusals.
    pub fn init(e: *Editor, ctx: *const platform.Context, a: Allocator) Allocator.Error!Cells {
        const dirs = try a.alloc(?[]const u8, e.session.lib_dir.items.len);
        for (dirs, e.session.lib_dir.items) |*o, x| o.* = x;
        return .{ .e = e, .ctx = ctx, .a = a, .dirs = dirs };
    }

    /// The project the cells open into.
    pub fn projectRef(c: *const Cells) *const doc.project.Project {
        assert(c.dirs.len == c.e.session.lib_dir.items.len);
        return &c.e.project;
    }

    /// Opens indexed cell `row`; null when open, else why not.
    pub fn openRow(c: *Cells, row: u32) Allocator.Error!?[]const u8 {
        const e = c.e;
        assert(row < e.project.cells.rows.len);
        const lib = e.project.cells.rows.items(.lib)[row];
        const rel = try spines.load.cellRelpath(c.a, &e.project, row);
        var scratch: std.heap.ArenaAllocator = .init(c.ctx.gpa);
        defer scratch.deinit();
        const lc: spines.load.Ctx = .{ .io = c.ctx.io, .gpa = c.ctx.gpa, .a = scratch.allocator() };
        const cb = switch (try spines.load.cellBytes(lc, c.dirs, &e.project, lib, rel)) {
            .ok => |x| x,
            .err => |m| return try std.fmt.allocPrint(c.a, "{s}: {s}", .{ rel, m }),
        };
        if (try opening.openBytes(e, lib, cb.path, rel, cb.bytes, null) != null) return null;
        return try std.fmt.allocPrint(c.a, "{s}: cannot open: {s}", .{ rel, e.status() });
    }
};

/// Elaborates `top` in `dialect` with the process environment, opening cells as asked.
/// The elab is the caller's (`deinit` with the platform's allocator); `a` holds the opener's
/// texts and the refusal.
pub fn elaborate(
    e: *Editor,
    a: Allocator,
    top: doc.open.DocHandle,
    dialect: elab.Dialect,
) Allocator.Error!platform.Res(elab.Elab) {
    const ctx = e.sim.ctx orelse return .{ .err = "no file access in this window" };
    var cells = try Cells.init(e, ctx, a);
    const req: elab.Request = .{ .env = e.sim.rig.env, .dialect = dialect };
    return spines.open.elaborateAll(ctx.gpa, &cells, top, req, elab_step.funcsOf(e));
}
