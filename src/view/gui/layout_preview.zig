//! LCGF only: draws the Layout view's picture of the block's GDS as one `Frame.canvas` node. `Draw`
//! packs the flat shapes (`layout.shapes.Flat`: polygons on drawing roles, sorted so wells draw
//! first; any type with its `shapes`, `points` and `labels` lists and `pts`) into canvas instance
//! rows in database units, y down as the canvas has it; the camera (`Shot`) places them, so a zoom
//! or a pan packs nothing. A metal shape whose box holds a label of the probed net (same layer,
//! case insensitive) is filled yellow with a ring at each such label. A comparison's shapes lie
//! over the outlines of the whole layout. It repacks only when the shapes, the marks or the net
//! changed. Reads no entity.

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");

const Allocator = std.mem.Allocator;
const Frame = lcgf.frame.Frame;
const Id = lcgf.types.Id;
const Color = lcgf.types.Color;
const cv = lcgf.canvas;
/// A point in database units.
const Pt = [2]i32;
/// The roles' places in `layout.shapes.Role` (the palette's rows).
const LOCAL = 4;
const METAL1 = 5;
const METAL2 = 6;
const OTHER = 7;

/// A picture's background, in every theme: the kits' colours are lost on white. The page without
/// one has the theme's.
pub const ground: Color = .hex(0x121418ff);
/// The probe's ring radius, px, and the rings drawn at most.
const RING_PX: f32 = 9;
const RINGS_MAX = 64;
const RING_COLOR: Color = .hex(0xe06c66ff);
/// The palette: one row per role, then the probed metal, the layout under a comparison and the
/// marks of a rule.
const PROBED: u8 = 8;
const UNDER: u8 = 9;
const MARK: u8 = 10;
const LAYERS = 11;
const DIRTY = 4;
/// Colours per role as `0xRRGGBBAA`: well, diff, poly, cut, local, metal 1, metal 2, other.
const ROLE_COLORS = [8]u32{
    0xc8a05040, 0x5fbf6a60, 0xe5534bdc, 0x9aa0a8c8, 0xa07ad832, 0x4ea3e046, 0x3d7be046, 0x5d626b00,
};

/// What `present` draws besides the shapes.
pub const Input = struct {
    /// The probed net; empty: none.
    net: []const u8 = "",
    /// The workspace's epoch: a new read of the file, or of what is marked, repacks.
    epoch: u32 = 0,
    review: bool = false,
    /// Boxes to mark (x0, y0, x1, y1), database units, y down.
    marks: []const [4]i32 = &.{},
    /// How long a unit of the layout under a comparison is in the comparison's.
    under_scale: f64 = 1,
};

/// What `present` redraws for.
const Key = struct {
    epoch: u32 = 0,
    review: bool = false,
    flat: usize = 0,
    shapes: usize = 0,
    points: usize = 0,
    net: u64 = 0,
    marks: usize = 0,
};

/// Where the picture stands in its node: the point (database units, y down) at `at`, px from the
/// node's corner, and px in a unit.
pub const Shot = struct { center: [2]f64 = .{ 0, 0 }, at: [2]f64 = .{ 0, 0 }, scale: f64 = 1 };

/// The picture and its packed rows.
pub const Draw = struct {
    buf: []align(lcgf.mem.column_align) u8 = &.{},
    shapes: cv.Instances = undefined,
    layers: [LAYERS]cv.Layer = @splat(.{ .stroke = 0, .fill = 0, .width = 0, .flags = 0 }),
    pal: cv.Palette = .{ .layers = &.{} },
    ranges: [1]cv.Range = .{.{ .first = 0, .count = 0 }},
    rings: [RINGS_MAX]Pt = undefined,
    rings_len: u32 = 0,
    /// The box of all that is drawn, database units, y down.
    bounds: [4]i32 = .{ 0, 0, 1, 1 },
    /// Set by the app each frame.
    shot: Shot = .{},
    key: ?Key = null,

    /// Frees the rows.
    pub fn deinit(d: *Draw, gpa: Allocator) void {
        gpa.free(d.buf);
        d.* = undefined;
    }

    /// Whether the node has something to draw.
    pub fn ready(d: *const Draw) bool {
        return d.key != null;
    }

    /// Drops the picture (the preview is gone).
    pub fn clear(d: *Draw) void {
        d.key = null;
    }

    /// Brings the rows up to date with `flat`, what lies under it and `in`; a call with the same
    /// inputs does nothing. Returns whether it repacked.
    pub fn present(
        d: *Draw,
        gpa: Allocator,
        flat: anytype,
        under: ?@TypeOf(flat),
        in: Input,
    ) Allocator.Error!bool {
        const key: Key = .{
            .epoch = in.epoch,
            .review = in.review,
            .flat = @intFromPtr(flat),
            .shapes = flat.shapes.items.len,
            .points = flat.points.items.len,
            .net = std.hash.Wyhash.hash(0, in.net),
            .marks = in.marks.len,
        };
        if (d.key) |k| if (std.meta.eql(k, key)) return false;
        d.key = null;
        try d.pack(gpa, flat, under, in);
        d.key = key;
        return true;
    }

    fn pack(
        d: *Draw,
        gpa: Allocator,
        f: anytype,
        under: ?@TypeOf(f),
        in: Input,
    ) Allocator.Error!void {
        const below: usize = if (under) |u| u.shapes.items.len else 0;
        const rows: u32 = @intCast(@max(64, f.shapes.items.len + below + in.marks.len));
        const verts: u32 = @intCast(corners(f) + if (under) |u| corners(u) else 0);
        if (d.buf.len == 0 or d.shapes.cap < rows or d.shapes.vert_cap < verts) {
            const o: cv.Instances.Options = .{};
            const bytes = cv.Instances.requiredBytes(rows, verts, DIRTY, o);
            const buf = try gpa.alignedAlloc(u8, .fromByteUnits(lcgf.mem.column_align), bytes);
            gpa.free(d.buf);
            d.buf = buf;
            var carver: lcgf.mem.Carver = .{ .buf = buf };
            d.shapes = cv.Instances.init(&carver, rows, verts, DIRTY, o);
        }
        d.shapes.reset();
        var ink: Ink = .{ .gpa = gpa, .to = &d.shapes };
        defer ink.pts.deinit(gpa);
        ink.scale = in.under_scale;
        if (under) |u| for (u.shapes.items) |s| try ink.shape(u.pts(s), UNDER, false);
        ink.scale = 1;
        for (f.shapes.items) |s| {
            const role: u8 = @backingInt(s.role);
            const probed = isProbed(f, s, in.net);
            try ink.shape(f.pts(s), if (probed) PROBED else role, role != OTHER or probed);
        }
        if (ink.lo[0] <= ink.hi[0]) d.bounds = ink.lo ++ ink.hi;
        for (in.marks) |b| {
            const how: cv.Instances.Box = .{ .layer = MARK, .fill = true, .stroke = true };
            _ = d.shapes.rect(.{ b[0], b[1] }, .{ b[2], b[3] }, how);
        }
        var rings: u32 = 0;
        for (f.labels.items) |l| {
            if (in.net.len == 0 or !std.ascii.eqlIgnoreCase(l.text, in.net)) continue;
            if (rings == RINGS_MAX) break;
            d.rings[rings] = .{ l.x, -%l.y };
            rings += 1;
        }
        d.rings_len = rings;
        assert(!d.shapes.overflow);
        d.colors(in.review);
        d.ranges = .{.{ .first = 0, .count = d.shapes.len }};
    }

    fn colors(d: *Draw, review: bool) void {
        for (ROLE_COLORS, 0..) |c, i| {
            const other = i == OTHER;
            const stroke: Color = if (other) .hex(0x5d626bff) else .hex(c | 0xff);
            d.layers[i] = .of(.{ .stroke = stroke, .fill = .hex(c), .fill_on = !other });
        }
        if (review) {
            d.layers[1] = .of(.{ .stroke = .hex(0x56d983ff), .fill = .hex(0x45b76ee6) });
            d.layers[2] = .of(.{ .stroke = .hex(0xff716eff), .fill = .hex(0xe95150e6) });
        }
        d.layers[PROBED] = .of(.{ .stroke = .hex(0xffd34dff), .fill = .hex(0xffd34de6) });
        d.layers[UNDER] = .of(.{ .stroke = .hex(0x5d626b90), .fill_on = false });
        const mark: Color = .hex(0xff716eff);
        d.layers[MARK] = .of(.{ .stroke = mark, .fill = .hex(0xff716e50), .width = 2 });
        d.pal = .{ .layers = &d.layers };
    }
};

/// Adds outlines to the canvas rows, y turned down, and keeps the box around them.
const Ink = struct {
    gpa: Allocator,
    to: *cv.Instances,
    pts: std.ArrayList(Pt) = .empty,
    scale: f64 = 1,
    lo: [2]i32 = @splat(std.math.maxInt(i32)),
    hi: [2]i32 = @splat(std.math.minInt(i32)),

    fn shape(k: *Ink, outline: []const Pt, layer: u8, fill: bool) Allocator.Error!void {
        if (boxOf(outline)) |b| {
            const u, const v = .{ k.map(.{ b[0], b[1] }), k.map(.{ b[2], b[3] }) };
            _ = k.to.rect(.{ u[0], v[1] }, .{ v[0], u[1] }, .{
                .layer = layer,
                .fill = fill,
                .stroke = true,
            });
            return;
        }
        k.pts.clearRetainingCapacity();
        for (outline) |p| try k.pts.append(k.gpa, k.map(p));
        _ = k.to.polygon(k.pts.items, .{ .layer = layer, .fill = fill, .stroke = true });
    }

    fn map(k: *Ink, p: Pt) Pt {
        var out: Pt = .{ p[0], -%p[1] };
        if (k.scale != 1) for (&out) |*v| {
            const x = @round(@as(f64, @floatFromInt(v.*)) * k.scale);
            v.* = @intFromFloat(std.math.clamp(x, -2e9, 2e9));
        };
        for (0..2) |i| {
            k.lo[i] = @min(k.lo[i], out[i]);
            k.hi[i] = @max(k.hi[i], out[i]);
        }
        return out;
    }
};

/// Vertices `f`'s outlines take: a box is a row, only another outline has them.
fn corners(f: anytype) usize {
    var n: usize = 0;
    for (f.shapes.items) |s| n += if (boxOf(f.pts(s)) == null) s.len else 0;
    return n;
}

/// The box (x0, y0, x1, y1) a four-point outline with upright sides is; null for any other.
fn boxOf(p: []const Pt) ?[4]i32 {
    if (p.len != 4) return null;
    const across = p[0][1] == p[1][1] and p[1][0] == p[2][0] and
        p[2][1] == p[3][1] and p[3][0] == p[0][0];
    const up = p[0][0] == p[1][0] and p[1][1] == p[2][1] and
        p[2][0] == p[3][0] and p[3][1] == p[0][1];
    if (!across and !up) return null;
    const lo: Pt = .{ @min(p[0][0], p[2][0]), @min(p[0][1], p[2][1]) };
    const hi: Pt = .{ @max(p[0][0], p[2][0]), @max(p[0][1], p[2][1]) };
    assert(lo[0] <= hi[0]);
    assert(lo[1] <= hi[1]);
    return .{ lo[0], lo[1], hi[0], hi[1] };
}

/// A metal shape whose box holds a label of the probed net on its layer.
fn isProbed(f: anytype, s: anytype, net: []const u8) bool {
    const role: u8 = @backingInt(s.role);
    if (net.len == 0 or (role != LOCAL and role != METAL1 and role != METAL2)) return false;
    var lo: Pt = .{ std.math.maxInt(i32), std.math.maxInt(i32) };
    var hi: Pt = .{ std.math.minInt(i32), std.math.minInt(i32) };
    for (f.pts(s)) |p| for (0..2) |k| {
        lo[k] = @min(lo[k], p[k]);
        hi[k] = @max(hi[k], p[k]);
    };
    for (f.labels.items) |l| {
        // The label sits on the layer number of the metal (its datatype is the label purpose's).
        if (l.layer.l != s.layer.l or !std.ascii.eqlIgnoreCase(l.text, net)) continue;
        if (l.x >= lo[0] and l.x <= hi[0] and l.y >= lo[1] and l.y <= hi[1]) return true;
    }
    return false;
}

/// The canvas node `id` drawing `d`, filling its parent, the probe's rings over it.
pub fn node(f: *Frame, id: Id, d: *const Draw) lcgf.types.Node {
    assert(f.ctx.canvas_hook != null);
    assert(d.ready());
    const c = d.shot;
    assert(c.scale > 0);
    // Measured from a whole point near the centre: f32 px stay exact however deep the zoom is.
    const near = [2]i64{ @intFromFloat(@round(c.center[0])), @intFromFloat(@round(c.center[1])) };
    var offset: [2]f32 = undefined;
    for (0..2) |k| {
        const from = @as(f64, @floatFromInt(near[k])) - c.center[k];
        offset[k] = @floatCast(c.at[k] + from * c.scale);
    }
    const n = f.canvas(id, .{ .size = .{ .fill, .fill }, .fill = ground }, &d.shapes, .{
        .camera = .{ .origin = near, .scale = @floatCast(c.scale), .offset = offset },
        .palette = &d.pal,
        .ranges = &d.ranges,
    });
    for (d.rings[0..d.rings_len]) |p| {
        var at: [2]f32 = undefined;
        for (0..2) |k| {
            const from = @as(f64, @floatFromInt(p[k])) - c.center[k];
            at[k] = @floatCast(std.math.clamp(c.at[k] + from * c.scale - RING_PX, -1e5, 1e5));
        }
        _ = f.leaf(.none, .{
            .float = true,
            .offset = at,
            .size = .{ .px(2 * RING_PX), .px(2 * RING_PX) },
            .radius = RING_PX,
            .border = 1.5,
            .border_color = RING_COLOR,
        });
    }
    return n;
}

/// Tests: `layout.shapes`' tables, which the view does not import.
const testing_flat = struct {
    const Layer = extern struct { l: i16, d: i16 };
    const Role = enum(u8) { well, diff, poly, cut, local, metal1, metal2, other };
    const Shape = struct { layer: Layer, role: Role, start: u32, len: u32 };
    const Label = struct { text: []const u8, layer: Layer, x: i32, y: i32 };
    const Flat = struct {
        shapes: std.ArrayList(Shape) = .empty,
        points: std.ArrayList(Pt) = .empty,
        labels: std.ArrayList(Label) = .empty,

        fn pts(f: *const Flat, s: Shape) []const Pt {
            return f.points.items[s.start..][0..s.len];
        }
    };
};

test "boxes take a row each and no vertices; another outline keeps its points" {
    const t = std.testing;
    var flat: testing_flat.Flat = .{};
    defer flat.shapes.deinit(t.allocator);
    defer flat.points.deinit(t.allocator);
    const l1: testing_flat.Layer = .{ .l = 68, .d = 20 };
    const N = 40_000;
    try flat.points.ensureTotalCapacity(t.allocator, 4 * N + 3);
    try flat.shapes.ensureTotalCapacity(t.allocator, N + 1);
    for (0..N) |i| {
        const x: i32 = @intCast((i % 200) * 100);
        const y: i32 = @intCast((i / 200) * 100);
        const at: u32 = @intCast(flat.points.items.len);
        const box = [4]Pt{ .{ x, y }, .{ x + 50, y }, .{ x + 50, y + 50 }, .{ x, y + 50 } };
        flat.points.appendSliceAssumeCapacity(&box);
        flat.shapes.appendAssumeCapacity(.{ .layer = l1, .role = .metal1, .start = at, .len = 4 });
    }
    var d: Draw = .{};
    defer d.deinit(t.allocator);
    try t.expect(try d.present(t.allocator, &flat, null, .{}));
    try t.expectEqual(@as(u32, N), d.shapes.len);
    try t.expectEqual(@as(u32, 0), d.shapes.vert_len);
    const at: u32 = @intCast(flat.points.items.len);
    flat.points.appendSliceAssumeCapacity(&.{ .{ 0, 0 }, .{ 90, 0 }, .{ 0, 90 } });
    flat.shapes.appendAssumeCapacity(.{ .layer = l1, .role = .metal1, .start = at, .len = 3 });
    try t.expect(try d.present(t.allocator, &flat, null, .{}));
    try t.expectEqual(@as(u32, 3), d.shapes.vert_len);
}

test "a preview packs once and again only when the net or what is marked moves" {
    const t = std.testing;
    const l1: testing_flat.Layer = .{ .l = 68, .d = 20 };
    var flat: testing_flat.Flat = .{};
    defer flat.shapes.deinit(t.allocator);
    defer flat.points.deinit(t.allocator);
    defer flat.labels.deinit(t.allocator);
    const box = [_]Pt{ .{ 0, 0 }, .{ 1000, 0 }, .{ 1000, 500 }, .{ 0, 500 } };
    try flat.points.appendSlice(t.allocator, &box);
    try flat.shapes.append(t.allocator, .{ .layer = l1, .role = .metal1, .start = 0, .len = 4 });
    try flat.labels.append(t.allocator, .{ .text = "OUT", .layer = l1, .x = 500, .y = 250 });
    var d: Draw = .{};
    defer d.deinit(t.allocator);
    const in: Input = .{};
    try t.expect(try d.present(t.allocator, &flat, null, in));
    try t.expect(d.ready());
    try t.expectEqual(@as(u32, 1), d.shapes.len);
    try t.expectEqual([4]i32{ 0, -500, 1000, 0 }, d.bounds); // y down
    try t.expect(!try d.present(t.allocator, &flat, null, in));
    var probed = in;
    probed.net = "out";
    try t.expect(try d.present(t.allocator, &flat, null, probed));
    try t.expectEqual(@as(u32, 1), d.rings_len);
    probed.marks = &.{.{ 5000, 0, 6000, 10 }};
    try t.expect(try d.present(t.allocator, &flat, null, probed));
    try t.expectEqual(@as(u32, 2), d.shapes.len); // the shape and the mark
    try t.expectEqual([4]i32{ 0, -500, 1000, 0 }, d.bounds); // the layout's, not the mark's
    // A comparison lies over the whole layout, whose units are half as long.
    const over: Input = .{ .review = true, .under_scale = 0.5 };
    try t.expect(try d.present(t.allocator, &flat, &flat, over));
    try t.expectEqual(@as(u32, 2), d.shapes.len);
}
