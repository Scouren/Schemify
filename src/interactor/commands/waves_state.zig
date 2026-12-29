//! How the person looks at the waves of the Results pane: the signals they picked (by name, since a
//! job or the next run numbers its columns anew), the part of the x axis in view, linear or
//! logarithmic axes and the two cursors, both in the axis's own units. `waves.zig` writes it, the
//! pane's presenter and the dock read it. Owned by `gpa` (`deinit`).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Signals that have a trace at most: as many as the dock has lanes.
pub const SIGNALS_MAX = 8;

pub const View = struct {
    /// The raw file opened by hand; "" for a job's.
    file: std.ArrayList(u8) = .empty,
    /// The signals picked, in the order they were.
    names: std.ArrayList([]u8) = .empty,
    /// The analysis last shown (its plot's name): another job shows the same one.
    analysis: std.ArrayList(u8) = .empty,
    /// The signal list's filter.
    find: std.ArrayList(u8) = .empty,
    /// The x range in view; null: all of it.
    x: ?[2]f64 = null,
    /// A logarithmic x axis; null: as the analysis has it (a frequency sweep).
    x_log: ?bool = null,
    /// Cursors A and B.
    at: [2]?f64 = .{ null, null },
    is: Is = .{},

    pub const Is = bitpack struct(u8) {
        /// A signal was picked once: before that the plot's first ones show.
        picked: bool = false,
        /// The y axes are logarithmic.
        y_log: bool = false,
        /// The plots are of the run before the one in flight.
        stale: bool = false,
        _: u5 = 0,
    };

    /// Frees every list.
    pub fn deinit(v: *View, gpa: Allocator) void {
        v.forget(gpa);
        v.file.deinit(gpa);
        v.names.deinit(gpa);
        v.analysis.deinit(gpa);
        v.find.deinit(gpa);
        v.* = undefined;
    }

    /// A copy of how it is looked at, the file opened by hand left out.
    pub fn copy(v: *const View, gpa: Allocator) Allocator.Error!View {
        var out: View = .{ .x = v.x, .x_log = v.x_log, .at = v.at, .is = v.is };
        errdefer out.deinit(gpa);
        out.is.stale = false;
        for (v.names.items) |n| {
            try out.names.ensureUnusedCapacity(gpa, 1);
            out.names.appendAssumeCapacity(try gpa.dupe(u8, n));
        }
        try out.analysis.appendSlice(gpa, v.analysis.items);
        try out.find.appendSlice(gpa, v.find.items);
        return out;
    }

    /// Drops the picked signals.
    pub fn forget(v: *View, gpa: Allocator) void {
        for (v.names.items) |n| gpa.free(n);
        v.names.clearRetainingCapacity();
    }

    /// The whole axis again, and no cursor: what `x` and `at` said was of another axis.
    pub fn whole(v: *View) void {
        v.x = null;
        v.at = .{ null, null };
    }

    /// Adds signal `name`, or takes it away when it is there. False: there is no room for it.
    pub fn toggle(v: *View, gpa: Allocator, name: []const u8) Allocator.Error!bool {
        assert(name.len > 0);
        v.is.picked = true;
        for (v.names.items, 0..) |n, i| {
            if (!std.ascii.eqlIgnoreCase(n, name)) continue;
            gpa.free(v.names.orderedRemove(i));
            return true;
        }
        if (v.names.items.len >= SIGNALS_MAX) return false;
        try v.names.append(gpa, try gpa.dupe(u8, name));
        return true;
    }
};

test "a signal picked twice is gone again, whatever its case; one more than the lanes is refused" {
    const t = std.testing;
    var v: View = .{};
    defer v.deinit(t.allocator);
    try t.expect(try v.toggle(t.allocator, "v(out)"));
    try t.expect(try v.toggle(t.allocator, "i(vdd)"));
    try t.expect(try v.toggle(t.allocator, "V(OUT)"));
    try t.expectEqual(1, v.names.items.len);
    try t.expectEqualStrings("i(vdd)", v.names.items[0]);
    var buf: [8]u8 = undefined;
    for (1..SIGNALS_MAX) |i| {
        try t.expect(try v.toggle(t.allocator, try std.fmt.bufPrint(&buf, "v({d})", .{i})));
    }
    try t.expect(!try v.toggle(t.allocator, "v(more)"));
    try t.expectEqual(SIGNALS_MAX, v.names.items.len);
}
