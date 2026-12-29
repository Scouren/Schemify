//! LCGF only: draws the waves presenter's `Dock` (lanes, grid, SI labels, decimated polylines,
//! cursor) as one `Frame.canvas` node. `Draw` packs the dock's lists into canvas instance rows
//! (segments and glyphs, 8 world units to a px) and the palette rows; it repacks only when
//! the wave epoch, the node's size or the cursor changed. The pointer over the node moves
//! the cursor (hover follows, a click pins it, another click frees it): the view keeps that
//! in `Chrome.wave`, the app builds the next dock from it. Reads no entity.

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const lcgf_app = @import("lcgf_app");
const waves = @import("../../presenter/waves/waves.zig");

const Allocator = std.mem.Allocator;
const Frame = lcgf.frame.Frame;
const Id = lcgf.types.Id;
const Color = lcgf.types.Color;
const cv = lcgf.canvas;
const dock = waves.dock;

/// World units per logical px (an i32 holds 2^28 px; sub-pixel vertices keep their place).
const SCALE = 8;
/// Palette rows: grid, frame, tick text, cursor, then one per lane.
const FIXED = 4;
const LAYERS = FIXED + dock.LANES_MAX;
const L_GRID: u8 = 0;
const L_FRAME: u8 = 1;
const L_TICK: u8 = 2;
const L_CURSOR: u8 = 3;
/// The plot's background, in a dark window and in a light one.
const BACKGROUND = [2]u32{ 0x14161aff, 0xffffffff };
/// The fixed rows' colours, for each.
const FIXED_COLORS = [2][FIXED]u32{
    .{ 0x2a2e35ff, 0x555c66ff, 0x9aa4b0ff, 0xe8e8e8ff },
    .{ 0xe4e7ebff, 0xaab0b9ff, 0x59606bff, 0x24292fff },
};
/// Dirty ranges the instance rows keep (the node is redrawn whole).
const DIRTY = 4;

/// The cursor as the pointer left it, in dock px (NaN: none).
pub const Pointer = struct {
    /// Where the cursor is: the pinned x, else the last hover.
    x: f32 = std.math.nan(f32),
    /// A click pinned it.
    pinned: bool = false,

    /// The cursor's x, if one is placed.
    pub fn cursor(p: Pointer) ?f32 {
        return if (std.math.isNan(p.x)) null else p.x;
    }
};

/// What `present` redraws for.
pub const Key = struct {
    epoch: u32 = 0,
    size: [2]f32 = .{ 0, 0 },
    cursor: ?f32 = null,
    plot: usize = 0,
    /// The window's label atlas the labels were made at; 0 for bundled-font glyphs.
    atlas: u64 = 0,
    light: bool = false,
};

/// The dock and its packed rows.
pub const Draw = struct {
    dock: dock.Dock = .{},
    buf: []align(lcgf.mem.column_align) u8 = &.{},
    shapes: cv.Instances = undefined,
    layers: [LAYERS]cv.Layer = @splat(.{ .stroke = 0, .fill = 0, .width = 0, .flags = 0 }),
    pal: cv.Palette = .{ .layers = &.{} },
    ranges: [1]cv.Range = .{.{ .first = 0, .count = 0 }},
    key: ?Key = null,
    /// The window's label maker (the app's): a window with fonts samples every canvas glyph
    /// from its atlas, where the bundled font's cells draw nothing.
    labels: lcgf_app.Labels = .{},
    /// The window is light (the app's).
    light: bool = false,

    /// Frees the lists and rows.
    pub fn deinit(d: *Draw, gpa: Allocator) void {
        d.dock.deinit(gpa);
        gpa.free(d.buf);
        d.* = undefined;
    }

    /// Whether the node has something to draw.
    pub fn ready(d: *const Draw) bool {
        return d.key != null and d.dock.ready;
    }

    /// Brings the rows up to date with `in` at epoch `epoch` (the wave data's); a call with
    /// the same inputs does nothing. Returns whether it redrew.
    pub fn present(d: *Draw, gpa: Allocator, epoch: u32, in: dock.Input) !bool {
        const key: Key = .{
            .epoch = epoch,
            .size = in.size,
            .cursor = in.cursor,
            .plot = @intFromPtr(in.plot),
            .atlas = if (d.labels.available()) @as(u64, d.labels.generation()) + 1 else 0,
            .light = d.light,
        };
        if (d.key) |k| if (std.meta.eql(k, key)) return false;
        d.key = null;
        try d.dock.build(gpa, in);
        if (d.dock.ready) d.pack(gpa) catch |e| switch (e) {
            // The atlas filled and is empty again: the next frame packs at its new generation.
            error.Full => return true,
            else => |x| return x,
        };
        d.key = key;
        return true;
    }

    /// Drops the picture (the plots are gone).
    pub fn clear(d: *Draw) void {
        d.key = null;
        d.dock.ready = false;
    }

    fn pack(d: *Draw, gpa: Allocator) !void {
        const k = &d.dock;
        var rows: u32 = @intCast(k.segs.items.len + k.text.items.len + k.verts.items.len + 1);
        rows = @max(rows, 64);
        if (d.buf.len == 0 or d.shapes.cap < rows) {
            const o: cv.Instances.Options = .{};
            const bytes = cv.Instances.requiredBytes(rows * 2, 1, DIRTY, o);
            const buf = try gpa.alignedAlloc(u8, .fromByteUnits(lcgf.mem.column_align), bytes);
            gpa.free(d.buf);
            d.buf = buf;
            var carver: lcgf.mem.Carver = .{ .buf = buf };
            d.shapes = cv.Instances.init(&carver, rows * 2, 1, DIRTY, o);
        }
        d.shapes.reset();
        for (k.segs.items) |s| {
            const layer: u8 = switch (s.kind) {
                .grid => L_GRID,
                .frame => L_FRAME,
                .cursor => L_CURSOR,
            };
            _ = d.shapes.segment(world(s.a), world(s.b), .{ .layer = layer });
        }
        for (k.lines.items) |l| {
            const first: u32 = @intCast(d.shapes.len);
            const pts = k.verts.items[l.first..][0..l.n];
            for (pts[0 .. l.n - 1], pts[1..]) |a, b| {
                if (!finite(a) or !finite(b)) continue;
                _ = d.shapes.segment(world(a), world(b), .{ .layer = FIXED + l.lane });
            }
            assert(d.shapes.len >= first);
        }
        for (k.labels.items) |l| {
            const layer: u8 = switch (l.role) {
                .tick, .axis => L_TICK,
                .name, .readout => FIXED + l.lane,
            };
            if (try d.label(k.str(l), l.at, layer)) continue;
            var cells: [128]u8 = undefined; // ponytail: a label is cut at 128 cells
            const bytes = lcgf.protocol.Mono.encode(k.str(l), &cells);
            _ = (lcgf.protocol.Mono{}).canvasGlyphs(&d.shapes, bytes, world(l.at), .{
                .px = @intFromFloat(dock.TEXT_PX * SCALE),
                .layer = layer,
            });
        }
        assert(!d.shapes.overflow);
        d.palette(k);
        d.pal = .{ .layers = &d.layers };
        d.ranges = .{.{ .first = 0, .count = d.shapes.len }};
    }

    /// Writes label `s` in the window's fonts with its top-left corner at `at`; false when the
    /// window has none (the bundled font's glyphs then) or no room for it.
    fn label(d: *Draw, s: []const u8, at: [2]f32, layer: u8) !bool {
        const base: [2]f32 = .{ at[0], at[1] + dock.TEXT_PX * 0.8 };
        const first = d.shapes.len;
        _ = d.labels.label(&d.shapes, s, .{
            .origin = world(base),
            .px = @intFromFloat(dock.TEXT_PX * SCALE),
            .layer = layer,
        }) catch |e| switch (e) {
            error.Full => return error.Full,
            error.Unavailable => return false,
            error.NoSpace => {
                d.shapes.len = first;
                return false;
            },
        };
        return true;
    }

    fn palette(d: *Draw, k: *const dock.Dock) void {
        const fixed = FIXED_COLORS[@intFromBool(d.light)];
        for (fixed, 0..) |c, i| d.layers[i] = .of(.{ .stroke = .hex(c), .width = 1 });
        for (0..dock.LANES_MAX) |i| {
            var c: u32 = if (i < k.lanes.items.len) k.lanes.items[i].color else 0xffffffff;
            if (d.light) c = darker(c);
            d.layers[FIXED + i] = .of(.{ .stroke = .hex(c), .width = 1.5 });
        }
    }
};

/// Trace colour `c`, which reads on black, as it reads on white.
fn darker(c: u32) u32 {
    var out: u32 = c & 0xff;
    for ([_]u5{ 8, 16, 24 }) |at| out |= (((c >> at) & 0xff) * 6 / 10) << at;
    return out;
}

fn world(v: [2]f32) [2]i32 {
    const x = std.math.clamp(v[0] * SCALE, -1e9, 1e9);
    const y = std.math.clamp(v[1] * SCALE, -1e9, 1e9);
    return .{ @intFromFloat(@round(x)), @intFromFloat(@round(y)) };
}

fn finite(v: [2]f32) bool {
    return std.math.isFinite(v[0]) and std.math.isFinite(v[1]);
}

/// The canvas node `id` drawing `d`, filling its parent.
pub fn node(f: *Frame, id: Id, d: *const Draw) lcgf.types.Node {
    assert(f.ctx.canvas_hook != null);
    assert(d.ready());
    const ground: Color = .hex(BACKGROUND[@intFromBool(d.light)]);
    return f.canvas(id, .{ .size = .{ .fill, .fill }, .fill = ground }, &d.shapes, .{
        .camera = .{ .scale = 1.0 / @as(f32, SCALE) },
        .palette = &d.pal,
        .ranges = &d.ranges,
    });
}

test "a dock packs into rows once, and again only when the cursor or size moves" {
    const t = std.testing;
    const wave = @import("../../entity/wave/wave.zig");
    const raw = "Title: t\nDate: d\nPlotname: Transient Analysis\nFlags: real\n" ++
        "No. Variables: 2\nNo. Points: 3\nVariables:\n\t0\ttime\ttime\n" ++
        "\t1\tv(out)\tvoltage\nValues:\n 0\t0.0\n\t0.0\n 1\t1.0e-3\n\t0.5\n 2\t2.0e-3\n\t1.0\n";
    var diag: wave.Diag = .init(t.allocator);
    var plots = try wave.parseRaw(t.allocator, raw, &diag);
    defer wave.freePlots(t.allocator, &plots);
    var d: Draw = .{};
    defer d.deinit(t.allocator);
    const in: dock.Input = .{ .plot = &plots.items[0], .shown = &.{}, .size = .{ 500, 160 } };
    try t.expect(try d.present(t.allocator, 1, in));
    try t.expect(d.ready());
    try t.expect(d.shapes.len > d.dock.segs.items.len); // segments, a polyline and glyphs
    try t.expect(!d.shapes.overflow);
    try t.expectEqual(d.shapes.len, d.ranges[0].count);
    try t.expect(!try d.present(t.allocator, 1, in));
    var moved = in;
    moved.cursor = 200;
    try t.expect(try d.present(t.allocator, 1, moved));
    try t.expect(try d.present(t.allocator, 2, moved)); // new data
    moved.size = .{ 10, 10 };
    try t.expect(try d.present(t.allocator, 2, moved));
    try t.expect(!d.ready()); // too small to draw
}
