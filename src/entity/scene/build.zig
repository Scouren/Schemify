//! Building the scene: `buildOf` draws a document anew on a new, unstamped primitive table; `Build`
//! is the appender every drawing step goes through (it records each row's owner and stamp and grows
//! the extent). `update.zig` follows the change log in place.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const canvas = @import("../canvas/canvas.zig");
const doc = @import("../doc/doc.zig");
const scene = @import("scene.zig");
const symbols = @import("symbols.zig");
const geometry = @import("geometry.zig");
const draw = @import("draw.zig");
const instance = @import("instance.zig");
const symview = @import("symview.zig");

const Table = canvas.Table;
const Document = doc.Document;
const Scene = scene.Scene;
const Src = scene.Src;
const Pen = scene.Pen;
const Font = scene.Font;
const Pt = scene.Pt;
const NONE = scene.NONE;
const MAX = std.math.maxInt(i32);
const MIN = std.math.minInt(i32);

/// The empty extent accumulator.
pub const EMPTY_EXT = [4]i32{ MAX, MAX, MIN, MIN };

/// Scene builder state: the scene being filled plus the extent accumulator.
pub const Build = struct {
    sc: *Scene,
    gpa: Allocator,
    ext: [4]i32 = EMPTY_EXT,

    fn grow(b: *Build, p: Pt) void {
        b.ext = geometry.cover(b.ext, .{ p[0], p[1], p[0], p[1] });
    }

    /// Records the owner and stamp of a row just appended to `kind` (`NONE`: a junction
    /// dot, which takes a stamp of its own).
    pub fn owned(b: *Build, kind: Table, o: u32) Allocator.Error!void {
        const k = @backingInt(kind);
        const s = if (o == NONE) b.sc.objs.freshStamp() else b.sc.objs.rows.items(.stamp)[o];
        const col = &b.sc.stamps[k];
        assert(col.items.len == 0 or col.items[col.items.len - 1] <= s);
        try col.append(b.gpa, s);
        try b.sc.owner[k].append(b.gpa, o);
        assert(b.sc.owner[k].items.len == col.items.len);
    }

    /// A connection point of object `o`.
    pub fn connAt(b: *Build, p: Pt, o: u32) Allocator.Error!void {
        assert(o < b.sc.objs.len());
        const s = b.sc.objs.rows.items(.stamp)[o];
        try b.sc.conn.append(b.gpa, .{ .p = p, .owner = o, .stamp = s });
        assert(b.sc.conn.len > 0);
    }

    /// A segment from `a` to `c`.
    pub fn line(b: *Build, a: Pt, c: Pt, pen: Pen, o: u32) !void {
        assert(o < b.sc.objs.len());
        try b.sc.prims.line(b.gpa, segment(a, c, pen));
        try b.owned(.lines, o);
        assert(b.sc.owner[0].items.len == b.sc.prims.lines.len);
        b.grow(a);
        b.grow(c);
    }

    /// A rectangle between opposite corners `a` and `c`.
    pub fn rect(b: *Build, a: Pt, c: Pt, pen: Pen, o: u32) !void {
        assert(o < b.sc.objs.len());
        try b.sc.prims.rect(b.gpa, segment(a, c, pen));
        try b.owned(.rects, o);
        assert(b.sc.owner[1].items.len == b.sc.prims.rects.len);
        b.grow(a);
        b.grow(c);
    }

    /// An arc of radius `r` (`>= 0`) from `angles[0]` through `angles[1]` milli-degrees.
    pub fn arc(b: *Build, c: Pt, r: i32, angles: [2]i32, pen: Pen, o: u32) !void {
        assert(r >= 0);
        try b.sc.prims.arc(b.gpa, .{
            .cx = c[0],
            .cy = c[1],
            .r = r,
            .start = angles[0],
            .sweep = angles[1],
            .layer = pen.layer,
            .style = pen.style,
        });
        try b.owned(.arcs, o);
        assert(b.sc.owner[2].items.len == b.sc.prims.arcs.len);
        b.grow(.{ c[0] -| r, c[1] -| r });
        b.grow(.{ c[0] +| r, c[1] +| r });
    }

    /// A polyline, or a polygon when `closed`, of two points or more.
    pub fn poly(b: *Build, pts: []const Pt, closed: bool, pen: Pen, o: u32) !void {
        assert(pts.len >= 2);
        try b.sc.prims.poly(b.gpa, pts, closed, pen.layer, pen.style);
        try b.owned(if (closed) .polygons else .polylines, o);
        assert(o < b.sc.objs.len());
        for (pts) |p| b.grow(p);
        assert(b.ext[0] <= b.ext[2]);
    }

    /// Draws `s` turned `f.rot` clockwise quarter turns about `at`; returns its box. Text is never
    /// drawn upside down: a half turn draws the glyphs upright and a three-quarter turn as a
    /// quarter turn, from the far corner of the turned box.
    pub fn text(b: *Build, at: Pt, f: Font, s: []const u8, o: u32) ![4]i32 {
        assert(f.layer < canvas.LAYERS);
        const start = symbols.textStart(at, f.size, s, f.rot) orelse
            return .{ at[0], at[1], at[0], at[1] };
        const d = symbols.rotatedExtent(symbols.textSize(f.size, s), f.rot % 4);
        const q = Pt{ at[0] +| d[0], at[1] +| d[1] };
        const from = start[0];
        const row: canvas.Text = .{
            .x = from[0],
            .y = from[1],
            .size = f.size,
            .layer = f.layer,
            .rot = start[1],
        };
        try b.sc.prims.text(b.gpa, row, s);
        try b.owned(.texts, o);
        b.grow(at);
        b.grow(q);
        const box = geometry.boxOf(at, q);
        assert(box[0] <= box[2]);
        return box;
    }
};

fn segment(a: Pt, c: Pt, pen: Pen) canvas.Line {
    assert(pen.layer < canvas.LAYERS);
    assert(pen.style.isPacked());
    return .{
        .x0 = a[0],
        .y0 = a[1],
        .x1 = c[0],
        .y1 = c[1],
        .layer = pen.layer,
        .style = pen.style,
    };
}

/// Rebuilds `sc` for document `src.h` shown as `view`: `buildOf` with its own tables.
pub fn build(sc: *Scene, gpa: Allocator, src: Src, view: scene.View) !void {
    return buildOf(sc, gpa, src, src.project.doc(src.h), view);
}

/// Rebuilds `sc` drawing `d` in place of document `src.h`'s tables (another version: a
/// staged preview, an older revision); instances resolve from `src.h`'s place in the
/// project, unresolved cells draw a placeholder. The result has no dead rows; `sc.prims` is
/// a new unstamped table. Null `d` builds the empty scene. O(objects + symbol primitives).
pub fn buildOf(sc: *Scene, gpa: Allocator, src: Src, d: ?*const Document, view: scene.View) !void {
    const generation = sc.generation +% 1;
    try reset(sc, gpa);
    sc.generation = generation;
    const dd = d orelse return;
    sc.cursor = if (view == .schematic) dd.cursor() else null;
    var b: Build = .{ .sc = sc, .gpa = gpa };
    switch (view) {
        .schematic => {
            var s = src;
            s.values = valuesOf(src, dd);
            var st: instance.Stamp = .init(gpa);
            defer st.deinit();
            for (0..dd.instances.len) |i| try instance.instance(&b, &s, dd, i, &st);
            for (0..dd.wires.len) |i| try draw.wire(&b, dd, i);
            try sc.wiring.of(gpa, dd.wires.slice());
            try symview.redotAll(&b);
            try draw.otherObjects(&b, dd);
        },
        .symbol => try symview.symbol(&b, dd),
    }
    sc.extent = if (b.ext[0] > b.ext[2]) @splat(0) else b.ext;
    fitBoxes(sc, @splat(0));
    try sc.index.ensureTotalCapacity(gpa, sc.objs.len());
    for (sc.objs.keys(), 0..) |k, i| {
        sc.index.putAssumeCapacityNoClobber(@backingInt(k), @intCast(i));
    }
    try sc.conn_grid.build(gpa, sc.conn.slice());
    try sc.obj_grid.build(gpa, &sc.objs);
    sc.built = .{
        .h = src.h,
        .view = view,
        .epoch = src.epoch,
        .symbols = src.syms.epoch,
        .look = src.look,
    };
    checkTables(sc);
    assert(sc.dead == 0); // a build compacts
    assert(sc.generation == generation);
}

/// `src.values` when it is the state of `d` (one interface per instance row), else null.
pub fn valuesOf(src: Src, d: *const Document) ?*const scene.CellState {
    const v = src.values orelse return null;
    return if (v.inst_iface.items.len == d.instances.len) v else null;
}

/// Empties every table (a new, unstamped primitive table), keeping the allocations of the
/// others. The stamp counter keeps running.
fn reset(sc: *Scene, gpa: Allocator) !void {
    sc.prims.deinit(gpa);
    sc.prims = .{};
    for (&sc.owner, &sc.stamps) |*o, *s| {
        o.clearRetainingCapacity();
        s.clearRetainingCapacity();
    }
    const next = sc.objs.next_stamp;
    sc.objs.rows.clearRetainingCapacity();
    sc.objs.next_stamp = next;
    sc.conn.clearRetainingCapacity();
    sc.index.clearRetainingCapacity();
    sc.wiring.clear(gpa);
    sc.touched_keys.clearRetainingCapacity();
    sc.touched_set = false;
    sc.dead = 0;
    assert(sc.objs.len() == 0);
    sc.extent = @splat(0);
    sc.built = null;
    sc.cursor = null;
    try sc.conn_grid.build(gpa, sc.conn.slice());
    try sc.obj_grid.build(gpa, &sc.objs);
    assert(sc.prims.isEmpty());
}

/// Whether a schematic scene draws objects of table `t`.
pub fn drawn(t: doc.TableId) bool {
    return switch (t) {
        .instances, .wires, .labels, .ports, .noconns, .texts, .shapes => true,
        else => false,
    };
}

/// Primitive rows per kind: where an update's new rows start.
pub fn counts(sc: *const Scene) [scene.KINDS]u32 {
    var out: [scene.KINDS]u32 = undefined;
    for (&out, sc.owner, sc.stamps) |*n, o, s| {
        assert(o.items.len == s.items.len);
        n.* = @intCast(o.items.len);
    }
    assert(std.meta.eql(out, sc.prims.lens()));
    return out;
}

/// The rows carrying stamp `s` in a non-decreasing stamp column.
pub fn stamped(col: []const u32, s: u32) canvas.Span {
    const lo = std.sort.partitionPoint(u32, col, s, lessThan);
    const hi = lo + std.sort.partitionPoint(u32, col[lo..], s, atMost);
    assert(lo <= hi);
    assert(hi <= col.len);
    return .{ .start = @intCast(lo), .end = @intCast(hi) };
}

fn lessThan(s: u32, x: u32) bool {
    return x < s;
}

fn atMost(s: u32, x: u32) bool {
    return x <= s;
}

/// Object boxes to grow: every box object's geometry, skipping segments and dots.
const Boxes = struct {
    geom: [][4]i32,
    seg: []const bool,

    fn grow(g: Boxes, o: u32, a: Pt, c: Pt) void {
        if (o == NONE or g.seg[o]) return;
        assert(o < g.geom.len);
        const b = &g.geom[o];
        b[0] = @min(b[0], @min(a[0], c[0]));
        b[1] = @min(b[1], @min(a[1], c[1]));
        b[2] = @max(b[2], @max(a[0], c[0]));
        b[3] = @max(b[3], @max(a[1], c[1]));
    }
};

/// Grows every box object's geometry to cover all its rows from `from` on, so whatever is
/// drawn for an object hits and box-selects as that object.
pub fn fitBoxes(sc: *Scene, from: [scene.KINDS]u32) void {
    const p = &sc.prims;
    for (from, p.lens()) |f, n| assert(f <= n);
    const g: Boxes = .{ .geom = sc.objs.geoms(), .seg = sc.objs.rows.items(.seg) };
    assert(g.geom.len == g.seg.len);
    inline for (.{ "lines", "rects" }, 0..) |name, k| {
        const t = @field(p, name).slice();
        const own = sc.owner[k].items;
        for (from[k]..t.len) |i| {
            const a = Pt{ t.items(.x0)[i], t.items(.y0)[i] };
            g.grow(own[i], a, .{ t.items(.x1)[i], t.items(.y1)[i] });
        }
    }
    const a = p.arcs.slice();
    for (from[2]..a.len) |i| {
        const cx = a.items(.cx)[i];
        const cy = a.items(.cy)[i];
        const r = a.items(.r)[i];
        g.grow(sc.owner[2].items[i], .{ cx -| r, cy -| r }, .{ cx +| r, cy +| r });
    }
    inline for (.{ "polylines", "polygons" }, .{ 3, 4 }) |name, k| {
        const t = &@field(p, name);
        const end = t.chains.items(.end);
        const xs = t.points.items(.x);
        const ys = t.points.items(.y);
        for (from[k]..end.len) |i| {
            const c = canvas.chain(end, i);
            const o = sc.owner[k].items[i];
            for (c.start..c.end) |j| g.grow(o, .{ xs[j], ys[j] }, .{ xs[j], ys[j] });
        }
    }
    const tx = p.texts.labels.slice();
    for (from[5]..tx.len) |i| {
        const c = canvas.chain(tx.items(.end), i);
        const s = p.texts.text.items[c.start..c.end];
        const wh = symbols.textSize(tx.items(.size)[i], s);
        const e = symbols.rotatedExtent(wh, tx.items(.rot)[i]);
        const at = Pt{ tx.items(.x)[i], tx.items(.y)[i] };
        g.grow(sc.owner[5].items[i], at, .{ at[0] +| e[0], at[1] +| e[1] });
    }
}

/// Parallel-column invariants of a built scene.
pub fn checkTables(sc: *const Scene) void {
    for (sc.prims.lens(), sc.owner, sc.stamps) |n, o, s| {
        assert(o.items.len == n);
        assert(s.items.len == n);
    }
    assert(sc.index.count() == sc.objs.len());
    assert(sc.dead <= sc.prims.len());
}
