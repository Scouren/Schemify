//! Frame steps 15 and 16: the active document's elab state, and its findings as the `Checks` table
//! a pane reads.
//!
//! The state is rebuilt whole whenever the active document, or any document's edit count
//! (`Editor.generation`), moved since it was built. ponytail: `CellState.applyEdits` can take the
//! frame's ops alone; feed it `apply.zig`'s outcomes when a whole rebuild shows. One state is kept:
//! switching documents rebuilds.
//!
//! Where the diagnostics live (for the Checks pane): `e.elab.checks` (`elab.Checks`):
//! columns `code`, `object`, `cell`, `path`, `param`, `detail`, `epoch` bumped on every
//! rebuild, `pass`, `doc`. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const ed = @import("editor.zig");
const Editor = ed.Editor;
const DocHandle = doc.open.DocHandle;

/// What the elab owner keeps: the active document's state, what it was built from, and
/// the findings table.
pub const Elab = struct {
    cell: ?elab.CellState = null,
    /// The document and `Editor.generation` the state was built at.
    key: ?struct { DocHandle, u32 } = null,
    passes: elab.Passes = .{},
    checks: elab.Checks = .{},

    /// Frees the state and the table.
    pub fn deinit(s: *Elab, gpa: Allocator) void {
        if (s.cell) |*c| c.deinit(gpa);
        s.checks.deinit(gpa);
        s.* = undefined;
    }

    /// The active document's state, when it is current.
    pub fn current(s: *const Elab, e: *const Editor) ?*const elab.CellState {
        const h, _ = e.active() orelse return null;
        const k = s.key orelse return null;
        if (!k[0].eql(h) or k[1] != e.generation) return null;
        return if (s.cell) |*c| c else null;
    }
};

/// Steps 15 and 16: brings the state and the findings up to the active document. Returns
/// whether the findings changed (the Checks pane recomposes).
pub fn step(e: *Editor) Allocator.Error!bool {
    const s = &e.elab;
    const h, _ = e.active() orelse return drop(e);
    const d = e.project.doc(h) orelse return drop(e);
    if (d.kind != .shcomp and d.kind != .shprim and d.kind != .shbench) return drop(e);
    if (s.current(e) != null) return false;
    if (s.cell) |*c| c.deinit(e.gpa);
    s.cell = try elab.CellState.build(e.gpa, .{
        .project = &e.project,
        .h = h,
        .funcs = funcsOf(e),
        .passes = &s.passes,
    });
    s.key = .{ h, e.generation };
    const c = if (s.cell) |*x| x else return drop(e);
    if (!s.checks.stale(h, c)) return false;
    try s.checks.rebuild(e.gpa, h, c);
    e.flags.ui_stale = true;
    assert(s.checks.pass == c.pass);
    return true;
}

/// No document to check: the state and the findings go.
fn drop(e: *Editor) bool {
    const s = &e.elab;
    if (s.cell) |*c| c.deinit(e.gpa);
    s.cell = null;
    s.key = null;
    const had = s.checks.len() > 0;
    s.checks.clear(e.gpa);
    if (had) e.flags.ui_stale = true;
    assert(s.cell == null);
    return had;
}

/// The plugin host's function registry (`gmid.*` and package functions), or none before the
/// app attached a host.
pub fn funcsOf(e: *const Editor) elab.Funcs {
    return if (e.host) |hp| hp.funcs else elab.no_funcs;
}
