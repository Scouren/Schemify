//! Canvas overlays beside the scene: the grid's dots and the axes drawn under it (dots, not lines:
//! LCGF's software canvas shades every row's whole pixel box, so a line across the view costs as
//! much as a row of the window) with a broad line below each highlighted wire, and drawn over it
//! the gesture previews (the selection or zoom box, the wire or shape being drawn, what is being
//! placed) and the crosshair. Both are ranges of one LCGF instance set, each drawn by its own
//! `Frame.canvas` node with the scene's camera: a GPU window holds four sets a frame (LCGF's
//! `canvas_batches`), and the scene, the layout's picture and the waves are the other three. The
//! grid's rows come first, so a preview that changes leaves them where they are. Rows are rebuilt
//! only when their inputs hash differently (an idle frame costs a hash). Every row carries its own
//! colour, so the palette is two fixed pens: solid and dashed, 1 px.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const lcgf = @import("lcgf");
const lcgf_app = @import("lcgf_app");
const canvas = @import("../../entity/canvas/canvas.zig");
const pack = @import("pack.zig");
const camera = canvas.camera;

const Instances = lcgf.canvas.Instances;

/// Pen slots of `PENS`.
const SOLID: u8 = 0;
const DASHED: u8 = 1;
const DOT: u8 = 2;
const HALO: u8 = 3;
/// The pens every overlay row draws with; the row's colour replaces theirs.
pub const PENS = [4]lcgf.canvas.Layer{
    .of(.{ .stroke = .white, .fill = .white, .width = 1, .fill_on = true, .visible = true }),
    .of(.{ .stroke = .white, .fill = .white, .width = 1, .dash = .{ 4, 4 }, .fill_on = true, .visible = true }),
    .of(.{ .stroke = .white, .fill = .white, .width = 2, .fill_on = true, .visible = true }),
    .of(.{ .stroke = .white, .fill = .white, .width = 7, .fill_on = true, .visible = true }),
};
/// Grid dots closer than this many px are thinned by doubling the pitch.
const GRID_PX_MIN = 16.0;
/// At most this many dots (bounded rows whatever the zoom or window: 2560 x 1440 at 16 px
/// is 14 400).
const GRID_DOTS_MAX = 16_384;
/// A preview chain's points: a wire's three, or a shape's (`tool.POLY_MAX`) plus the pointer.
const PATH_MAX = 4096 + 1;
/// Outline segments drawn at most; the rest of a huge paste is not outlined.
const SEGS_MAX = 1 << 16;
/// The axes' rows, and the crosshair's and the nearest pin's mark's.
const AXES = 2;
const AIM_MAX = 6;

/// A line of text of a preview; its row's layer is not read.
pub const Label = struct { row: canvas.Text, text: []const u8 };

/// What one frame's overlays show. Colours are the palette's `0xRRGGBBAA`.
pub const Input = struct {
    cam: camera.Camera,
    /// The canvas rect, logical px.
    view: camera.Rect,
    /// Grid pitch in world units; 0 draws no grid.
    grid: i32 = 0,
    grid_color: u32 = 0,
    /// The colour of the x = 0 and y = 0 lines; 0 draws none.
    axes: u32 = 0,
    /// The highlighted wires, world segments, each drawn as a broad line under the scene.
    halo: []const [4]i32 = &.{},
    halo_color: u32 = 0,
    /// A selection or zoom box being dragged, world corners.
    band: ?[2][2]f64 = null,
    band_color: u32 = 0,
    /// A wire or shape being drawn: its chain, world points.
    path: []const [2]i32 = &.{},
    path_color: u32 = 0,
    /// Outlines over the scene (what is being placed, selected texts' boxes), world segments.
    segs: []const [4]i32 = &.{},
    seg_color: u32 = 0,
    /// The crosshair at the pointer and the mark on the pin nearest to it, world segments.
    aim: []const [4]i32 = &.{},
    aim_color: u32 = 0,
    /// The texts of what is being placed, in `seg_color`, made by the window's label maker.
    texts: []const Label = &.{},
    labels: lcgf_app.Labels = .{},
};

/// The rows of the grid under the scene and of the previews over it.
pub const Overlays = struct {
    buf: []align(lcgf.mem.column_align) u8 = &.{},
    shapes: Instances = undefined,
    /// The hashes of the inputs the grid's rows and the previews' were built from.
    built: [2]u64 = .{ 0, 0 },
    ready: bool = false,
    under: [1]lcgf.canvas.Range = .{.{ .first = 0, .count = 0 }},
    over: [1]lcgf.canvas.Range = .{.{ .first = 0, .count = 0 }},

    /// Frees the rows.
    pub fn deinit(o: *Overlays, gpa: Allocator) void {
        gpa.free(o.buf);
        o.* = .{};
    }

    /// Brings both ranges up to date with `in`. Cost O(1) when nothing changed, else
    /// O(grid dots + path points).
    pub fn present(o: *Overlays, gpa: Allocator, in: Input) !void {
        assert(in.path.len <= PATH_MAX);
        const keys = [2]u64{ gridKey(in), previewKey(in) };
        const segs: u32 = @intCast(@min(in.segs.len, SEGS_MAX));
        const halo = @min(in.halo.len, SEGS_MAX);
        var room: usize = GRID_DOTS_MAX + AXES + halo + PATH_MAX + 2 + AIM_MAX;
        room += segs;
        for (in.texts) |t| room += t.text.len;
        const moved = try o.reserve(gpa, @intCast(room));
        if (!moved and o.ready and std.mem.eql(u64, &keys, &o.built)) return;
        if (moved or !o.ready or keys[0] != o.built[0]) {
            o.shapes.reset();
            grid(&o.shapes, in);
            axes(&o.shapes, in);
            const ink: lcgf.types.Color = @bitCast(@byteSwap(in.halo_color));
            const pen: Instances.Line = .{ .layer = HALO, .color = ink, .cap = .round };
            for (in.halo[0..@min(in.halo.len, SEGS_MAX)]) |g| {
                _ = o.shapes.segment(g[0..2].*, g[2..4].*, pen);
            }
            o.under = .{o.shapes.since(0)};
        }
        const first = o.under[0].count;
        o.shapes.len = first; // the grid's rows stay, the previews' are written again
        previews(&o.shapes, in);
        o.over = .{o.shapes.since(first)};
        assert(!o.shapes.overflow);
        assert(o.shapes.len == first + o.over[0].count);
        o.built = keys;
        o.ready = true;
    }

    /// A buffer of at least `cap` rows; whether it is a new one, its rows gone.
    fn reserve(o: *Overlays, gpa: Allocator, cap: u32) !bool {
        assert(cap > 0);
        if (o.buf.len > 0 and o.shapes.cap >= cap) return false;
        const opts: Instances.Options = .{ .colors = true };
        const bytes = Instances.requiredBytes(cap, 16, 4, opts);
        const buf = try gpa.alignedAlloc(u8, .fromByteUnits(lcgf.mem.column_align), bytes);
        gpa.free(o.buf);
        o.buf = buf;
        var carver: lcgf.mem.Carver = .{ .buf = buf };
        o.shapes = Instances.init(&carver, cap, 16, 4, opts);
        return true;
    }
};

fn gridKey(in: Input) u64 {
    assert(in.cam.scale > 0);
    var h: std.hash.Wyhash = .init(1);
    h.update(std.mem.asBytes(&in.cam));
    h.update(std.mem.asBytes(&[2]f64{ in.view.width(), in.view.height() }));
    h.update(std.mem.asBytes(&in.grid));
    h.update(std.mem.asBytes(&in.grid_color));
    h.update(std.mem.asBytes(&in.axes));
    h.update(std.mem.sliceAsBytes(in.halo[0..@min(in.halo.len, SEGS_MAX)]));
    h.update(std.mem.asBytes(&in.halo_color));
    return h.final();
}

fn previewKey(in: Input) u64 {
    assert(in.path.len <= PATH_MAX);
    var h: std.hash.Wyhash = .init(2);
    if (in.band) |b| h.update(std.mem.asBytes(&b));
    h.update(std.mem.asBytes(&in.band_color));
    h.update(std.mem.sliceAsBytes(in.path));
    h.update(std.mem.asBytes(&in.path_color));
    h.update(std.mem.sliceAsBytes(in.segs[0..@min(in.segs.len, SEGS_MAX)]));
    h.update(std.mem.asBytes(&in.seg_color));
    h.update(std.mem.sliceAsBytes(in.aim));
    h.update(std.mem.asBytes(&in.aim_color));
    for (in.texts) |t| {
        h.update(std.mem.asBytes(&[4]i32{ t.row.x, t.row.y, t.row.size, t.row.rot }));
        h.update(t.text);
        const made: u32 = pack.labelGen(in.labels) orelse 0; // stale when the atlas starts again
        h.update(std.mem.asBytes(&made));
    }
    return h.final();
}

fn grid(s: *Instances, in: Input) void {
    if (in.grid <= 0 or in.grid_color & 0xff == 0) return;
    const scale = in.cam.scale;
    assert(scale > 0);
    const hw = in.view.width() / 2 / scale;
    const hh = in.view.height() / 2 / scale;
    var pitch: f64 = @floatFromInt(in.grid);
    var doublings: u32 = 0;
    while (doublings < 40 and (pitch * scale < GRID_PX_MIN or
        (2 * hw / pitch + 1) * (2 * hh / pitch + 1) > GRID_DOTS_MAX)) : (doublings += 1) pitch *= 2;
    const ia = @ceil((in.cam.cx - hw) / pitch);
    const ib = @floor((in.cam.cx + hw) / pitch);
    const ja = @ceil((in.cam.cy - hh) / pitch);
    const jb = @floor((in.cam.cy + hh) / pitch);
    if ((ib - ia + 1) * (jb - ja + 1) > GRID_DOTS_MAX) return;
    const color: lcgf.types.Color = @bitCast(@byteSwap(in.grid_color));
    // A zero-length round-capped segment: a dot of the pen's width at any zoom.
    const dot: Instances.Line = .{ .layer = DOT, .color = color, .cap = .round };
    var j = ja;
    while (j <= jb) : (j += 1) {
        const y = worldI32(j * pitch);
        var i = ia;
        while (i <= ib) : (i += 1) {
            const x = worldI32(i * pitch);
            _ = s.segment(.{ x, y }, .{ x, y }, dot);
        }
    }
}

/// The lines x = 0 and y = 0 across the view.
fn axes(s: *Instances, in: Input) void {
    if (in.axes == 0) return;
    const hw = in.view.width() / 2 / in.cam.scale;
    const hh = in.view.height() / 2 / in.cam.scale;
    const x = [2]i32{ worldI32(in.cam.cx - hw), worldI32(in.cam.cx + hw) };
    const y = [2]i32{ worldI32(in.cam.cy - hh), worldI32(in.cam.cy + hh) };
    const pen: Instances.Line = .{ .layer = SOLID, .color = @bitCast(@byteSwap(in.axes)) };
    if (y[0] <= 0 and y[1] >= 0) _ = s.segment(.{ x[0], 0 }, .{ x[1], 0 }, pen);
    if (x[0] <= 0 and x[1] >= 0) _ = s.segment(.{ 0, y[0] }, .{ 0, y[1] }, pen);
}

fn previews(s: *Instances, in: Input) void {
    assert(in.path.len <= PATH_MAX);
    assert(in.aim.len <= AIM_MAX);
    if (in.band) |b| {
        const lo: [2]i32 = .{ worldI32(@min(b[0][0], b[1][0])), worldI32(@min(b[0][1], b[1][1])) };
        const hi: [2]i32 = .{ worldI32(@max(b[0][0], b[1][0])), worldI32(@max(b[0][1], b[1][1])) };
        const edge: lcgf.types.Color = @bitCast(@byteSwap(in.band_color));
        const wash: lcgf.types.Color = @bitCast(@byteSwap((in.band_color & 0xffffff00) | 0x30));
        _ = s.rect(lo, hi, .{ .layer = SOLID, .color = wash, .fill = true, .stroke = false });
        _ = s.rect(lo, hi, .{ .layer = DASHED, .color = edge, .fill = false, .stroke = true });
    }
    if (in.path.len >= 2) {
        const color: lcgf.types.Color = @bitCast(@byteSwap(in.path_color));
        _ = s.polyline(in.path, .{ .layer = SOLID, .color = color, .cap = .round });
    }
    const ink: lcgf.types.Color = @bitCast(@byteSwap(in.seg_color));
    const pen: Instances.Line = .{ .layer = SOLID, .color = ink, .cap = .round };
    const segs = in.segs[0..@min(in.segs.len, SEGS_MAX)];
    for (segs) |g| _ = s.segment(.{ g[0], g[1] }, .{ g[2], g[3] }, pen);
    const aim: lcgf.types.Color = @bitCast(@byteSwap(in.aim_color));
    const mark: Instances.Line = .{ .layer = SOLID, .color = aim };
    for (in.aim) |g| _ = s.segment(.{ g[0], g[1] }, .{ g[2], g[3] }, mark);
    for (in.texts) |t| {
        const first = s.len;
        var row = t.row;
        row.layer = SOLID;
        // A full atlas starts again: the scene's labels are made anew and this one with them.
        pack.writeLabel(s, in.labels, row, t.text) catch return;
        for (first..s.len) |i| s.setColor(@intCast(i), ink);
    }
}

/// A world coordinate as an instance coordinate, clamped into i32.
fn worldI32(v: f64) i32 {
    const lim: f64 = std.math.maxInt(i32);
    return @intFromFloat(std.math.clamp(@round(v), -lim, lim));
}

test "grid dots follow the pitch and the band is two rects" {
    const gpa = std.testing.allocator;
    var o: Overlays = .{};
    defer o.deinit(gpa);
    const view: camera.Rect = .{ .x0 = 0, .y0 = 0, .x1 = 400, .y1 = 200 };
    // 0.01 px per milli-unit: a 20 000 pitch is 200 px; 400 x 200 px shows 3 x 1 dots.
    const in: Input = .{
        .cam = .{ .cx = 0, .cy = 0, .scale = 0.01 },
        .view = view,
        .grid = 20_000,
        .grid_color = 0x707070ff,
        .band = .{ .{ 0, 0 }, .{ 1000, -500 } },
        .band_color = 0xff0000ff,
    };
    try o.present(gpa, in);
    try std.testing.expectEqual(@as(u32, 3 * 1), o.under[0].count);
    try std.testing.expectEqual(@as(u32, 2), o.over[0].count);
    const before = o.shapes.revision;
    try o.present(gpa, in); // unchanged: no rebuild
    try std.testing.expectEqual(before, o.shapes.revision);
    // The band goes: the grid's rows stay and only what follows them is written again.
    var bare = in;
    bare.band = null;
    o.shapes.clearDirty(); // the host's, after its upload
    try o.present(gpa, bare);
    try std.testing.expectEqual(@as(u32, 3), o.shapes.len);
    try std.testing.expectEqual(@as(u32, 0), o.over[0].count);
    try std.testing.expect(!o.shapes.dirty_all);
    // Zoomed out 100x: 2 px apart, doubled to >= 16 px, still a bounded count.
    var far = in;
    far.cam.scale = 0.0001;
    far.view = .{ .x0 = 0, .y0 = 0, .x1 = 2560, .y1 = 1440 };
    try o.present(gpa, far);
    try std.testing.expect(o.under[0].count > 0 and o.under[0].count <= GRID_DOTS_MAX);
    // That frame was not shown, so not uploaded: its rows are still to be after the next one.
    try o.present(gpa, far);
    const all = o.shapes.dirty_all;
    const from = if (o.shapes.dirty_len > 0) o.shapes.dirty[0].first else o.shapes.len;
    try std.testing.expect(all or from == 0);
}
