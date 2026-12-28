//! The primitive tables one canvas draws: a struct-of-arrays table per kind in `i32` world
//! milli-units, appended by their producer (the scene), killed in place on removal (`LAYER_DEAD`),
//! with the log of those kills (`log.zig`) that lets a consumer follow the table in O(change).
//! Within an epoch a row never moves: it is appended, killed, or (a label) rewritten with the same
//! byte length; a producer that writes any other way does so on a new table and stamps it. Equality
//! compares rows only; a clone starts unstamped. Appenders fail only with `error.OutOfMemory`,
//! leaving the table unchanged; misuse is an assert.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const canvas = @import("canvas.zig");
const log = @import("log.zig");
const row = @import("row.zig");
const LineStyle = @import("style.zig").LineStyle;

const Table = log.Table;
const KINDS = log.KINDS;

/// A segment, or (in `rects`) the opposite corners of a rectangle.
pub const Line = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,
    /// Palette layer, `< LAYERS` (or `LAYER_DEAD` once killed).
    layer: u8,
    style: LineStyle = .plain,
};

/// A circular arc; angles in millidegrees, clockwise on screen (y down); a full circle is
/// `sweep = 360_000`.
pub const Arc = struct {
    cx: i32,
    cy: i32,
    /// Radius, non-negative.
    r: i32,
    start: i32,
    sweep: i32,
    layer: u8,
    style: LineStyle = .plain,
};

/// One point chain of a `Polys` table: `end` is one past its last point (CSR, `chain`).
const Chain = struct {
    end: u32,
    layer: u8,
    style: LineStyle,
};

/// One point of a chain.
pub const Point = struct { x: i32, y: i32 };

/// One label: top-left anchor, font size in milli-units, `end` one past its last byte.
pub const Label = struct {
    x: i32,
    y: i32,
    /// Font size, positive.
    size: i32,
    end: u32,
    layer: u8,
    /// Quarter turns clockwise about the anchor, `[0, 3]`.
    rot: u8,
};

/// A label to append; `rot` is taken mod 4.
pub const Text = struct {
    x: i32,
    y: i32,
    size: i32,
    layer: u8,
    rot: u8 = 0,
};

/// Two points per row; `rects` uses the same table.
pub const Lines = std.MultiArrayList(Line);
/// Arcs and circles.
const Arcs = std.MultiArrayList(Arc);

/// Point chains (CSR): chain `i` uses points `chain(chains.items(.end), i)`, at least 2.
pub const Polys = struct {
    chains: std.MultiArrayList(Chain) = .empty,
    points: std.MultiArrayList(Point) = .empty,
};

/// Labels: one row per label, all bytes in `text` (UTF-8).
pub const Texts = struct {
    labels: std.MultiArrayList(Label) = .empty,
    text: std.ArrayList(u8) = .empty,
};

comptime {
    assert(@sizeOf(Line) == 20);
    assert(@sizeOf(Arc) == 24);
    assert(@sizeOf(Chain) == 8);
    assert(@sizeOf(Point) == 8);
    assert(@sizeOf(Label) == 20);
}

/// One canvas's primitives, a table per kind in `Table` order.
pub const CanvasPrims = struct {
    lines: Lines = .empty,
    rects: Lines = .empty,
    arcs: Arcs = .empty,
    polylines: Polys = .{},
    polygons: Polys = .{},
    texts: Texts = .{},
    /// The epoch, and the rows changed in place since it began.
    log: log.Log = .{},

    /// Maximum rows per kind; row indices and CSR offsets fit `u32`.
    pub const CAPACITY: u32 = 1 << 22;

    /// Frees every column.
    pub fn deinit(t: *CanvasPrims, gpa: Allocator) void {
        t.lines.deinit(gpa);
        t.rects.deinit(gpa);
        t.arcs.deinit(gpa);
        inline for (.{ &t.polylines, &t.polygons }) |p| {
            p.chains.deinit(gpa);
            p.points.deinit(gpa);
        }
        t.texts.labels.deinit(gpa);
        t.texts.text.deinit(gpa);
        t.log.deinit(gpa);
        t.* = undefined;
    }

    /// Appends a segment.
    pub fn line(t: *CanvasPrims, gpa: Allocator, l: Line) error{OutOfMemory}!void {
        try pushLine(&t.lines, gpa, l);
    }

    /// Appends a rectangle between two opposite corners (outlined; filled when its layer or
    /// style fills).
    pub fn rect(t: *CanvasPrims, gpa: Allocator, l: Line) error{OutOfMemory}!void {
        try pushLine(&t.rects, gpa, l);
    }

    /// Appends an arc.
    pub fn arc(t: *CanvasPrims, gpa: Allocator, a: Arc) error{OutOfMemory}!void {
        assert(t.arcs.len < CAPACITY);
        assert(a.layer < canvas.LAYERS);
        assert(a.r >= 0);
        assert(a.style.isPacked());
        try t.arcs.append(gpa, a);
    }

    /// Appends a polyline (`closed = false`) or a polygon (`closed = true`) of `pts`, at
    /// least 2 points.
    pub fn poly(
        t: *CanvasPrims,
        gpa: Allocator,
        pts: []const [2]i32,
        closed: bool,
        layer: u8,
        style: LineStyle,
    ) error{OutOfMemory}!void {
        assert(pts.len >= 2);
        assert(layer < canvas.LAYERS);
        assert(style.isPacked());
        const p = if (closed) &t.polygons else &t.polylines;
        assert(p.chains.len < CAPACITY);
        try p.points.ensureUnusedCapacity(gpa, pts.len);
        try p.chains.ensureUnusedCapacity(gpa, 1);
        for (pts) |q| p.points.appendAssumeCapacity(.{ .x = q[0], .y = q[1] });
        p.chains.appendAssumeCapacity(.{
            .end = offset(p.points.len),
            .layer = layer,
            .style = style,
        });
        assert(p.chains.items(.end)[p.chains.len - 1] == p.points.len);
    }

    /// Appends label `s` (rotation taken mod 4).
    pub fn text(t: *CanvasPrims, gpa: Allocator, x: Text, s: []const u8) error{OutOfMemory}!void {
        const tx = &t.texts;
        assert(tx.labels.len < CAPACITY);
        assert(x.layer < canvas.LAYERS);
        assert(x.size > 0);
        try tx.text.ensureUnusedCapacity(gpa, s.len);
        try tx.labels.ensureUnusedCapacity(gpa, 1);
        tx.text.appendSliceAssumeCapacity(s);
        tx.labels.appendAssumeCapacity(.{
            .x = x.x,
            .y = x.y,
            .size = x.size,
            .end = offset(tx.text.items.len),
            .layer = x.layer,
            .rot = x.rot % 4,
        });
        assert(tx.labels.items(.end)[tx.labels.len - 1] == tx.text.items.len);
    }

    /// Marks row `r` of `kind` dead and logs it: its columns stay (a consumer still reads
    /// what it was), its layer becomes `LAYER_DEAD`. Rows are never revived.
    pub fn kill(t: *CanvasPrims, gpa: Allocator, kind: Table, r: u32) error{OutOfMemory}!void {
        const layer = row.layers(t, kind);
        assert(r < layer.len);
        try t.log.kill(gpa, kind, r);
        layer[r] = canvas.LAYER_DEAD;
        assert(row.layers(t, kind)[r] == canvas.LAYER_DEAD);
    }

    /// Rewrites label `r`'s bytes as `s` in place and logs it: `s` must have the byte
    /// length of the text it replaces (a label of another length is killed and appended).
    pub fn retext(t: *CanvasPrims, gpa: Allocator, r: u32, s: []const u8) error{OutOfMemory}!void {
        const tx = &t.texts;
        assert(r < tx.labels.len);
        const bytes = canvas.chain(tx.labels.items(.end), r);
        assert(bytes.end - bytes.start == s.len);
        try t.log.kill(gpa, .texts, r);
        @memcpy(tx.text.items[bytes.start..bytes.end], s);
    }

    /// Gives an unstamped table (new, cloned or never stamped) the next epoch of `epochs`,
    /// the one counter of the tables' owner; a stamped table keeps its epoch, so call it
    /// after every producer step. Until stamped, a table with rows is rebuilt by every reader.
    pub fn stamp(t: *CanvasPrims, epochs: *u64) void {
        t.log.stamp(epochs);
        assert(t.log.epoch != 0);
    }

    /// The table's epoch: 0 until `stamp`.
    pub fn epoch(t: *const CanvasPrims) u64 {
        return t.log.epochOf();
    }

    /// Where the change log stands now: what a consumer keeps to ask `changesSince` next.
    pub fn cursor(t: *const CanvasPrims) log.Cursor {
        return t.log.cursor(t.lens());
    }

    /// How the table changed since `c`, or `.rebuild` when the log cannot say. O(1); the
    /// kills are borrowed from the log until the next write.
    pub fn changesSince(t: *const CanvasPrims, c: *const log.Cursor) log.Delta {
        return t.log.since(c, t.lens());
    }

    /// Rows per kind, dead included.
    pub fn lens(t: *const CanvasPrims) [KINDS]u32 {
        var out: [KINDS]u32 = undefined;
        inline for (0..KINDS) |k| {
            const n = row.len(t, @fromBackingInt(@intCast(k)));
            assert(n <= CAPACITY);
            out[k] = @intCast(n);
        }
        return out;
    }

    /// Total rows over all kinds, dead included.
    pub fn len(t: *const CanvasPrims) u32 {
        var n: u32 = 0;
        for (t.lens()) |k| n += k;
        assert(n <= KINDS * CAPACITY);
        return n;
    }

    /// True when no kind holds a row, dead or alive.
    pub fn isEmpty(t: *const CanvasPrims) bool {
        return t.len() == 0;
    }

    /// Row equality: the same rows in every table. The log is not compared.
    pub fn eql(a: *const CanvasPrims, b: *const CanvasPrims) bool {
        const texts = std.mem.eql(u8, a.texts.text.items, b.texts.text.items);
        return eqlRows(Line, a.lines, b.lines) and eqlRows(Line, a.rects, b.rects) and
            eqlRows(Arc, a.arcs, b.arcs) and eqlPolys(&a.polylines, &b.polylines) and
            eqlPolys(&a.polygons, &b.polygons) and texts and
            eqlRows(Label, a.texts.labels, b.texts.labels);
    }

    /// A copy with the same rows and no log: another table, followed by no cursor of `t`.
    pub fn clone(t: *const CanvasPrims, gpa: Allocator) error{OutOfMemory}!CanvasPrims {
        var c: CanvasPrims = .{};
        errdefer c.deinit(gpa);
        c.lines = try t.lines.clone(gpa);
        c.rects = try t.rects.clone(gpa);
        c.arcs = try t.arcs.clone(gpa);
        c.polylines = .{
            .chains = try t.polylines.chains.clone(gpa),
            .points = try t.polylines.points.clone(gpa),
        };
        c.polygons = .{
            .chains = try t.polygons.chains.clone(gpa),
            .points = try t.polygons.points.clone(gpa),
        };
        c.texts.labels = try t.texts.labels.clone(gpa);
        c.texts.text = try t.texts.text.clone(gpa);
        assert(c.eql(t));
        assert(c.log.epoch == 0);
        return c;
    }
};

fn pushLine(lines: *Lines, gpa: Allocator, l: Line) error{OutOfMemory}!void {
    assert(lines.len < CanvasPrims.CAPACITY);
    assert(l.layer < canvas.LAYERS);
    assert(l.style.isPacked());
    try lines.append(gpa, l);
}

/// A CSR end offset: below `CAPACITY` rows a byte column could still outgrow `u32`.
fn offset(n: usize) u32 {
    assert(n <= std.math.maxInt(u32));
    return @intCast(n);
}

fn eqlRows(comptime T: type, a: std.MultiArrayList(T), b: std.MultiArrayList(T)) bool {
    if (a.len != b.len) return false;
    const sa = a.slice();
    const sb = b.slice();
    inline for (0..@typeInfo(T).@"struct".field_names.len) |f| {
        const field: std.MultiArrayList(T).Field = @fromBackingInt(@intCast(f));
        const E = std.meta.Child(@TypeOf(sa.items(field)));
        if (!std.mem.eql(E, sa.items(field), sb.items(field))) return false;
    }
    return true;
}

fn eqlPolys(a: *const Polys, b: *const Polys) bool {
    return eqlRows(Chain, a.chains, b.chains) and eqlRows(Point, a.points, b.points);
}
