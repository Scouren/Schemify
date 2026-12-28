//! What a GDS stream holds, for `layout.read`: its structures and top structures, the layers
//! with their shape counts, the bounding box of the tops' shapes, the shape count and the
//! labels (the pins). One reading of the bytes through `report_gds` (structures) and `shapes`
//! (the flat preview, so its bounds apply: at most `shapes.SHAPES_MAX` shapes, references by
//! translation only); the result says when the preview was cut.
//!
//! Contents: `Info`, `LayerCount`, `info`.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const gds = @import("../gds/gds.zig");
const platform = @import("../platform/platform.zig");
const report_gds = @import("report_gds.zig");
const shapes = @import("shapes.zig");
const tech = @import("tech.zig");

/// Names and rows one list holds.
pub const LIST_MAX: usize = 64;

/// A layer and the shapes drawn on it.
const LayerCount = struct { layer: tech.Layer, shapes: u32 };

/// The summary of one GDS stream.
pub const Info = struct {
    /// Structures in the file, and the first `LIST_MAX` names.
    cells: u32,
    names: []const []const u8,
    /// The top structures' names (those no reference names).
    tops: []const []const u8,
    /// Layers by (layer, datatype), at most `LIST_MAX` rows.
    layers: []const LayerCount,
    /// Shapes counted (boundaries, boxes, paths of the tops, references followed).
    shapes: u32,
    /// The preview hit its bound: `shapes` and `bbox_nm` cover part of the file.
    cut: bool,
    /// x0, y0, x1, y1 in nm; null when there are no shapes.
    bbox_nm: ?[4]i64,
    /// Labels of the tops (the pins), at most `LIST_MAX`, positions in database units.
    labels: []const shapes.FLabel,
    /// One database unit in nm.
    dbu_nm: f64,
};

/// The summary of `bytes` (rows in `a`), or `GDS: …` when the stream is malformed.
pub fn info(a: Allocator, bytes: []const u8) Allocator.Error!platform.Res(Info) {
    var lib: gds.Library = .{};
    if (try report_gds.parse(a, bytes, &lib)) |why| return .{ .err = why };
    var flat: shapes.Flat = .{};
    try shapes.flatten(a, &lib, &flat);
    assert(lib.structs.len <= std.math.maxInt(u32));
    const all = lib.structs.items(.name);
    const names = try a.alloc([]const u8, @min(all.len, LIST_MAX));
    for (names, all[0..names.len]) |*n, s| n.* = lib.str(s);
    const top_ix = try report_gds.tops(a, &lib);
    const tops = try a.alloc([]const u8, @min(top_ix.len, LIST_MAX));
    for (tops, top_ix[0..tops.len]) |*n, i| n.* = lib.str(all[i]);
    const dbu_nm = lib.units[1] * 1e9;
    return .{ .ok = .{
        .cells = @intCast(lib.structs.len),
        .names = names,
        .tops = tops,
        .layers = try layers(a, &flat),
        .shapes = @intCast(flat.shapes.items.len),
        .cut = flat.shapes.items.len >= shapes.SHAPES_MAX,
        .bbox_nm = bounds(&flat, dbu_nm),
        .labels = flat.labels.items[0..@min(flat.labels.items.len, LIST_MAX)],
        .dbu_nm = dbu_nm,
    } };
}

fn layers(a: Allocator, flat: *const shapes.Flat) Allocator.Error![]const LayerCount {
    var rows: std.ArrayList(LayerCount) = .empty;
    for (flat.shapes.items) |s| {
        var hit = false;
        for (rows.items) |*r| {
            if (!r.layer.eql(s.layer)) continue;
            r.shapes += 1;
            hit = true;
            break;
        }
        if (!hit and rows.items.len < LIST_MAX) try rows.append(a, .{ .layer = s.layer, .shapes = 1 });
    }
    std.mem.sort(LayerCount, rows.items, {}, byLayer);
    assert(rows.items.len <= LIST_MAX);
    return rows.items;
}

fn byLayer(_: void, x: LayerCount, y: LayerCount) bool {
    if (x.layer.l != y.layer.l) return x.layer.l < y.layer.l;
    return x.layer.d < y.layer.d;
}

fn bounds(flat: *const shapes.Flat, dbu_nm: f64) ?[4]i64 {
    if (flat.points.items.len == 0) return null;
    var lo: [2]i32 = flat.points.items[0];
    var hi: [2]i32 = lo;
    for (flat.points.items) |p| {
        lo = .{ @min(lo[0], p[0]), @min(lo[1], p[1]) };
        hi = .{ @max(hi[0], p[0]), @max(hi[1], p[1]) };
    }
    assert(lo[0] <= hi[0] and lo[1] <= hi[1]);
    const nm = struct {
        fn of(v: i32, k: f64) i64 {
            return @intFromFloat(@round(@as(f64, @floatFromInt(v)) * k));
        }
    }.of;
    return .{ nm(lo[0], dbu_nm), nm(lo[1], dbu_nm), nm(hi[0], dbu_nm), nm(hi[1], dbu_nm) };
}
