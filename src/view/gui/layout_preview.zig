//! LCGF only: draws the Layout view's picture of the block's GDS as one `Frame.canvas` node. `Draw`
//! packs the flat shapes (`layout.shapes.Flat`: polygons on drawing roles, sorted so wells draw
//! first; any type with its `shapes`, `points` and `labels` lists and `pts`) into canvas instance
//! rows, 8 world units to a px, fit with a margin, centred, y up. A metal shape whose box holds a
//! label of the probed net (same layer, case insensitive) is filled yellow with a ring at each such
//! label. It repacks only when the shapes, the node's size or the net changed. Reads no entity.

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

/// World units per logical px (sub-pixel vertices keep their place).
const SCALE = 8;
/// A picture's background, in every theme: the kits' colours are lost on white. The page without
/// one has the theme's.
pub const ground: Color = .hex(0x121418ff);
/// The margin round the fitted picture, px.
const MARGIN: f32 = 12;
/// The probe's ring radius, px.
const RING_PX: u32 = 9;
/// The palette: one row per role, then the probed metal and the ring.
const PROBED: u8 = 8;
const RING: u8 = 9;
const LAYERS = 10;
const DIRTY = 4;
/// Colours per role as `0xRRGGBBAA`: well, diff, poly, cut, local, metal 1, metal 2, other.
const ROLE_COLORS = [8]u32{
    0xc8a05040, 0x5fbf6a60, 0xe5534bdc, 0x9aa0a8c8, 0xa07ad832, 0x4ea3e046, 0x3d7be046, 0x5d626b00,
};

/// What `present` draws besides the shapes.
pub const Input = struct {
    /// The probed net; empty: none.
    net: []const u8 = "",
    /// The node's size, px.
    size: [2]f32,
    /// What floats over its top (the view strip, the head), px.
    top: f32 = 40,
    /// The workspace's epoch: a new read of the file repacks.
    epoch: u32 = 0,
    review: bool = false,
};

/// What `present` redraws for.
const Key = struct {
    epoch: u32 = 0,
    review: bool = false,
    flat: usize = 0,
    shapes: usize = 0,
    points: usize = 0,
    net: u64 = 0,
    size: [2]f32 = .{ 0, 0 },
    top: f32 = 0,
};

/// The picture and its packed rows.
pub const Draw = struct {
    buf: []align(lcgf.mem.column_align) u8 = &.{},
    shapes: cv.Instances = undefined,
    layers: [LAYERS]cv.Layer = @splat(.{ .stroke = 0, .fill = 0, .width = 0, .flags = 0 }),
    pal: cv.Palette = .{ .layers = &.{} },
    ranges: [1]cv.Range = .{.{ .first = 0, .count = 0 }},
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

    /// Brings the rows up to date with `flat` and `in`; a call with the same inputs does
    /// nothing. Returns whether it repacked.
    pub fn present(d: *Draw, gpa: Allocator, flat: anytype, in: Input) Allocator.Error!bool {
        const key: Key = .{
            .epoch = in.epoch,
            .review = in.review,
            .flat = @intFromPtr(flat),
            .shapes = flat.shapes.items.len,
            .points = flat.points.items.len,
            .net = std.hash.Wyhash.hash(0, in.net),
            .size = in.size,
            .top = in.top,
        };
        if (d.key) |k| if (std.meta.eql(k, key)) return false;
        d.key = null;
        if (in.size[0] <= 2 * MARGIN or in.size[1] <= in.top + MARGIN) return false;
        try d.pack(gpa, flat, in);
        d.key = key;
        return true;
    }

    fn pack(d: *Draw, gpa: Allocator, f: anytype, in: Input) Allocator.Error!void {
        assert(in.size[0] > 2 * MARGIN);
        assert(in.size[1] > in.top + MARGIN);
        const rows: u32 = @intCast(@max(64, f.shapes.items.len + f.labels.items.len + 8));
        var corners: usize = 0; // a box is a row; only another outline has vertices
        for (f.shapes.items) |s| corners += if (boxOf(f.pts(s)) == null) s.len else 0;
        const verts: u32 = @intCast(corners);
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
        const fit = fitOf(f, in.size, in.top);
        var pts: std.ArrayList([2]i32) = .empty;
        defer pts.deinit(gpa);
        for (f.shapes.items) |s| {
            const probed = isProbed(f, s, in.net);
            const role: u8 = @backingInt(s.role);
            const layer: u8 = if (probed) PROBED else role;
            if (boxOf(f.pts(s))) |b| {
                const u = fit.map(.{ b[0], b[1] });
                const v = fit.map(.{ b[2], b[3] });
                _ = d.shapes.rect(
                    .{ @min(u[0], v[0]), @min(u[1], v[1]) },
                    .{ @max(u[0], v[0]), @max(u[1], v[1]) },
                    .{ .layer = layer, .fill = role != OTHER or probed, .stroke = true },
                );
                continue;
            }
            pts.clearRetainingCapacity();
            for (f.pts(s)) |p| try pts.append(gpa, fit.map(p));
            _ = d.shapes.polygon(pts.items, .{
                .layer = layer,
                .fill = role != OTHER or probed,
                .stroke = true,
            });
        }
        for (f.labels.items) |l| {
            if (in.net.len == 0 or !std.ascii.eqlIgnoreCase(l.text, in.net)) continue;
            const at = fit.map(.{ l.x, l.y });
            _ = d.shapes.circle(at, RING_PX * SCALE, .{ .layer = RING, .fill = false });
        }
        assert(!d.shapes.overflow);
        for (ROLE_COLORS, 0..) |c, i| {
            const other = i == OTHER;
            const stroke: Color = if (other) .hex(0x5d626bff) else .hex(c | 0xff);
            d.layers[i] = .of(.{ .stroke = stroke, .fill = .hex(c), .fill_on = !other });
        }
        if (in.review) {
            d.layers[1] = .of(.{ .stroke = .hex(0x56d983ff), .fill = .hex(0x45b76ee6) });
            d.layers[2] = .of(.{ .stroke = .hex(0xff716eff), .fill = .hex(0xe95150e6) });
        }
        d.layers[PROBED] = .of(.{ .stroke = .hex(0xffd34dff), .fill = .hex(0xffd34de6) });
        d.layers[RING] = .of(.{ .stroke = .hex(0xe06c66ff), .width = 1.5, .fill_on = false });
        d.pal = .{ .layers = &d.layers };
        d.ranges = .{.{ .first = 0, .count = d.shapes.len }};
    }
};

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

/// Database units to world units: the picture fit in the node, y up.
const Fit = struct {
    lo: [2]f64,
    scale: f64,
    off: [2]f64,
    height: f64,

    fn map(t: Fit, p: Pt) [2]i32 {
        const x = t.off[0] + (@as(f64, @floatFromInt(p[0])) - t.lo[0]) * t.scale;
        const y = t.height - (t.off[1] + (@as(f64, @floatFromInt(p[1])) - t.lo[1]) * t.scale);
        return .{ world(x), world(y) };
    }
};

fn fitOf(f: anytype, size: [2]f32, top: f32) Fit {
    assert(size[0] > 2 * MARGIN);
    assert(size[1] > top + MARGIN);
    var lo: [2]f64 = .{ std.math.inf(f64), std.math.inf(f64) };
    var hi: [2]f64 = .{ -std.math.inf(f64), -std.math.inf(f64) };
    for (f.points.items) |p| for (0..2) |k| {
        const v: f64 = @floatFromInt(p[k]);
        lo[k] = @min(lo[k], v);
        hi[k] = @max(hi[k], v);
    };
    if (lo[0] > hi[0]) lo, hi = .{ .{ 0, 0 }, .{ 1, 1 } };
    const bw = @max(hi[0] - lo[0], 1);
    const bh = @max(hi[1] - lo[1], 1);
    const scale = @min((size[0] - 2 * MARGIN) / bw, (size[1] - top - MARGIN) / bh);
    return .{
        .lo = lo,
        .scale = scale,
        .off = .{ (size[0] - bw * scale) / 2, MARGIN + (size[1] - top - MARGIN - bh * scale) / 2 },
        .height = size[1],
    };
}

fn world(v: f64) i32 {
    const x = std.math.clamp(v * SCALE, -1e9, 1e9);
    return @intFromFloat(@round(x));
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

/// The canvas node `id` drawing `d`, filling its parent.
pub fn node(f: *Frame, id: Id, d: *const Draw) lcgf.types.Node {
    assert(f.ctx.canvas_hook != null);
    assert(d.ready());
    return f.canvas(id, .{ .size = .{ .fill, .fill }, .fill = ground }, &d.shapes, .{
        .camera = .{ .scale = 1.0 / @as(f32, SCALE) },
        .palette = &d.pal,
        .ranges = &d.ranges,
    });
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
    try t.expect(try d.present(t.allocator, &flat, .{ .size = .{ 800, 600 } }));
    try t.expectEqual(@as(u32, N), d.shapes.len);
    try t.expectEqual(@as(u32, 0), d.shapes.vert_len);
    const at: u32 = @intCast(flat.points.items.len);
    flat.points.appendSliceAssumeCapacity(&.{ .{ 0, 0 }, .{ 90, 0 }, .{ 0, 90 } });
    flat.shapes.appendAssumeCapacity(.{ .layer = l1, .role = .metal1, .start = at, .len = 3 });
    try t.expect(try d.present(t.allocator, &flat, .{ .size = .{ 800, 600 } }));
    try t.expectEqual(@as(u32, 3), d.shapes.vert_len);
}

test "a preview packs once and again only when the net or the size moves" {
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
    const in: Input = .{ .size = .{ 380, 300 } };
    try t.expect(try d.present(t.allocator, &flat, in));
    try t.expect(d.ready());
    try t.expectEqual(@as(u32, 1), d.shapes.len);
    try t.expect(!try d.present(t.allocator, &flat, in));
    var probed = in;
    probed.net = "out";
    try t.expect(try d.present(t.allocator, &flat, probed));
    try t.expectEqual(@as(u32, 2), d.shapes.len); // the shape and the ring
    probed.size = .{ 10, 10 };
    try t.expect(!try d.present(t.allocator, &flat, probed)); // too small to draw
    try t.expect(!d.ready());
}
