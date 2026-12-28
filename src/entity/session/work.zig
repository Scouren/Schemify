//! What the main area of a tab shows: one view of its cell, or two beside or above each other. Pure
//! rules over one small value; nothing fails.
//!
//! `panes` is by place: the left or upper half first. No view is in both halves. A half is
//! named by its place, and `keys` is the one the person last pressed in: what it shows takes the
//! keys, and a command without a place acts on it.

const std = @import("std");
const assert = std.debug.assert;

/// A view of the cell. `canvas` is its schematic or its symbol, as the level says (`Level.view`).
pub const Pane = enum(u8) { canvas, layout, docs, settings };

/// Where a view opens beside another one.
pub const Side = enum(u8) {
    right,
    left,
    top,
    bottom,

    /// Whether the halves lie above each other.
    fn stacks(s: Side) bool {
        return s == .top or s == .bottom;
    }

    /// The place of what opens there.
    fn place(s: Side) u1 {
        return @intFromBool(s == .right or s == .bottom);
    }
};

/// What one tab's main area shows.
pub const Work = struct {
    panes: [2]Pane = .{ .canvas, .docs },
    /// Both halves are in use; else the first is the whole area, and the second means nothing.
    two: bool = false,
    /// The halves lie above each other.
    stacked: bool = false,
    /// The half with the keyboard.
    keys: u1 = 0,

    /// The panes on screen, by place.
    pub fn shown(w: *const Work) []const Pane {
        assert(w.two or w.keys == 0);
        assert(!w.two or w.panes[0] != w.panes[1]);
        return w.panes[0 .. 1 + @as(usize, @intFromBool(w.two))];
    }

    /// The half that shows `p`.
    pub fn half(w: *const Work, p: Pane) ?u1 {
        const i = std.mem.indexOfScalar(Pane, w.shown(), p) orelse return null;
        return @intCast(i);
    }

    /// The pane with the keyboard.
    pub fn front(w: *const Work) Pane {
        return w.shown()[w.keys];
    }

    /// Shows `p` in the half with the keyboard. When the other half has it, the two change
    /// places.
    pub fn open(w: *Work, p: Pane) void {
        if (w.half(p)) |h| {
            if (h != w.keys) std.mem.swap(Pane, &w.panes[0], &w.panes[1]);
        } else w.panes[w.keys] = p;
        assert(w.front() == p);
    }

    /// Shows `p` at side `s` of what the half with the keyboard shows; the other half goes. When
    /// `p` is what that half shows, it moves to `s` and the other one stays. False when there is
    /// nothing `p` could stand beside. The pane that stays keeps the keyboard.
    pub fn beside(w: *Work, p: Pane, s: Side) bool {
        const front_pane = w.front();
        if (front_pane == p and !w.two) return false;
        const keep = if (front_pane == p) w.panes[~w.keys] else front_pane;
        w.panes[s.place()] = p;
        w.panes[~s.place()] = keep;
        w.two = true;
        w.stacked = s.stacks();
        w.keys = if (front_pane == p) s.place() else ~s.place();
        assert(w.half(p).? == s.place());
        return true;
    }

    /// Closes the half with the keyboard: the other one is the whole area. The only view goes
    /// back to the canvas.
    pub fn close(w: *Work) void {
        const stays: Pane = if (w.two) w.panes[~w.keys] else .canvas;
        w.* = .{ .panes = .{ stays, if (stays == .docs) .canvas else .docs } };
        assert(w.shown().len == 1);
    }

    /// The two halves change places; the keyboard stays with its view.
    pub fn swap(w: *Work) void {
        if (!w.two) return;
        std.mem.swap(Pane, &w.panes[0], &w.panes[1]);
        w.keys = ~w.keys;
        assert(w.two);
    }

    /// Closes `p` when it is on screen, else opens it at the right of the canvas, or in the half
    /// that has none (`view.docs`, `view.cell`).
    pub fn toggle(w: *Work, p: Pane) void {
        assert(p != .canvas);
        const before = w.keys;
        if (w.half(p)) |h| {
            w.keys = h;
            w.close();
            return;
        }
        if (!w.two) {
            _ = w.beside(p, .right);
            return;
        }
        w.panes[if (w.half(.canvas)) |h| ~h else ~before] = p;
        assert(w.half(p) != null);
    }

    /// What a tab opened from this one starts with: the same halves when the canvas is one of
    /// them, else the canvas alone.
    pub fn next(w: *const Work) Work {
        const h = w.half(.canvas) orelse return .{};
        var out = w.*;
        out.keys = h;
        assert(out.front() == .canvas);
        return out;
    }
};

const t = std.testing;

fn expectWork(w: *const Work, panes: []const Pane, stacked: bool, keys: u1) !void {
    try t.expectEqualSlices(Pane, panes, w.shown());
    try t.expectEqual(stacked, w.stacked);
    try t.expectEqual(keys, w.keys);
}

test "a click shows a view in its half, and two halves change places" {
    var w: Work = .{};
    w.open(.layout);
    try expectWork(&w, &.{.layout}, false, 0);
    w.open(.canvas);
    try t.expect(w.beside(.layout, .right));
    try expectWork(&w, &.{ .canvas, .layout }, false, 0); // the canvas keeps the keyboard
    w.open(.layout); // the other half has it
    try expectWork(&w, &.{ .layout, .canvas }, false, 0);
    w.open(.docs);
    try expectWork(&w, &.{ .docs, .canvas }, false, 0);
}

test "a right click opens at each side, moves what its half shows, and replaces the other half" {
    const places = [_]struct { Side, [2]Pane, bool, u1 }{
        .{ .right, .{ .canvas, .layout }, false, 0 },
        .{ .left, .{ .layout, .canvas }, false, 1 },
        .{ .bottom, .{ .canvas, .layout }, true, 0 },
        .{ .top, .{ .layout, .canvas }, true, 1 },
    };
    for (places) |p| {
        var w: Work = .{};
        try t.expect(w.beside(.layout, p[0]));
        try expectWork(&w, &p[1], p[2], p[3]);
        try t.expect(w.beside(.docs, .right)); // the layout's half goes
        try expectWork(&w, &.{ .canvas, .docs }, false, 0);
        try t.expect(w.beside(.canvas, .right)); // its own view: it moves there
        try expectWork(&w, &.{ .docs, .canvas }, false, 1);
    }
    var alone: Work = .{};
    try t.expect(!alone.beside(.canvas, .left)); // nothing to stand beside
    try expectWork(&alone, &.{.canvas}, false, 0);
}

test "close, swap and the toggles of the second half" {
    var w: Work = .{};
    w.toggle(.docs);
    try expectWork(&w, &.{ .canvas, .docs }, false, 0);
    w.toggle(.settings); // the docs' half is it now
    try expectWork(&w, &.{ .canvas, .settings }, false, 0);
    w.swap();
    try expectWork(&w, &.{ .settings, .canvas }, false, 1);
    w.close(); // the half with the keyboard
    try expectWork(&w, &.{.settings}, false, 0);
    w.swap();
    try expectWork(&w, &.{.settings}, false, 0);
    w.toggle(.settings); // the only view: back to the canvas
    try expectWork(&w, &.{.canvas}, false, 0);
    w.open(.docs);
    w.close();
    try expectWork(&w, &.{.canvas}, false, 0);
}

test "a new tab takes the halves over when the canvas is one of them" {
    var w: Work = .{};
    _ = w.beside(.layout, .left);
    w.keys = 0;
    const n = w.next();
    try expectWork(&n, &.{ .layout, .canvas }, false, 1);
    w.open(.docs);
    w.keys = 1;
    w.open(.settings);
    try t.expectEqual(Work{}, w.next());
}

test "every sequence of clicks keeps two different views and a keyboard" {
    var r: std.Random.DefaultPrng = .init(11);
    var w: Work = .{};
    for (0..20_000) |_| {
        const p = r.random().enumValue(Pane);
        switch (r.random().uintLessThan(u8, 6)) {
            0 => w.open(p),
            1 => _ = w.beside(p, r.random().enumValue(Side)),
            2 => w.close(),
            3 => w.swap(),
            4 => if (p != .canvas) w.toggle(p),
            else => if (w.two) {
                w.keys = ~w.keys;
            },
        }
        try t.expect(w.shown().len >= 1); // its asserts hold too
        _ = w.front();
    }
}
