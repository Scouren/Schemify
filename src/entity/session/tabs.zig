//! Tabs, their hierarchy stacks and the status line.
//!
//! Tables: `tabs` (≤ `TABS_MAX`, the open tabs in order; each owns one block of `DEPTH_MAX`
//! level slots, its stack is slots `block * DEPTH_MAX + 0 .. depth`, top first) and the
//! level pool (`TABS_MAX * DEPTH_MAX` slots: document, view, instance name, camera). A
//! level slot is the key of `entity/selection`'s rows, so every write that starts a level
//! clears that slot's selection. `active < tabs.len` whenever a tab is open; a tab's stack
//! is never empty. `say` keeps the status ≤ `STATUS_MAX` bytes, cut at a char boundary.
//! Refusals (`at most 64 tabs`, `hierarchy deeper than 40`, `no tab`) are status text or an
//! error; allocation failure is the only other error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const camera = @import("../camera/camera.zig");
const selection = @import("../selection/selection.zig");
const DocHandle = doc.open.DocHandle;
const Camera = camera.Camera;
const Selection = selection.Selection;
const Work = @import("work.zig").Work;

/// Tabs open at once.
pub const TABS_MAX = 64;
/// Hierarchy levels per tab (xschem `CADMAXHIER`).
pub const DEPTH_MAX = 40;
/// Level slots in the pool.
const LEVELS_MAX = TABS_MAX * DEPTH_MAX;
/// Status line bytes.
pub const STATUS_MAX = 1 << 14;

/// Which side of a cell a level shows.
pub const View = enum(u8) { schematic, symbol };

/// A read-only text tab's contents (all strings `gpa`-owned by the table).
pub const TextView = struct {
    title: []const u8,
    path: []const u8,
    body: []const u8,
    find: []const u8 = "",
    /// Lines matching `find`, and their text.
    found: ?struct { count: u32, lines: []const u8 } = null,
};

/// One open tab.
pub const Tab = struct {
    block: u8,
    depth: u8,
    /// The docs page shows its source.
    docs_source: bool = false,
    /// The views its main area shows.
    work: Work = .{},
    text: ?TextView = null,
};

/// One hierarchy level.
pub const Level = struct {
    doc: DocHandle,
    view: View,
    /// The instance descended into; empty at the top.
    inst: []const u8 = "",
    /// Not fitted yet when null.
    cam: ?Camera = null,
};

/// The tabs, the level pool and the status line.
pub const Tabs = struct {
    tabs: std.ArrayList(Tab) = .empty,
    active: u8 = 0,
    levels: [LEVELS_MAX]Level = undefined,
    status: std.ArrayList(u8) = .empty,
    /// What the status says is a refusal or a failure (`Editor.refuse`).
    refused: bool = false,
    /// How often something was said: by it the frame knows how old the status is.
    said: u32 = 0,

    /// Frees every tab, level name and the status.
    pub fn deinit(t: *Tabs, gpa: Allocator) void {
        assert(t.tabs.items.len <= TABS_MAX);
        assert(t.status.items.len <= STATUS_MAX);
        for (t.tabs.items) |*tab| {
            for (0..tab.depth) |d| gpa.free(t.levels[slotOf(tab.block, d)].inst);
            freeText(gpa, tab.text);
        }
        t.tabs.deinit(gpa);
        t.status.deinit(gpa);
        t.* = undefined;
    }

    /// The level slot of the active tab's top of stack (the level shown), if a tab is open.
    pub fn slot(t: *const Tabs) ?u16 {
        if (t.tabs.items.len == 0) return null;
        const tab = t.tabs.items[t.active];
        assert(tab.depth >= 1);
        assert(tab.depth <= DEPTH_MAX);
        return slotOf(tab.block, tab.depth - 1);
    }

    /// The level shown, if a tab is open.
    pub fn level(t: *const Tabs) ?*const Level {
        assert(t.tabs.items.len <= TABS_MAX);
        assert(t.tabs.items.len == 0 or t.active < t.tabs.items.len);
        const s = t.slot() orelse return null;
        return &t.levels[s];
    }

    /// Tab `i`'s level shown (the top of its stack).
    pub fn shownAt(t: *const Tabs, i: usize) *const Level {
        assert(i < t.tabs.items.len);
        const tab = t.tabs.items[i];
        assert(tab.depth >= 1);
        assert(tab.depth <= DEPTH_MAX);
        return &t.levels[slotOf(tab.block, tab.depth - 1)];
    }

    /// `tab`'s level stack, top first (`tab.depth` slots of its block).
    pub fn levelsOf(t: *const Tabs, tab: Tab) []const Level {
        assert(tab.depth >= 1);
        assert(tab.depth <= DEPTH_MAX);
        const first = slotOf(tab.block, 0);
        return t.levels[first .. first + tab.depth];
    }

    /// The active tab's text view.
    pub fn textView(t: *const Tabs) ?*const TextView {
        assert(t.tabs.items.len <= TABS_MAX);
        assert(t.tabs.items.len == 0 or t.active < t.tabs.items.len);
        if (t.tabs.items.len == 0) return null;
        const tab = &t.tabs.items[t.active];
        return if (tab.text) |*v| v else null;
    }

    /// Opens a tab on `(doc, view)` and activates it: an open tab whose top is that pair is
    /// activated instead; at `TABS_MAX` the status says so. Its main area starts as the active
    /// tab's (`Work.next`). `has_docs`: the document has a doc block, so its docs page is shown.
    pub fn openTab(
        t: *Tabs,
        gpa: Allocator,
        sel: *Selection,
        d: DocHandle,
        view: View,
        has_docs: bool,
    ) !void {
        assert(t.tabs.items.len <= TABS_MAX);
        for (t.tabs.items, 0..) |tab, i| {
            const top = t.levels[slotOf(tab.block, 0)];
            if (tab.text != null) continue; // it shows its text, whatever it was opened over
            if (top.doc.eql(d) and top.view == view) {
                t.active = @intCast(i);
                return;
            }
        }
        if (t.tabs.items.len >= TABS_MAX) return t.say(gpa, "at most 64 tabs");
        const block = t.freeBlock();
        var work: Work = if (t.tabs.items.len > 0) t.tabs.items[t.active].work.next() else .{};
        if (has_docs and work.half(.docs) == null) work.toggle(.docs);
        try t.tabs.append(gpa, .{ .block = block, .depth = 1, .work = work });
        t.levels[slotOf(block, 0)] = .{ .doc = d, .view = view };
        _ = sel.clear(slotOf(block, 0));
        t.active = @intCast(t.tabs.items.len - 1);
        assert(t.levels[t.slot().?].doc.eql(d));
    }

    /// Opens `view` in a read-only text tab over a copy of the shown level (which must
    /// exist). A tab showing the same `path` gets the new text and is activated. Takes
    /// ownership of `view`'s strings (`gpa`), also when it is dropped.
    pub fn openTextTab(t: *Tabs, gpa: Allocator, sel: *Selection, view: TextView) !void {
        assert(t.tabs.items.len <= TABS_MAX);
        const shown = (t.level() orelse return freeText(gpa, view)).*;
        for (t.tabs.items, 0..) |*tab, i| {
            const old = tab.text orelse continue;
            if (!std.mem.eql(u8, old.path, view.path)) continue;
            freeText(gpa, old);
            tab.text = view;
            t.active = @intCast(i);
            return;
        }
        if (t.tabs.items.len >= TABS_MAX) {
            freeText(gpa, view);
            return t.say(gpa, "at most 64 tabs");
        }
        const inst = try gpa.dupe(u8, shown.inst);
        errdefer gpa.free(inst);
        const block = t.freeBlock();
        const work = t.tabs.items[t.active].work.next(); // for the cells opened from it
        try t.tabs.append(gpa, .{ .block = block, .depth = 1, .text = view, .work = work });
        t.levels[slotOf(block, 0)] = .{
            .doc = shown.doc,
            .view = shown.view,
            .inst = inst,
            .cam = shown.cam,
        };
        _ = sel.clear(slotOf(block, 0));
        t.active = @intCast(t.tabs.items.len - 1);
        assert(t.textView() != null);
    }

    /// Activates tab `i`; asserts it is open.
    pub fn switchTab(t: *Tabs, i: usize) void {
        assert(i < t.tabs.items.len);
        t.active = @intCast(i);
        assert(t.slot() != null);
    }

    /// Moves tab `from` to the place of tab `to`; both asserted open. The active tab stays it.
    pub fn move(t: *Tabs, from: usize, to: usize) void {
        const items = t.tabs.items;
        assert(from < items.len);
        assert(to < items.len);
        const block = items[t.active].block;
        const tab = items[from];
        if (from < to) {
            @memmove(items[from..to], items[from + 1 .. to + 1]);
        } else @memmove(items[to + 1 .. from + 1], items[to..from]);
        items[to] = tab;
        for (items, 0..) |x, i| if (x.block == block) {
            t.active = @intCast(i);
        };
        assert(items[t.active].block == block);
    }

    /// Closes the active tab (asserted open); `active` stays in range. Returns whether no
    /// tab is left, in which case the caller creates an untitled `.shcomp` and opens it.
    pub fn closeActive(t: *Tabs, gpa: Allocator) bool {
        assert(t.active < t.tabs.items.len);
        const tab = t.tabs.orderedRemove(t.active);
        for (0..tab.depth) |d| gpa.free(t.levels[slotOf(tab.block, d)].inst);
        freeText(gpa, tab.text);
        const n = t.tabs.items.len;
        t.active = @intCast(@min(t.active, n -| 1));
        assert(n == 0 or t.active < n);
        return n == 0;
    }

    /// The active tab, if one is open.
    pub fn activeTab(t: *Tabs) ?*Tab {
        assert(t.tabs.items.len <= TABS_MAX);
        assert(t.tabs.items.len == 0 or t.active < t.tabs.items.len);
        if (t.tabs.items.len == 0) return null;
        return &t.tabs.items[t.active];
    }

    /// What the active tab's main area shows; null with no tab or on a read-only text.
    pub fn area(t: *const Tabs) ?*const Work {
        assert(t.tabs.items.len <= TABS_MAX);
        if (t.tabs.items.len == 0 or t.textView() != null) return null;
        return &t.tabs.items[t.active].work;
    }

    /// Sets the shown level's camera; asserts a positive scale and a finite centre.
    pub fn setCamera(t: *Tabs, cam: Camera) void {
        assert(cam.scale > 0);
        assert(std.math.isFinite(cam.cx));
        assert(std.math.isFinite(cam.cy));
        const s = t.slot() orelse return;
        t.levels[s].cam = cam;
    }

    /// Shows `(d, view)` in the shown level and drops its selection and ends; `refit`
    /// forgets the camera. Returns whether a selection was dropped.
    pub fn show(t: *Tabs, sel: *Selection, d: DocHandle, view: View, refit: bool) bool {
        assert(t.tabs.items.len <= TABS_MAX);
        const s = t.slot() orelse return false;
        t.levels[s].doc = d;
        t.levels[s].view = view;
        if (refit) t.levels[s].cam = null;
        const had = sel.keys(s).len > 0;
        _ = sel.clear(s);
        assert(sel.keys(s).len == 0);
        return had;
    }

    /// Descends into instance `inst` of the shown level, showing `(d, view)`.
    pub fn pushLevel(
        t: *Tabs,
        gpa: Allocator,
        sel: *Selection,
        d: DocHandle,
        view: View,
        inst: []const u8,
    ) !void {
        if (t.tabs.items.len == 0) return error.NoTab;
        const tab = &t.tabs.items[t.active];
        if (tab.depth >= DEPTH_MAX) return error.TooDeep;
        const s = slotOf(tab.block, tab.depth);
        t.levels[s] = .{ .doc = d, .view = view, .inst = try gpa.dupe(u8, inst) };
        _ = sel.clear(s);
        tab.depth += 1;
        assert(tab.depth >= 2);
        assert(tab.depth <= DEPTH_MAX);
    }

    /// Returns to the level above; false at the top (or with no tab).
    pub fn popLevel(t: *Tabs, gpa: Allocator) bool {
        assert(t.tabs.items.len <= TABS_MAX);
        if (t.tabs.items.len == 0) return false;
        const tab = &t.tabs.items[t.active];
        if (tab.depth <= 1) return false;
        tab.depth -= 1;
        gpa.free(t.levels[slotOf(tab.block, tab.depth)].inst);
        assert(tab.depth >= 1);
        return true;
    }

    /// The xschem hierarchy path of the shown level: `.` then `<inst>.` per level below the
    /// top (`.x1.x2.`).
    pub fn hierPath(t: *const Tabs, out: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(t.tabs.items.len <= TABS_MAX);
        try out.writeByte('.');
        if (t.tabs.items.len == 0) return;
        const tab = t.tabs.items[t.active];
        for (1..tab.depth) |d| try out.print("{s}.", .{t.levels[slotOf(tab.block, d)].inst});
        assert(tab.depth >= 1);
    }

    /// Replaces the status with `msg`, cut to `STATUS_MAX` bytes at a char boundary.
    pub fn say(t: *Tabs, gpa: Allocator, msg: []const u8) Allocator.Error!void {
        var n = @min(msg.len, STATUS_MAX);
        while (n < msg.len and n > 0 and msg[n] & 0xc0 == 0x80) n -= 1;
        t.status.clearRetainingCapacity();
        try t.status.appendSlice(gpa, msg[0..n]);
        t.refused = false;
        t.said +%= 1;
        assert(t.status.items.len <= STATUS_MAX);
        assert(msg.len <= STATUS_MAX or n + 4 > STATUS_MAX);
    }

    /// The status, and leaves it empty (the caller owns the returned bytes).
    pub fn takeStatus(t: *Tabs, gpa: Allocator) Allocator.Error![]u8 {
        assert(t.status.items.len <= STATUS_MAX);
        const out = try t.status.toOwnedSlice(gpa);
        assert(t.status.items.len == 0);
        return out;
    }

    fn freeBlock(t: *const Tabs) u8 {
        assert(t.tabs.items.len < TABS_MAX);
        var used: u64 = 0;
        for (t.tabs.items) |tab| used |= @as(u64, 1) << @intCast(tab.block);
        const b = @ctz(~used);
        assert(b < TABS_MAX);
        return @intCast(b);
    }
};

fn slotOf(block: u8, depth: usize) u16 {
    assert(block < TABS_MAX);
    assert(depth < DEPTH_MAX);
    return @intCast(@as(usize, block) * DEPTH_MAX + depth);
}

fn freeText(gpa: Allocator, view: ?TextView) void {
    assert(@sizeOf(TextView) > 0);
    const v = view orelse return;
    gpa.free(v.title);
    gpa.free(v.path);
    gpa.free(v.body);
    gpa.free(v.find);
    if (v.found) |f| gpa.free(f.lines);
}
