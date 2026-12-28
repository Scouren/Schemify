//! The exported GDS as flat shapes on drawing roles, for the Layout view's picture: the top
//! structures' boundaries, boxes and paths (their outlines), the references and arrays as they
//! place them (mirrored, turned, magnified), and the labels. Sorted (stably) by role so wells draw
//! first.
//!
//! Bounds: at most `SHAPES_MAX` shapes; every element visited costs `VISIT_BYTES` plus what it
//! copies (8 per point, a label's text) against `WALK_BYTES_MAX`, so a crafted hierarchy
//! (fan-out on each level, a reference cycle, an array of a million) is cut, never slow: at most
//! 349,525 visits. References are followed `DEPTH_MAX` levels deep (the recursion's bound, not the
//! input's).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const gds = @import("../gds/gds.zig");
const tech = @import("tech.zig");
const foundry = @import("foundry.zig");
const report_gds = @import("report_gds.zig");
const Layer = tech.Layer;

/// Most shapes one preview reads.
pub const SHAPES_MAX: usize = 1 << 16;
/// Reference levels a preview follows below a top structure.
pub const DEPTH_MAX: u8 = 16;
/// Bytes one walk may copy, plus `VISIT_BYTES` per element visited.
const WALK_BYTES_MAX: usize = 16 << 20;
/// What visiting one element costs against `WALK_BYTES_MAX`.
const VISIT_BYTES: usize = 48;

/// What a GDS layer draws, for its colour in a preview; the order is the draw order.
pub const Role = enum(u8) { well, diff, poly, cut, local, metal1, metal2, other };

/// A point in database units.
pub const Pt = [2]i32;

/// One flattened shape: its points are `Flat.points[start..][0..len]`, the outline with
/// the first point not repeated at the end.
pub const Shape = struct { layer: Layer, role: Role, start: u32, len: u32 };

/// A label: text, layer, position (database units).
pub const FLabel = struct { text: []const u8, layer: Layer, x: i32, y: i32 };

/// The preview's tables, in the caller's arena.
pub const Flat = struct {
    shapes: std.ArrayList(Shape) = .empty,
    points: std.ArrayList(Pt) = .empty,
    labels: std.ArrayList(FLabel) = .empty,
    /// A bound was met: the rest of the file is not in the tables.
    cut: bool = false,
    /// Micrometres in a database unit.
    dbu: f64 = 1e-3,

    /// The points of `s`.
    pub fn pts(f: *const Flat, s: Shape) []const Pt {
        assert(s.start <= f.points.items.len);
        assert(s.len <= f.points.items.len - s.start);
        return f.points.items[s.start..][0..s.len];
    }
};

/// The shapes and labels of `bytes` into the empty `out` (rows in `a`): null, or `GDS: {e}`.
pub fn shapes(a: Allocator, bytes: []const u8, out: *Flat) Allocator.Error!?[]const u8 {
    assert(out.shapes.items.len == 0);
    var lib: gds.Library = .{};
    if (try report_gds.parse(a, bytes, &lib)) |why| return why;
    try flatten(a, &lib, out);
    return null;
}

/// The shapes and labels of the parsed `lib` into the empty `out` (rows in `a`).
pub fn flatten(a: Allocator, lib: *const gds.Library, out: *Flat) Allocator.Error!void {
    return flattenOwn(a, lib, &.{}, out);
}

/// `flatten` without what is inside the structures marked in `skip` (one a structure, or none
/// at all): a kit's own cells.
pub fn flattenOwn(
    a: Allocator,
    lib: *const gds.Library,
    skip: []const bool,
    out: *Flat,
) Allocator.Error!void {
    assert(skip.len == 0 or skip.len == lib.structs.len);
    assert(out.shapes.items.len == 0);
    // Name → the first structure of that name, as a reference resolves it.
    var index: std.StringHashMapUnmanaged(u32) = .empty;
    try index.ensureTotalCapacity(a, @intCast(lib.structs.len));
    for (lib.structs.items(.name), 0..) |name, i| {
        const e = index.getOrPutAssumeCapacity(lib.str(name));
        if (!e.found_existing) e.value_ptr.* = @intCast(i);
    }
    var w: Walk = .{ .a = a, .lib = lib, .index = &index, .out = out, .skip = skip };
    for (try report_gds.tops(a, lib)) |top| {
        try w.cell(index.get(lib.str(lib.structs.items(.name)[top])).?, .{}, 0);
    }
    out.cut = w.spent >= WALK_BYTES_MAX;
    const um = lib.units[1] * 1e6;
    if (std.math.isFinite(um) and um > 0) out.dbu = um;
    std.mem.sort(Shape, out.shapes.items, {}, byRole);
    assert(out.shapes.items.len <= SHAPES_MAX);
    assert(w.spent <= WALK_BYTES_MAX);
}

fn byRole(_: void, x: Shape, y: Shape) bool {
    return @backingInt(x.role) < @backingInt(y.role);
}

/// Where a structure's points lie in the picture: `m` (by rows) turns, mirrors and magnifies, then
/// `at` shifts. Whole numbers of an i32 and quarter turns stay exact.
const Place = struct {
    m: [4]f64 = .{ 1, 0, 0, 1 },
    at: [2]f64 = .{ 0, 0 },

    fn point(p: Place, x: f64, y: f64) [2]f64 {
        return .{
            p.m[0] * x + p.m[1] * y + p.at[0],
            p.m[2] * x + p.m[3] * y + p.at[1],
        };
    }

    /// Where (`x`, `y`) lies, rounded to database units; out of range it stays at the edge.
    fn round(p: Place, x: f64, y: f64) Pt {
        const q = p.point(x, y);
        return .{ std.math.lossyCast(i32, @round(q[0])), std.math.lossyCast(i32, @round(q[1])) };
    }

    /// `inner`, as it lies in what `p` places.
    fn then(p: Place, inner: Place) Place {
        const a, const b = .{ p.m, inner.m };
        return .{
            .m = .{
                a[0] * b[0] + a[1] * b[2], a[0] * b[1] + a[1] * b[3],
                a[2] * b[0] + a[3] * b[2], a[2] * b[1] + a[3] * b[3],
            },
            .at = p.point(inner.at[0], inner.at[1]),
        };
    }

    /// How reference `e` turns what it places: mirrored about x, then magnified, then turned.
    fn of(lib: *const gds.Library, e: gds.Elem) Place {
        if (e.opt == gds.no_opts) return .{};
        const t = lib.opts.items[e.opt].strans orelse return .{};
        const said = t.mag orelse 1;
        const mag = if (said > 0 and said <= MAG_MAX) said else 1; // NaN is neither
        const flip: f64 = if (t.bits[0] & 0x80 != 0) -1 else 1;
        const angle = t.angle orelse 0;
        const deg = if (std.math.isFinite(angle)) @mod(angle, 360) else 0;
        const quarter = @round(deg / 90);
        var c = @cos(std.math.degreesToRadians(deg));
        var z = @sin(std.math.degreesToRadians(deg));
        if (@abs(deg - quarter * 90) < 1e-9) {
            const k: usize = @intFromFloat(@mod(quarter, 4));
            c = ([4]f64{ 1, 0, -1, 0 })[k];
            z = ([4]f64{ 0, 1, 0, -1 })[k];
        }
        assert(std.math.isFinite(c) and std.math.isFinite(z));
        return .{ .m = .{ c * mag, -z * mag * flip, z * mag, c * mag * flip } };
    }
};

/// The largest magnification followed; a larger one counts as 1.
const MAG_MAX: f64 = 1e6;

/// One picture's walk: the library, its name index, the budget spent and the output.
const Walk = struct {
    a: Allocator,
    lib: *const gds.Library,
    index: *const std.StringHashMapUnmanaged(u32),
    out: *Flat,
    spent: usize = 0,
    skip: []const bool = &.{},
    /// A path's outline while it is built.
    left: std.ArrayList([2]f64) = .empty,
    right: std.ArrayList([2]f64) = .empty,

    /// Whether `cost` more may be spent. Once not, every later element, here and in the callers,
    /// stops too.
    fn pay(w: *Walk, cost: usize) bool {
        assert(w.spent <= WALK_BYTES_MAX);
        const full = w.out.shapes.items.len >= SHAPES_MAX;
        w.spent = if (full or cost > WALK_BYTES_MAX - w.spent) WALK_BYTES_MAX else w.spent + cost;
        return w.spent < WALK_BYTES_MAX;
    }

    /// Structure `cell_index`'s elements into `out`, placed by `at`; references followed while
    /// `depth < DEPTH_MAX`.
    fn cell(w: *Walk, cell_index: u32, at: Place, depth: u8) Allocator.Error!void {
        assert(depth <= DEPTH_MAX);
        assert(cell_index < w.lib.structs.len);
        if (w.skip.len > 0 and w.skip[cell_index]) return;
        const lib = w.lib;
        const start = lib.structs.items(.elem_start)[cell_index];
        const len = lib.structs.items(.elem_len)[cell_index];
        for (start..start + len) |i| {
            const e = lib.elems.get(i);
            const cost = VISIT_BYTES + switch (e.kind) {
                .boundary, .box => 8 * @as(usize, e.xy_len),
                .path => 32 * @as(usize, e.xy_len), // two sides, a corner at most two points
                .text => e.name.len,
                .sref, .aref, .node => 0,
            };
            if (!w.pay(cost)) return;
            switch (e.kind) {
                .boundary, .box => try w.shape(.{ .l = e.layer, .d = e.dtype }, lib.xy(e), at),
                .path => try w.path(e, at),
                .text => {
                    const p = lib.xy(e)[0];
                    const q = at.round(@floatFromInt(p.x), @floatFromInt(p.y));
                    try w.out.labels.append(w.a, .{
                        .text = lib.str(e.name),
                        .layer = .{ .l = e.layer, .d = e.dtype },
                        .x = q[0],
                        .y = q[1],
                    });
                },
                .sref, .aref => if (depth < DEPTH_MAX) try w.ref(e, at, depth),
                .node => {},
            }
        }
        assert(w.spent <= WALK_BYTES_MAX);
    }

    /// Every copy reference `e` places.
    fn ref(w: *Walk, e: gds.Elem, at: Place, depth: u8) Allocator.Error!void {
        assert(e.kind == .sref or e.kind == .aref);
        const child = w.index.get(w.lib.str(e.name)) orelse return;
        const p = foundry.Placed.of(w.lib, e) orelse return;
        var inner: Place = .of(w.lib, e);
        var c: i64 = 0;
        while (c < p.cols) : (c += 1) {
            var r: i64 = 0;
            while (r < p.rows) : (r += 1) {
                if (!w.pay(VISIT_BYTES)) return;
                const to = p.at(c, r);
                inner.at = .{ @floatFromInt(to.x), @floatFromInt(to.y) };
                try w.cell(child, at.then(inner), depth + 1);
            }
        }
    }

    /// A boundary's or box's points, placed; the closing point dropped; kept if ≥ 3 remain.
    fn shape(w: *Walk, layer: Layer, xy: []const gds.Point, at: Place) Allocator.Error!void {
        assert(w.out.shapes.items.len < SHAPES_MAX);
        assert(xy.len <= std.math.maxInt(u32));
        const start = w.out.points.items.len;
        try w.out.points.ensureUnusedCapacity(w.a, xy.len);
        for (xy) |p| {
            const q = at.round(@floatFromInt(p.x), @floatFromInt(p.y));
            w.out.points.appendAssumeCapacity(q);
        }
        const got = w.out.points.items[start..];
        var n = got.len;
        if (n > 1 and got[0][0] == got[n - 1][0] and got[0][1] == got[n - 1][1]) n -= 1;
        w.out.points.items.len = start + n;
        if (n < 3) {
            w.out.points.items.len = start;
            return;
        }
        try w.push(layer, start, n);
    }

    /// The outline of path `e`: its line widened to both sides, corners mitred, the ends flush or
    /// longer as it says.
    // ponytail: a round end (path type 1) is drawn square
    fn path(w: *Walk, e: gds.Elem, at: Place) Allocator.Error!void {
        const xy = w.lib.xy(e);
        if (xy.len == 0) return;
        const o: gds.Opts = if (e.opt == gds.no_opts) .{} else w.lib.opts.items[e.opt];
        const half = @as(f64, @floatFromInt(@abs(o.width orelse 0))) / 2;
        const longer: [2]f64 = switch (o.path_type orelse 0) {
            1, 2 => .{ half, half },
            4 => .{ @floatFromInt(o.begin_extn orelse 0), @floatFromInt(o.end_extn orelse 0) },
            else => .{ 0, 0 },
        };
        w.left.clearRetainingCapacity();
        w.right.clearRetainingCapacity();
        try w.left.ensureTotalCapacity(w.a, 2 * xy.len + 2);
        try w.right.ensureTotalCapacity(w.a, 2 * xy.len + 2);
        var before: ?[2]f64 = null; // the direction that comes in
        var p = [2]f64{ @floatFromInt(xy[0].x), @floatFromInt(xy[0].y) };
        for (xy[1..]) |next| {
            const q = [2]f64{ @floatFromInt(next.x), @floatFromInt(next.y) };
            const long = std.math.hypot(q[0] - p[0], q[1] - p[1]);
            if (long == 0) continue;
            const d = [2]f64{ (q[0] - p[0]) / long, (q[1] - p[1]) / long };
            if (before) |b| w.corner(p, b, d, half) else w.sides(
                .{ p[0] - d[0] * longer[0], p[1] - d[1] * longer[0] },
                d,
                half,
            );
            before = d;
            p = q;
        }
        const d = before orelse return; // a point
        w.sides(.{ p[0] + d[0] * longer[1], p[1] + d[1] * longer[1] }, d, half);
        const start = w.out.points.items.len;
        try w.out.points.ensureUnusedCapacity(w.a, w.left.items.len + w.right.items.len);
        for (w.left.items) |q| w.out.points.appendAssumeCapacity(at.round(q[0], q[1]));
        var k = w.right.items.len;
        while (k > 0) {
            k -= 1;
            const q = w.right.items[k];
            w.out.points.appendAssumeCapacity(at.round(q[0], q[1]));
        }
        try w.push(.{ .l = e.layer, .d = e.dtype }, start, w.out.points.items.len - start);
    }

    /// The outline's two points beside `p` on a line of direction `d`.
    fn sides(w: *Walk, p: [2]f64, d: [2]f64, half: f64) void {
        assert(half >= 0);
        w.left.appendAssumeCapacity(.{ p[0] - d[1] * half, p[1] + d[0] * half });
        w.right.appendAssumeCapacity(.{ p[0] + d[1] * half, p[1] - d[0] * half });
    }

    /// The outline at `p`, where the line turns from `b` to `d`: one mitred point a side; where it
    /// turns back sharply, the two ends (a mitre would run far out).
    fn corner(w: *Walk, p: [2]f64, b: [2]f64, d: [2]f64, half: f64) void {
        const cos = b[0] * d[0] + b[1] * d[1];
        if (cos < -0.5) {
            w.sides(p, b, half);
            return w.sides(p, d, half);
        }
        const m = half / (1 + cos);
        assert(std.math.isFinite(m));
        const n = [2]f64{ -(b[1] + d[1]) * m, (b[0] + d[0]) * m };
        w.left.appendAssumeCapacity(.{ p[0] + n[0], p[1] + n[1] });
        w.right.appendAssumeCapacity(.{ p[0] - n[0], p[1] - n[1] });
    }

    fn push(w: *Walk, layer: Layer, start: usize, n: usize) Allocator.Error!void {
        assert(n >= 3);
        assert(start + n == w.out.points.items.len);
        try w.out.shapes.append(w.a, .{
            .layer = layer,
            .role = role(layer),
            .start = @intCast(start),
            .len = @intCast(n),
        });
    }
};

/// The role of `layer` in the first kit row (`TECHS` order) that has it; else `other`.
pub fn role(layer: Layer) Role {
    assert(tech.TECHS.len == 3);
    for (tech.TECHS) |t| {
        const li = if (t.local) |lc| lc.li.eql(layer) else false;
        const mcon = if (t.local) |lc| lc.mcon.eql(layer) else false;
        if (layer.eql(t.nwell)) return .well;
        if (layer.eql(t.diff) or layer.eql(t.tap)) return .diff;
        if (layer.eql(t.poly)) return .poly;
        if (layer.eql(t.cont) or layer.eql(t.via1) or mcon) return .cut;
        if (li) return .local;
        if (layer.eql(t.m1) or layer.eql(t.m1_label)) return .metal1;
        if (layer.eql(t.m2) or layer.eql(t.m2_label)) return .metal2;
    }
    return .other;
}
