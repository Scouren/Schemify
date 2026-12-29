//! LCGF only: draws the waves presenter's `Dock`s (lanes, grid, SI labels, decimated polylines,
//! cursors) as `Frame.canvas` nodes: the Results pane's waves, and the graphs of a docs page. A
//! `Draw` packs the lists of its docks into one set of canvas instance rows (segments and glyphs,
//! 8 world units to a px), a range of them per dock, and the palette rows; it packs again only when
//! the data, a size, the colours or what is looked at changed. `pointer` turns what the pointer
//! does over the waves into the words of `waves.view`. Reads no entity.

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
/// Palette rows: grid, frame, tick text, cursors, then one per lane.
const FIXED = 4;
const LAYERS = FIXED + dock.LANES_MAX;
const L_GRID: u8 = 0;
const L_FRAME: u8 = 1;
const L_TICK: u8 = 2;
const L_CURSOR: u8 = 3;
/// Dirty ranges the instance rows keep (the node is redrawn whole).
const DIRTY = 4;
/// Docks one `Draw` holds.
pub const DOCKS_MAX = 8;

/// What the pointer does over the waves, between frames.
pub const Pointer = struct {
    /// Where it is, dock px; null: not over them.
    x: ?f32 = null,
    /// Where the button went down that is still held: the left one drags a range to zoom to, the
    /// middle one the plot.
    from: ?struct { x: f32, middle: bool } = null,
    /// When and where the last click was: a second one there soon after shows all.
    click: ?struct { at: f64, x: f32 } = null,
    /// The words last asked, which outlive the frame's build.
    words: [96]u8 = undefined,
};

/// What `present` redraws for.
const Key = struct {
    epoch: u32,
    look: dock.Look,
    in: [DOCKS_MAX]dock.Input,
    n: usize,
    /// The window's label atlas the labels were made at; 0 for bundled-font glyphs.
    atlas: u64,

    fn same(a: *const Key, b: *const Key) bool {
        if (a.epoch != b.epoch or a.n != b.n or a.atlas != b.atlas) return false;
        if (!std.meta.eql(a.look, b.look)) return false;
        for (a.in[0..a.n], b.in[0..b.n]) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }
};

/// The docks and their packed rows.
pub const Draw = struct {
    docks: [DOCKS_MAX]dock.Dock = @splat(.{}),
    buf: []align(lcgf.mem.column_align) u8 = &.{},
    shapes: cv.Instances = undefined,
    layers: [LAYERS]cv.Layer = @splat(.{ .stroke = 0, .fill = 0, .width = 0, .flags = 0 }),
    pal: cv.Palette = .{ .layers = &.{} },
    ranges: [DOCKS_MAX][1]cv.Range = @splat(.{.{ .first = 0, .count = 0 }}),
    key: ?Key = null,
    /// The window's label maker (the app's): a window with fonts samples every canvas glyph
    /// from its atlas, where the bundled font's cells draw nothing.
    labels: lcgf_app.Labels = .{},

    /// Frees the lists and rows.
    pub fn deinit(d: *Draw, gpa: Allocator) void {
        for (&d.docks) |*k| k.deinit(gpa);
        gpa.free(d.buf);
        d.* = undefined;
    }

    /// Whether dock `i` has something to draw.
    pub fn ready(d: *const Draw, i: usize) bool {
        return if (d.key) |*k| i < k.n and d.docks[i].ready else false;
    }

    /// Brings the rows up to date with `in`, a dock each, at epoch `epoch` (the data's), in the
    /// colours of `look`; a call with the same inputs does nothing. Returns whether it redrew.
    pub fn present(
        d: *Draw,
        gpa: Allocator,
        epoch: u32,
        look: dock.Look,
        in: []const dock.Input,
    ) !bool {
        assert(in.len > 0);
        assert(in.len <= DOCKS_MAX);
        var key: Key = .{
            .epoch = epoch,
            .look = look,
            .in = undefined,
            .n = in.len,
            .atlas = if (d.labels.available()) @as(u64, d.labels.generation()) + 1 else 0,
        };
        @memcpy(key.in[0..in.len], in);
        if (d.key) |*k| if (k.same(&key)) return false;
        d.key = null;
        for (d.docks[0..in.len], in) |*k, x| try k.build(gpa, x);
        d.pack(gpa, d.docks[0..in.len], &look) catch |e| switch (e) {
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
    }

    fn pack(d: *Draw, gpa: Allocator, docks: []const dock.Dock, look: *const dock.Look) !void {
        var rows: usize = 64;
        for (docks) |*k| rows += k.segs.items.len + k.text.items.len + k.verts.items.len + 1;
        if (d.buf.len == 0 or d.shapes.cap < rows) {
            const o: cv.Instances.Options = .{};
            const cap: u32 = @intCast(rows * 2);
            const bytes = cv.Instances.requiredBytes(cap, 1, DIRTY, o);
            const buf = try gpa.alignedAlloc(u8, .fromByteUnits(lcgf.mem.column_align), bytes);
            gpa.free(d.buf);
            d.buf = buf;
            var carver: lcgf.mem.Carver = .{ .buf = buf };
            d.shapes = cv.Instances.init(&carver, cap, 1, DIRTY, o);
        }
        d.shapes.reset();
        for (docks, d.ranges[0..docks.len]) |*k, *r| {
            const first = d.shapes.len;
            if (k.ready) try d.one(k);
            r.* = .{.{ .first = first, .count = d.shapes.len - first }};
        }
        assert(!d.shapes.overflow);
        const fixed = [FIXED]u32{ look.grid, look.frame, look.text, look.cursor };
        for (fixed, d.layers[0..FIXED]) |c, *l| l.* = .of(.{ .stroke = .hex(c), .width = 1 });
        for (look.trace, d.layers[FIXED..]) |c, *l| l.* = .of(.{ .stroke = .hex(c), .width = 1.5 });
        d.pal = .{ .layers = &d.layers };
    }

    fn one(d: *Draw, k: *const dock.Dock) !void {
        for (k.segs.items) |s| {
            const layer: u8 = switch (s.kind) {
                .grid => L_GRID,
                .frame => L_FRAME,
                .cursor => L_CURSOR,
            };
            _ = d.shapes.segment(world(s.a), world(s.b), .{ .layer = layer });
        }
        for (k.lines.items) |l| {
            const pts = k.verts.items[l.first..][0..l.n];
            for (pts[0 .. l.n - 1], pts[1..]) |a, b| {
                if (!finite(a) or !finite(b)) continue;
                _ = d.shapes.segment(world(a), world(b), .{ .layer = FIXED + l.lane });
            }
        }
        for (k.labels.items) |l| {
            const layer: u8 = switch (l.role) {
                .tick, .axis => L_TICK,
                .cursor => L_CURSOR,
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
};


fn world(v: [2]f32) [2]i32 {
    const x = std.math.clamp(v[0] * SCALE, -1e9, 1e9);
    const y = std.math.clamp(v[1] * SCALE, -1e9, 1e9);
    return .{ @intFromFloat(@round(x)), @intFromFloat(@round(y)) };
}

fn finite(v: [2]f32) bool {
    return std.math.isFinite(v[0]) and std.math.isFinite(v[1]);
}

/// The canvas node `id` drawing dock `i` of `d`, filling its parent.
pub fn node(f: *Frame, id: Id, d: *const Draw, i: usize) lcgf.types.Node {
    assert(f.ctx.canvas_hook != null);
    assert(d.ready(i));
    const fill = Color.hex(d.key.?.look.background);
    return f.canvas(id, .{ .size = .{ .fill, .fill }, .fill = fill }, &d.shapes, .{
        .camera = .{ .scale = 1.0 / @as(f32, SCALE) },
        .palette = &d.pal,
        .ranges = &d.ranges[i],
    });
}

/// How far a press moves before it is a drag, px; how soon a click after another is a double
/// one, s.
const DRAG_PX = 4;
const AGAIN_S = 0.4;
/// The x range after one notch of the wheel up.
const NOTCH = 0.8;

/// What the pointer over the waves (`x` dock px, buttons `down` and those `pressed` just now, the
/// wheel, the clock) asks of `waves.view`, in `p.words`: a drag zooms to its range, a click puts
/// cursor A there and one of the right button B, a double click shows all, the wheel zooms about
/// the pointer, sideways or with Shift it moves the plot, as the middle button does. Null: nothing.
pub fn pointer(p: *Pointer, d: *const dock.Dock, in: struct {
    over: bool,
    x: f32,
    down: [3]bool,
    pressed: [3]bool,
    wheel: [2]f32,
    shift: bool,
    now: f64,
}) ?[]const u8 {
    const buf = &p.words;
    p.x = if (in.over) in.x else null;
    if (p.from) |f| {
        const still = in.down[if (f.middle) 1 else 0];
        if (f.middle) {
            if (in.x == f.x) {
                if (!still) p.from = null;
                return null;
            }
            p.from = if (still) .{ .x = in.x, .middle = true } else null;
            return words(buf, "x", d.moved(in.x - f.x));
        }
        if (still) return null;
        p.from = null;
        if (@abs(in.x - f.x) > DRAG_PX) {
            const a, const b = .{ d.xAt(@min(f.x, in.x)), d.xAt(@max(f.x, in.x)) };
            return words(buf, "x", .{ a, b });
        }
        if (p.click) |c| if (in.now - c.at < AGAIN_S and @abs(in.x - c.x) < DRAG_PX) {
            p.click = null;
            return "fit";
        };
        p.click = .{ .at = in.now, .x = in.x };
        return word(buf, "a", d.xAt(in.x));
    }
    if (!in.over) return null;
    if (in.pressed[0] or in.pressed[1]) {
        p.from = .{ .x = in.x, .middle = !in.pressed[0] };
        return null;
    }
    if (in.pressed[2]) return word(buf, "b", d.xAt(in.x));
    const aside = if (in.shift) in.wheel[1] else in.wheel[0];
    if (aside != 0) return words(buf, "x", d.moved(aside * 60));
    if (in.wheel[1] == 0) return null;
    return words(buf, "x", d.zoomed(in.x, if (in.wheel[1] > 0) NOTCH else 1.0 / NOTCH));
}

fn word(buf: *[96]u8, what: []const u8, x: f64) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s} {e}", .{ what, x }) catch null;
}

fn words(buf: *[96]u8, what: []const u8, x: [2]f64) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s} {e} {e}", .{ what, x[0], x[1] }) catch null;
}

const RAW = "Title: t\nDate: d\nPlotname: Transient Analysis\nFlags: real\n" ++
    "No. Variables: 2\nNo. Points: 3\nVariables:\n\t0\ttime\ttime\n" ++
    "\t1\tv(out)\tvoltage\nValues:\n 0\t0.0\n\t0.0\n 1\t1.0e-3\n\t0.5\n 2\t2.0e-3\n\t1.0\n";

test "docks pack into rows once, and again only when a cursor or a size moves" {
    const t = std.testing;
    const wave = @import("../../entity/wave/wave.zig");
    var diag: wave.Diag = .init(t.allocator);
    var plots = try wave.parseRaw(t.allocator, RAW, &diag);
    defer wave.freePlots(t.allocator, &plots);
    var d: Draw = .{};
    defer d.deinit(t.allocator);
    const in: dock.Input = .{ .plot = &plots.items[0], .shown = &.{}, .size = .{ 500, 160 } };
    try t.expect(try d.present(t.allocator, 1, .{}, &.{ in, in }));
    try t.expect(d.ready(0) and d.ready(1) and !d.ready(2));
    try t.expect(!d.shapes.overflow);
    const r = d.ranges;
    try t.expect(r[0][0].count > d.docks[0].segs.items.len); // segments, a polyline and glyphs
    try t.expectEqual(r[0][0].count, r[1][0].first);
    try t.expectEqual(d.shapes.len, r[1][0].first + r[1][0].count);
    try t.expect(!try d.present(t.allocator, 1, .{}, &.{ in, in }));
    var moved = in;
    moved.at[0] = 1e-3;
    try t.expect(try d.present(t.allocator, 1, .{}, &.{moved}));
    try t.expect(try d.present(t.allocator, 2, .{}, &.{moved})); // new data
    moved.size = .{ 10, 10 };
    try t.expect(try d.present(t.allocator, 2, .{}, &.{moved}));
    try t.expect(!d.ready(0)); // too small to draw
}

test "a click is a cursor, a drag a zoom, a second click all of it" {
    const t = std.testing;
    const wave = @import("../../entity/wave/wave.zig");
    var diag: wave.Diag = .init(t.allocator);
    var plots = try wave.parseRaw(t.allocator, RAW, &diag);
    defer wave.freePlots(t.allocator, &plots);
    var d: dock.Dock = .{};
    defer d.deinit(t.allocator);
    try d.build(t.allocator, .{ .plot = &plots.items[0], .shown = &.{}, .size = .{ 572, 160 } });
    const x0, const x1 = d.x_px;
    var p: Pointer = .{};
    const S = struct {
        fn at(q: *Pointer, k: *const dock.Dock, x: f32, held: bool, now: f64) ?[]const u8 {
            const was = q.from != null;
            return pointer(q, k, .{
                .over = true,
                .x = x,
                .down = .{ held, false, false },
                .pressed = .{ held and !was, false, false },
                .wheel = .{ 0, 0 },
                .shift = false,
                .now = now,
            });
        }
    };
    const mid = (x0 + x1) / 2;
    try t.expectEqual(null, S.at(&p, &d, mid, true, 1));
    try t.expectEqualStrings("a 1e-3", S.at(&p, &d, mid, false, 1.1).?);
    try t.expectEqual(null, S.at(&p, &d, mid, true, 1.2));
    try t.expectEqualStrings("fit", S.at(&p, &d, mid, false, 1.3).?);
    try t.expectEqual(null, S.at(&p, &d, mid, true, 5));
    try t.expectEqual(null, S.at(&p, &d, x1, true, 5.1));
    try t.expectEqualStrings("x 1e-3 2e-3", S.at(&p, &d, x1, false, 5.2).?);
}
