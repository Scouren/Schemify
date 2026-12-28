//! Which pane each dock shows, and the `layout.records` codec that keeps it across restarts.
//!
//! Table: per dock (left, right, bottom) the pane shown or last shown and whether it is shown
//! (invariant: shown ⇒ a pane), plus the panes moved away from their declared dock (≤ `MOVED_MAX`,
//! one row per pane). The declared panes (`Pane`, in declaration order) are the composed UI's,
//! passed in. Pane ids hold no `.`. Ids are `gpa`-owned. A write naming an undeclared pane, or
//! toggling a dock no pane docks in, is an error and changes nothing; a damaged file reads as the
//! default layout, field by field. The dock's UI records are the presenter's.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");

/// The layout file inside the state directory.
pub const FILE = "layout.records";
/// Divider positions kept (`UiState::MAX_SPLIT`).
pub const SPLITS_MAX = 64;
/// The largest divider position, px.
pub const SPLIT_VALUE_MAX: f32 = 16384;
/// Moved panes kept (`Panes::CAPACITY`).
pub const MOVED_MAX = 64;
/// The placeholder a pane shows while nothing fills it.
pub const NOTES = [_][2][]const u8{.{ "agent", "The agent's chat docks here." }};

/// A dock beside the canvas.
pub const Dock = enum(u2) {
    left,
    right,
    bottom,

    pub const COUNT = 3;
};

/// A declared pane: its id, title and the dock it declares.
pub const Pane = struct { id: []const u8, title: []const u8 = "", dock: Dock };

/// What a write refuses: the pane is not declared, or no pane docks in that dock.
pub const Error = error{ UnknownPane, EmptyDock } || Allocator.Error;

/// A divider position, `split.<id> <px>`.
pub const Split = struct { id: []const u8, px: f32 };

/// The docks' state.
pub const Docks = struct {
    pane: [Dock.COUNT]?[]u8 = @splat(null),
    is_shown: [Dock.COUNT]bool = @splat(false),
    moved: std.ArrayList(struct { id: []u8, dock: Dock }) = .empty,

    /// Frees the ids.
    pub fn deinit(d: *Docks, gpa: Allocator) void {
        assert(d.moved.items.len <= MOVED_MAX);
        assert(Dock.COUNT == 3);
        for (d.pane) |p| if (p) |x| gpa.free(x);
        for (d.moved.items) |m| gpa.free(m.id);
        d.moved.deinit(gpa);
        d.* = undefined;
    }

    /// The pane `dock` shows, if it is shown.
    pub fn shown(d: *const Docks, dock: Dock) ?[]const u8 {
        assert(Dock.COUNT == 3);
        const i = @backingInt(dock);
        assert(!d.is_shown[i] or d.pane[i] != null);
        return if (d.is_shown[i]) d.pane[i] else null;
    }

    /// Whether pane `id` is shown in some dock.
    pub fn isOpen(d: *const Docks, id: []const u8) bool {
        assert(id.len > 0);
        assert(d.moved.items.len <= MOVED_MAX);
        for (std.enums.values(Dock)) |dock| {
            const p = d.shown(dock) orelse continue;
            if (std.mem.eql(u8, p, id)) return true;
        }
        return false;
    }

    /// The dock pane `id` sits in: where it was moved, else where it is declared.
    pub fn dockOf(d: *const Docks, panes: []const Pane, id: []const u8) ?Dock {
        assert(id.len > 0);
        assert(d.moved.items.len <= MOVED_MAX);
        const declared = declaredDock(panes, id) orelse return null;
        for (d.moved.items) |m| if (std.mem.eql(u8, m.id, id)) return m.dock;
        return declared;
    }

    /// Shows pane `id` in its dock (replacing the pane shown there); returns the dock.
    pub fn open(d: *Docks, gpa: Allocator, panes: []const Pane, id: []const u8) Error!Dock {
        assert(id.len > 0);
        const dock = d.dockOf(panes, id) orelse return error.UnknownPane;
        const i = @backingInt(dock);
        const own = try gpa.dupe(u8, id);
        if (d.pane[i]) |old| gpa.free(old);
        d.pane[i] = own;
        d.is_shown[i] = true;
        assert(d.isOpen(own)); // `id` may have pointed into the freed slot
        return dock;
    }

    /// Hides pane `id` wherever it is shown (its dock remembers it).
    pub fn close(d: *Docks, id: []const u8) void {
        assert(id.len > 0);
        for (&d.pane, &d.is_shown) |p, *s| {
            const x = p orelse continue;
            if (std.mem.eql(u8, x, id)) s.* = false;
        }
        assert(!d.isOpen(id));
    }

    /// Hides pane `id` if it is open, else opens it; returns whether it is open now.
    pub fn toggle(d: *Docks, gpa: Allocator, panes: []const Pane, id: []const u8) Error!bool {
        assert(id.len > 0);
        if (d.isOpen(id)) {
            d.close(id);
            return false;
        }
        _ = try d.open(gpa, panes, id);
        assert(d.isOpen(id));
        return true;
    }

    /// Hides `dock`, or shows it with its last pane (if that still docks there), else the
    /// first declared pane that docks there.
    pub fn toggleDock(d: *Docks, gpa: Allocator, panes: []const Pane, dock: Dock) Error!void {
        assert(d.moved.items.len <= MOVED_MAX);
        const i = @backingInt(dock);
        if (d.is_shown[i]) {
            d.is_shown[i] = false;
            return;
        }
        var id: ?[]const u8 = null;
        if (d.pane[i]) |last| {
            if (d.dockOf(panes, last) == dock) id = last;
        }
        if (id == null) {
            for (panes) |p| {
                if (d.dockOf(panes, p.id) != dock) continue;
                id = p.id;
                break;
            }
        }
        // `open` copies the id before it frees the slot `id` may point into.
        _ = try d.open(gpa, panes, id orelse return error.EmptyDock);
        assert(d.is_shown[i]);
    }

    /// Moves pane `id` to `dock` and shows it there; a move to its declared dock clears
    /// the move.
    pub fn moveTo(
        d: *Docks,
        gpa: Allocator,
        panes: []const Pane,
        id: []const u8,
        dock: Dock,
    ) Error!void {
        const declared = declaredDock(panes, id) orelse return error.UnknownPane;
        try d.moved.ensureUnusedCapacity(gpa, 1);
        const own = try gpa.dupe(u8, id);
        errdefer gpa.free(own);
        for (&d.pane, &d.is_shown) |*p, *s| {
            const x = p.* orelse continue;
            if (!std.mem.eql(u8, x, id)) continue;
            gpa.free(x);
            p.* = null;
            s.* = false;
        }
        d.forget(gpa, id);
        if (dock != declared) {
            d.moved.appendAssumeCapacity(.{ .id = own, .dock = dock });
        } else gpa.free(own);
        assert(d.moved.items.len <= MOVED_MAX);
        const at = try d.open(gpa, panes, id);
        assert(at == dock);
    }

    /// Applies a named layout (`[left, right, bottom]` pane ids; null hides that dock).
    /// Every dock is tried; the first error is returned after.
    pub fn apply(
        d: *Docks,
        gpa: Allocator,
        panes: []const Pane,
        layout: [Dock.COUNT]?[]const u8,
    ) Error!void {
        assert(d.moved.items.len <= MOVED_MAX);
        var first: ?Error = null;
        for (std.enums.values(Dock)) |dock| {
            if (layout[@backingInt(dock)]) |p| {
                d.moveTo(gpa, panes, p, dock) catch |e| {
                    if (first == null) first = e;
                };
            } else d.is_shown[@backingInt(dock)] = false;
        }
        for (std.enums.values(Dock)) |dock| {
            assert(layout[@backingInt(dock)] != null or d.shown(dock) == null);
        }
        if (first) |e| return e;
    }

    fn forget(d: *Docks, gpa: Allocator, id: []const u8) void {
        assert(id.len > 0);
        var i: usize = 0;
        while (i < d.moved.items.len) {
            if (std.mem.eql(u8, d.moved.items[i].id, id)) {
                gpa.free(d.moved.orderedRemove(i).id);
            } else i += 1;
        }
        assert(i == d.moved.items.len);
    }
};

fn declaredDock(panes: []const Pane, id: []const u8) ?Dock {
    assert(id.len > 0);
    assert(panes.len <= MOVED_MAX);
    for (panes) |p| if (std.mem.eql(u8, p.id, id)) return p.dock;
    return null;
}
