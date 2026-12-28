//! Selection over the scene's objects: point hits, box selection, the selected set and its marks.
//! `hit` and `boxSelect` are the linear oracles (and the fallbacks); `pick` and `selectBox` answer
//! the same through the object grid.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const canvas = @import("../canvas/canvas.zig");
const scene = @import("scene.zig");
const build_mod = @import("build.zig");

const Objects = scene.Objects;
const Scene = scene.Scene;
const CAPACITY = canvas.CanvasPrims.CAPACITY;
const Indices = std.ArrayList(u32);

/// The selected objects of a scene: a bitset over object indices beside the sorted list of
/// the set ones (O(1) lookups; a change clears only the bits it set). Capacity:
/// `CanvasPrims.CAPACITY` objects.
pub const Selected = struct {
    words: std.ArrayList(u64) = .empty,
    objs: std.ArrayList(u32) = .empty,
    universe: u32 = 0,

    /// Frees the set.
    pub fn deinit(s: *Selected, gpa: Allocator) void {
        s.words.deinit(gpa);
        s.objs.deinit(gpa);
        s.* = undefined;
    }

    /// Selects exactly `objs` (any order, duplicates allowed) of a scene of `universe`
    /// objects. Cost O(previous + new selection) plus the words a larger scene adds.
    pub fn set(s: *Selected, gpa: Allocator, universe: u32, objs: []const u32) !void {
        assert(universe <= CAPACITY);
        defer assert(s.objs.items.len <= universe);
        for (s.objs.items) |o| s.words.items[o / 64] &= ~(@as(u64, 1) << @intCast(o % 64));
        s.objs.clearRetainingCapacity();
        try s.objs.appendSlice(gpa, objs);
        std.mem.sort(u32, s.objs.items, {}, std.sort.asc(u32));
        var k: usize = 0;
        for (s.objs.items, 0..) |o, i| {
            if (i > 0 and o == s.objs.items[k - 1]) continue;
            s.objs.items[k] = o;
            k += 1;
        }
        s.objs.shrinkRetainingCapacity(k);
        const n = universe / 64 + @intFromBool(universe % 64 != 0);
        const old = s.words.items.len;
        try s.words.resize(gpa, n);
        if (n > old) @memset(s.words.items[old..], 0);
        for (s.objs.items) |o| {
            if (o >= universe) @panic("selected object out of the scene");
            s.words.items[o / 64] |= @as(u64, 1) << @intCast(o % 64);
        }
        s.universe = universe;
    }

    /// Whether object `o` is selected; false for any index outside the scene (`NONE` too).
    pub fn contains(s: *const Selected, o: u32) bool {
        const w = o / 64;
        if (w >= s.words.items.len) return false;
        return (s.words.items[w] >> @intCast(o % 64)) & 1 != 0;
    }

    /// Number of selected objects.
    pub fn len(s: *const Selected) usize {
        return s.objs.items.len;
    }
};

/// The object under world point `p` within `tol` milli-units: the nearest segment object
/// within `tol`, else the smallest box containing `p` inflated by `tol` (a segment hit beats
/// any box hit; the first of equals wins). One integer pass, then the exact test.
pub fn hit(objs: *const Objects, p: [2]f64, tol: f64) ?u32 {
    assert(tol >= 0);
    assert(std.math.isFinite(tol));
    const x0 = sat(@floor(p[0] - tol));
    const x1 = sat(@ceil(p[0] + tol));
    const y0 = sat(@floor(p[1] - tol));
    const y1 = sat(@ceil(p[1] + tol));
    var best: Best = .{};
    // ponytail: a predicted branch per object; the grid is `pick`.
    for (objs.geoms(), 0..) |g, i| {
        const near = @min(g[0], g[2]) <= x1 and @max(g[0], g[2]) >= x0 and
            @min(g[1], g[3]) <= y1 and @max(g[1], g[3]) >= y0;
        if (near) hitOne(objs, @intCast(i), p, tol, &best);
    }
    const r = best.answer();
    if (r) |i| assert(i < objs.len());
    return r;
}

/// The best segment (by distance) and box (by area) so far.
pub const Best = struct {
    seg: ?struct { f64, u32 } = null,
    box: ?struct { f64, u32 } = null,

    /// The hit: a segment beats any box.
    pub fn answer(b: Best) ?u32 {
        if (b.seg) |s| return s[1];
        if (b.box) |x| return x[1];
        return null;
    }
};

/// The exact test of object `i` against `p` within `tol`, folded into `best`.
pub fn hitOne(objs: *const Objects, i: u32, p: [2]f64, tol: f64, best: *Best) void {
    assert(i < objs.len());
    assert(tol >= 0);
    const g = objs.geoms()[i];
    if (objs.rows.items(.seg)[i]) {
        const d = segDist(p, g);
        if (d <= tol and (best.seg == null or d < best.seg.?[0])) best.seg = .{ d, i };
        return;
    }
    const b = objs.bbox(i);
    var f: [4]f64 = undefined;
    for (&f, b) |*x, v| x.* = @floatFromInt(v);
    const inside = p[0] >= f[0] - tol and p[0] <= f[2] + tol and
        p[1] >= f[1] - tol and p[1] <= f[3] + tol;
    const area = (f[2] - f[0]) * (f[3] - f[1]);
    if (inside and (best.box == null or area < best.box.?[0])) best.box = .{ area, i };
}

/// Objects inside box `r` (any corner order), or with `touch` any whose box meets it,
/// ascending, into `out`. Branchless compaction: every index is stored, the count advances
/// by the test.
pub fn boxSelect(
    gpa: Allocator,
    objs: *const Objects,
    r: [4]f64,
    touch: bool,
    out: *Indices,
) !void {
    for (r) |v| assert(std.math.isFinite(v));
    const lim = limits(r);
    assert(objs.len() <= CAPACITY);
    try out.resize(gpa, objs.len());
    var n: usize = 0;
    // tidy: hot
    for (objs.geoms(), 0..) |g, i| {
        const b0 = @min(g[0], g[2]);
        const b2 = @max(g[0], g[2]);
        const b1 = @min(g[1], g[3]);
        const b3 = @max(g[1], g[3]);
        out.items[n] = @intCast(i);
        const ok: u1 = if (touch)
            bit(b0 <= lim[2]) & bit(b2 >= lim[0]) & bit(b1 <= lim[3]) & bit(b3 >= lim[1])
        else
            bit(b0 >= lim[0]) & bit(b2 <= lim[2]) & bit(b1 >= lim[1]) & bit(b3 <= lim[3]);
        n += ok;
    }
    out.shrinkRetainingCapacity(n);
    assert(n <= objs.len());
}

/// `hit` through the object grid: the same answer from the objects near `p`.
pub fn pick(sc: *const Scene, gpa: Allocator, p: [2]f64, tol: f64) !?u32 {
    assert(tol >= 0);
    assert(std.math.isFinite(tol));
    const lo = [2]i32{ sat(@floor(p[0] - tol)), sat(@floor(p[1] - tol)) };
    const b = [4]i32{ lo[0], lo[1], sat(@ceil(p[0] + tol)), sat(@ceil(p[1] + tol)) };
    var near: std.ArrayList(u32) = .empty;
    defer near.deinit(gpa);
    if (!try sc.obj_grid.near(gpa, &sc.index, b, &near)) return hit(&sc.objs, p, tol);
    var best: Best = .{};
    for (near.items) |i| hitOne(&sc.objs, i, p, tol, &best);
    const r = best.answer();
    assert(std.meta.eql(r, hit(&sc.objs, p, tol)));
    return r;
}

/// `boxSelect` through the object grid: the same objects, ascending.
pub fn selectBox(sc: *const Scene, gpa: Allocator, r: [4]f64, touch: bool, out: *Indices) !void {
    for (r) |v| assert(std.math.isFinite(v));
    const lim = limits(r);
    // A box thinner than one milli-unit rounds inverted: the scan handles it.
    if (lim[0] > lim[2] or lim[1] > lim[3] or !try sc.obj_grid.near(gpa, &sc.index, lim, out)) {
        return boxSelect(gpa, &sc.objs, r, touch, out);
    }
    var k: usize = 0;
    for (out.items) |i| {
        const b = sc.objs.bbox(i);
        const ok = if (touch)
            b[0] <= lim[2] and b[2] >= lim[0] and b[1] <= lim[3] and b[3] >= lim[1]
        else
            b[0] >= lim[0] and b[2] <= lim[2] and b[1] >= lim[1] and b[3] <= lim[3];
        out.items[k] = i;
        k += @intFromBool(ok);
    }
    assert(k <= out.items.len);
    out.shrinkRetainingCapacity(k);
}

/// The primitive rows `(kind, row)` of the selected objects, by kind then row.
pub fn selectedPrims(
    sc: *const Scene,
    gpa: Allocator,
    sel: *const Selected,
    out: *std.ArrayList(PrimRow),
) !void {
    assert(sel.universe == sc.objs.len());
    out.clearRetainingCapacity();
    const stamps = sc.objs.rows.items(.stamp);
    for (0..scene.KINDS) |kind| {
        const at = out.items.len;
        for (sel.objs.items) |o| {
            const rows = build_mod.stamped(sc.stamps[kind].items, stamps[o]);
            try out.ensureUnusedCapacity(gpa, rows.len());
            for (rows.start..rows.end) |r| {
                out.appendAssumeCapacity(.{ .kind = @intCast(kind), .row = @intCast(r) });
            }
        }
        std.mem.sort(PrimRow, out.items[at..], {}, PrimRow.less);
    }
    assert(out.items.len <= sc.prims.len());
}

/// One primitive row: its kind (`canvas.Table` order) and row.
pub const PrimRow = struct {
    kind: u8,
    row: u32,

    fn less(_: void, a: PrimRow, b: PrimRow) bool {
        return a.row < b.row;
    }
};

/// Recolours every non-text primitive of `rows` in `color` (texts are outlined in the
/// overlay instead), on a new unstamped marks table.
pub fn marks(gpa: Allocator, rows: []const PrimRow, color: u32, out: *canvas.Marks) !void {
    assert(rows.len <= 6 * CAPACITY);
    out.deinit(gpa);
    out.* = .{};
    for (rows) |r| {
        if (r.kind < 5) try out.push(gpa, @fromBackingInt(r.kind), r.row, color);
    }
    assert(out.rows.len <= rows.len);
}

inline fn bit(b: bool) u1 {
    return @intFromBool(b);
}

fn limits(r: [4]f64) [4]i32 {
    assert(std.math.isFinite(r[0]));
    assert(std.math.isFinite(r[3]));
    return .{
        sat(@ceil(@min(r[0], r[2]))),  sat(@ceil(@min(r[1], r[3]))),
        sat(@floor(@max(r[0], r[2]))), sat(@floor(@max(r[1], r[3]))),
    };
}

/// Rust's saturating `as i32` (NaN → 0).
fn sat(v: f64) i32 {
    return canvas.camera.satI32(v);
}

fn segDist(p: [2]f64, g: [4]i32) f64 {
    assert(std.math.isFinite(p[0]));
    assert(std.math.isFinite(p[1]));
    const ax: f64 = @floatFromInt(g[0]);
    const ay: f64 = @floatFromInt(g[1]);
    const dx = @as(f64, @floatFromInt(g[2])) - ax;
    const dy = @as(f64, @floatFromInt(g[3])) - ay;
    const len2 = dx * dx + dy * dy;
    const along = (p[0] - ax) * dx + (p[1] - ay) * dy;
    const t = if (len2 > 0) std.math.clamp(along / len2, 0, 1) else 0;
    const qx = ax + t * dx - p[0];
    const qy = ay + t * dy - p[1];
    return @sqrt(qx * qx + qy * qy);
}
