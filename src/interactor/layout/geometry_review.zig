//! A KLayout comparison, as changed physical area grouped by the GDS layer and datatype.
//! The provider fractures holes into simple trapezoids before the native renderer sees them.
const std = @import("std");
const shapes = @import("shapes.zig");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

const Layer = struct {
    layer: [2]u16,
    removed: []const []const shapes.Pt,
    added: []const []const shapes.Pt,
};

/// Parsed display data owned by one review arena. A layer is selected by its row index.
pub const Review = struct {
    name: []const u8,
    dbu: f64,
    layers: []const Layer,
    flat: shapes.Flat = .{},
    layer: usize = 0,
    bounds: [4]i32 = .{ 0, 0, 0, 0 },

    /// Decode and validate every changed layer before showing the first.
    pub fn read(a: Allocator, name: []const u8, text: []const u8) !Review {
        assert(name.len > 0);
        const Payload = struct { dbu: f64, layers: []const Layer };
        const p = try std.json.parseFromSliceLeaky(Payload, a, text, .{});
        if (!(p.dbu > 0) or !std.math.isFinite(p.dbu)) return error.InvalidReview;
        var r = Review{ .name = try a.dupe(u8, name), .dbu = p.dbu, .layers = p.layers };
        var count: usize = 0;
        for (p.layers) |row| {
            if (row.removed.len == 0 and row.added.len == 0) return error.InvalidReview;
            for ([_][]const []const shapes.Pt{ row.removed, row.added }) |kind| {
                for (kind) |poly| {
                    if (poly.len < 3 or poly.len > 4) return error.InvalidReview;
                    count += poly.len;
                    if (count > 250000) return error.InvalidReview;
                }
            }
        }
        try r.select(a, 0);
        return r;
    }

    /// Load the selected layer into the existing native preview buffers.
    pub fn select(r: *Review, a: Allocator, i: usize) Allocator.Error!void {
        if (i >= r.layers.len) return;
        const row = r.layers[i];
        r.layer = i;
        r.flat.shapes.clearRetainingCapacity();
        r.flat.points.clearRetainingCapacity();
        const high = std.math.maxInt(i32);
        const low = std.math.minInt(i32);
        r.bounds = .{ high, high, low, low };
        for ([_][]const []const shapes.Pt{ row.removed, row.added }, 0..) |kind, k| {
            try r.flat.shapes.ensureUnusedCapacity(a, kind.len);
            for (kind) |poly| {
                assert(poly.len >= 3);
                const offset = r.flat.points.items.len;
                try r.flat.points.appendSlice(a, poly);
                r.flat.shapes.appendAssumeCapacity(.{
                    .start = @intCast(offset),
                    .len = @intCast(poly.len),
                    .layer = .{ .l = @bitCast(row.layer[0]), .d = @bitCast(row.layer[1]) },
                    .role = if (k == 0) .poly else .diff,
                });
                for (poly) |pt| for (0..2) |axis| {
                    r.bounds[axis] = @min(r.bounds[axis], pt[axis]);
                    r.bounds[2 + axis] = @max(r.bounds[2 + axis], pt[axis]);
                };
            }
        }
    }
};

test "physical review preserves source layer, directional pieces and bounds" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const j =
        \\{"dbu":0.001,"layers":[{"layer":[68,20],"removed":[[[10,0],[20,0],[20,10]]],
        \\"added":[[[-10,0],[0,0],[0,10]]]}]}
    ;
    const r = try Review.read(a, "pair", j);
    try std.testing.expectEqual([4]i32{ -10, 0, 20, 10 }, r.bounds);
    try std.testing.expectEqual(shapes.Role.poly, r.flat.shapes.items[0].role);
    try std.testing.expectEqual(shapes.Role.diff, r.flat.shapes.items[1].role);
    try std.testing.expectEqual([2]u16{ 68, 20 }, r.layers[0].layer);
}
