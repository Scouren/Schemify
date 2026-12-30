//! The pack: one canvas table (`canvas.CanvasPrims`) → LCGF instance rows (`lcgf.canvas.Instances`,
//! caller-owned columns). Each table row becomes a run of instances: a line one round-capped
//! segment; a rect one rect (outline, fill when its layer or style fills); an arc one arc (a filled
//! full circle is a rounded rect plus, dashed, its arc); a polyline its edges; a polygon its closed
//! edges plus a nonzero fill; a label its glyphs: in the window's fonts when it has them
//! (`Pack.labels`, LCGF's distance atlas), else one bundled-font glyph per byte. One pack holds one
//! kind of glyph (LCGF's rule). A row names its pen, the palette slot of its (layer, weight, dash)
//! (`Pack.pens`, slot `l` the solid weight-1 pen of layer `l`); colours, widths and dashes stay in
//! the palette rows (`presenter.paletteRows`). Fill is baked (the pen rule `closed && (layer fills
//! || style fills)`), so a palette whose fill bits changed packs whole.
//!
//! Follows the table's change log: a killed row's run is killed in place, a rewritten label's
//! run is killed and appended again, appended rows append. Instance rows never move between
//! whole packs; a pack that outgrows the capacity, or a new epoch, packs whole (cost O(rows)).
//! Allocation failure leaves the pack empty (the next frame packs whole).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const lcgf = @import("lcgf");
const lcgf_app = @import("lcgf_app");
const canvas = @import("../../entity/canvas/canvas.zig");

const Instances = lcgf.canvas.Instances;
const Prims = canvas.CanvasPrims;
const Table = canvas.Table;
const KINDS = 6;
const DEAD = canvas.LAYER_DEAD;
const LAYERS = canvas.LAYERS;
/// Palette slots: LCGF's layer byte.
pub const PENS = 256;
const NO_PEN: u8 = 0;

/// What a palette slot draws with: a layer's colour and width, `weight` times, dashed `dash`.
pub const Pen = struct { layer: u8, weight: u8, dash: u8 };

/// One table row's instances: `first .. first + n`.
const Run = struct { first: u32, n: u32 };

/// One canvas table packed into instance rows, with the cursor it follows.
pub const Pack = struct {
    buf: []align(lcgf.mem.column_align) u8 = &.{},
    shapes: Instances = undefined,
    /// Whether `shapes` holds a pack of the table at `cursor`.
    ready: bool = false,
    cursor: canvas.Cursor = .{},
    /// The palette fill bits the rows bake.
    fill: u64 = 0,
    runs: [KINDS]std.ArrayList(Run) = @splat(.empty),
    /// Instances killed since the last whole pack.
    dead: u32 = 0,
    /// Instance rows marked by the last `mark`.
    marked: std.ArrayList(u32) = .empty,
    /// One chain's points, for the polyline and polygon builders.
    pts: std.ArrayList([2]i32) = .empty,
    /// The pens the rows name, by slot: slot `l < LAYERS` is layer `l` solid at weight 1, the
    /// rest as rows first ask for them (`penOf`); kept until a whole pack.
    pens: [PENS]Pen = undefined,
    pens_len: u16 = 0,
    /// The slot of each (layer, weight - 1, dash) past the plain ones; `NO_PEN` when unused.
    slots: [LAYERS][4][16]u8 = undefined,
    /// What made this pack fall short: a row got its layer's plain pen because every slot
    /// was taken (`penOf`), or a label filled the atlas, which starts again empty and leaves
    /// every label stale (`emitText`).
    short: bitpack struct(u8) { pens: bool = false, labels: bool = false, _: u6 = 0 } = .{},
    /// The window's label maker (set by the presenter each frame), and the generation of
    /// its atlas the labels were made at: null when they are bundled-font glyphs.
    labels: lcgf_app.Labels = .{},
    label_gen: ?u32 = null,

    /// Frees the rows and runs.
    pub fn deinit(p: *Pack, gpa: Allocator) void {
        assert(p.buf.len == 0 or p.shapes.len <= p.shapes.cap);
        gpa.free(p.buf);
        for (&p.runs) |*r| r.deinit(gpa);
        p.marked.deinit(gpa);
        p.pts.deinit(gpa);
        p.* = undefined;
    }

    /// Brings the rows up to date with `t` under palette fill bits `fill`. Unchanged table
    /// and fill: no work. Cost O(killed + appended rows), or O(rows) when packing whole.
    pub fn pack(p: *Pack, gpa: Allocator, t: *const Prims, fill: u64) !void {
        const delta = t.changesSince(&p.cursor);
        const gen = labelGen(p.labels);
        const stale = !std.meta.eql(gen, p.label_gen);
        if (p.ready and p.fill == fill and !stale and delta.isEmpty()) return;
        errdefer p.ready = false;
        const whole = !p.ready or p.fill != fill or stale or delta == .rebuild or
            p.dead > p.shapes.len / 2 + 4096;
        if (whole or !try p.follow(gpa, t, delta.rows)) try p.packWhole(gpa, t, fill);
        // A full atlas started again: make every label in the new one (bounded: one empty
        // atlas holds a frame's labels, else they stay as they are for this frame).
        if (p.short.labels) try p.packWhole(gpa, t, fill);
        p.cursor = t.cursor();
        assert(p.ready);
        assert(p.shapes.len <= p.shapes.cap);
    }

    /// The pens in use, slot by slot.
    pub fn pensInUse(p: *const Pack) []const Pen {
        assert(p.pens_len >= LAYERS);
        return p.pens[0..p.pens_len];
    }

    /// Recolours the instances of the rows of each table of `tables` (scene rows) in their
    /// colours, taking the previous marks off; a later table paints over an earlier one.
    /// Cost O(previous + new marks' instances).
    pub fn mark(p: *Pack, gpa: Allocator, tables: []const *const canvas.Marks) !void {
        assert(p.ready);
        assert(tables.len <= 4);
        for (p.marked.items) |i| p.shapes.setColor(i, .transparent);
        p.marked.clearRetainingCapacity();
        for (tables) |marks| {
            const m = marks.rows.slice();
            for (m.items(.kind), m.items(.index), m.items(.color)) |kind, row, color| {
                if (color & 0xff == 0) continue; // alpha 0 draws nothing
                const runs = p.runs[@backingInt(kind)].items;
                if (row >= runs.len) continue;
                const r = runs[row];
                try p.marked.ensureUnusedCapacity(gpa, r.n);
                for (r.first..r.first + r.n) |i| {
                    p.shapes.setColor(@intCast(i), @bitCast(@byteSwap(color)));
                    p.marked.appendAssumeCapacity(@intCast(i));
                }
            }
        }
        assert(p.marked.items.len <= p.shapes.len * 4);
    }

    /// The instance runs of `marks`' rows, in the scene's order and joined where they touch, in
    /// `out`, which was empty (the selection drawn again at a move's offset). A run is a draw
    /// call: everything selected is a few, not one a line and a letter. Cost O(marks log marks).
    pub fn runsOf(p: *const Pack, gpa: Allocator, marks: *const canvas.Marks, out: *std.ArrayList(lcgf.canvas.Range)) !void {
        assert(p.ready);
        const m = marks.rows.slice();
        try out.ensureUnusedCapacity(gpa, m.len);
        for (m.items(.kind), m.items(.index)) |kind, row| {
            const runs = p.runs[@backingInt(kind)].items;
            if (row >= runs.len or runs[row].n == 0) continue;
            out.appendAssumeCapacity(.{ .first = runs[row].first, .count = runs[row].n });
        }
        const Range = lcgf.canvas.Range;
        std.sort.pdq(Range, out.items, {}, struct {
            fn before(_: void, a: Range, b: Range) bool {
                return a.first < b.first;
            }
        }.before);
        var n: usize = 0;
        for (out.items) |r| {
            const last = if (n > 0) &out.items[n - 1] else null;
            // Marked twice, or right after the last one.
            if (last != null and r.first <= last.?.first + last.?.count) {
                last.?.count = @max(last.?.count, r.first + r.count - last.?.first);
                continue;
            }
            out.items[n] = r;
            n += 1;
        }
        out.shrinkRetainingCapacity(n);
        assert(n <= m.len);
    }

    /// Packs every live row of `t` into a buffer sized for them plus slack.
    fn packWhole(p: *Pack, gpa: Allocator, t: *const Prims, fill: u64) !void {
        p.ready = false;
        const need = count(t, fill);
        try p.reserve(gpa, need[0] + need[0] / 8 + 1024, need[1] + need[1] / 8 + 256);
        p.shapes.reset();
        p.marked.clearRetainingCapacity(); // the rows they named are gone
        p.resetPens();
        p.label_gen = labelGen(p.labels);
        p.short.labels = false;
        p.dead = 0;
        p.fill = fill;
        for (&p.runs) |*r| r.clearRetainingCapacity();
        inline for (0..KINDS) |k| try p.append(gpa, t, @fromBackingInt(k), 0);
        assert(p.shapes.len <= need[0]); // a label's glyphs are at most its bytes
        assert(!p.shapes.overflow);
        p.ready = true;
    }

    /// Follows the logged kills and appends; false when the rows would outgrow the capacity.
    fn follow(p: *Pack, gpa: Allocator, t: *const Prims, d: anytype) !bool {
        var need = [2]u32{ 0, 0 };
        for (d.killed) |k| {
            const runs = p.runs[@backingInt(k.kind)].items;
            if (k.row < runs.len) need = add(need, countRow(t, k.kind, k.row, p.fill));
        }
        inline for (0..KINDS) |k| {
            for (d.appended[k].start..d.appended[k].end) |r| {
                need = add(need, countRow(t, @fromBackingInt(k), @intCast(r), p.fill));
            }
        }
        if (p.shapes.len + need[0] > p.shapes.cap) return false;
        if (p.shapes.vert_len + need[1] > p.shapes.vert_cap) return false;
        assert(p.ready);
        p.short.pens = false; // only this follow's rows count
        var dead: u32 = 0;
        defer p.dead += dead;
        for (d.killed) |k| {
            const runs = p.runs[@backingInt(k.kind)].items;
            if (k.row >= runs.len) continue; // appended then killed: packed below
            const r = runs[k.row];
            for (r.first..r.first + r.n) |i| p.shapes.kill(@intCast(i));
            dead += r.n;
            runs[k.row] = try p.emit(gpa, t, k.kind, k.row); // a rewritten label comes back
        }
        inline for (0..KINDS) |k| try p.append(gpa, t, @fromBackingInt(k), d.appended[k].start);
        assert(!p.shapes.overflow);
        // Pens past the palette went plain in follow order: pack whole, in table order. A
        // label that filled the atlas made every label stale: the same.
        return !p.short.pens and !p.short.labels;
    }

    /// Emits rows `from..` of `kind`, recording their runs.
    fn append(p: *Pack, gpa: Allocator, t: *const Prims, kind: Table, from: u32) !void {
        const n: u32 = @intCast(canvas.CanvasPrims.lens(t)[@backingInt(kind)]);
        const runs = &p.runs[@backingInt(kind)];
        assert(runs.items.len == from);
        try runs.ensureTotalCapacity(gpa, n);
        for (from..n) |r| runs.appendAssumeCapacity(try p.emit(gpa, t, kind, @intCast(r)));
        assert(runs.items.len == n);
    }

    /// The plain pens alone: slot `l` is layer `l`, solid, weight 1.
    fn resetPens(p: *Pack) void {
        for (p.pens[0..LAYERS], 0..) |*pen, l| {
            pen.* = .{ .layer = @intCast(l), .weight = 1, .dash = 0 };
        }
        p.pens_len = LAYERS;
        p.short.pens = false;
        p.slots = @splat(@splat(@splat(NO_PEN)));
        assert(p.pens[LAYERS - 1].layer == LAYERS - 1);
    }

    /// The palette slot of `layer` drawn in `style`: interned on first use. A full palette
    /// gives the layer's plain pen (`pens_full`; a whole pack then gives the same rows a
    /// fresh one does). ponytail: 216 extra pens, past them weight and dash are lost; give
    /// rows world widths or a second palette if a design needs more.
    fn penOf(p: *Pack, layer: u8, style: canvas.LineStyle) u8 {
        assert(layer < LAYERS);
        const w = style.weight();
        const d = style.dash();
        if (w == 1 and d == 0) return layer;
        const at = &p.slots[layer][w - 1][d];
        if (at.* != NO_PEN) return at.*;
        if (p.pens_len == PENS) {
            p.short.pens = true;
            return layer;
        }
        at.* = @intCast(p.pens_len);
        p.pens[p.pens_len] = .{ .layer = layer, .weight = w, .dash = d };
        p.pens_len += 1;
        assert(p.pens_len <= PENS);
        return at.*;
    }

    /// Writes row `r` of `kind` as instances at the end; returns its run.
    fn emit(p: *Pack, gpa: Allocator, t: *const Prims, kind: Table, r: u32) !Run {
        const first = p.shapes.len;
        const s = &p.shapes;
        switch (kind) {
            .lines => {
                const l = t.lines.get(r);
                if (l.layer != DEAD) _ = s.segment(.{
                    l.x0,
                    l.y0,
                }, .{ l.x1, l.y1 }, lineOf(p.penOf(l.layer, l.style)));
            },
            .rects => {
                const l = t.rects.get(r);
                if (l.layer != DEAD) {
                    const fill = fills(p.fill, l.layer, l.style);
                    emitRect(s, l, p.penOf(l.layer, l.style), fill);
                }
            },
            .arcs => {
                const a = t.arcs.get(r);
                if (a.layer != DEAD) {
                    const fill = fills(p.fill, a.layer, a.style);
                    emitArc(s, a, p.penOf(a.layer, a.style), fill);
                }
            },
            .polylines, .polygons => {
                const ps = if (kind == .polygons) &t.polygons else &t.polylines;
                const at: ChainAt = .{ .ps = ps, .r = r, .closed = kind == .polygons };
                try emitPoly(p, gpa, at);
            },
            .texts => p.emitText(t, r),
        }
        assert(s.len >= first);
        assert(!s.overflow);
        return .{ .first = first, .n = s.len - first };
    }

    /// Writes label row `r`'s glyphs: in the window's fonts when the pack makes labels so
    /// (`label_gen`), else the bundled font's.
    fn emitText(p: *Pack, t: *const Prims, r: u32) void {
        const l = t.texts.labels.get(r);
        if (l.layer == DEAD) return;
        const c = canvas.chain(t.texts.labels.items(.end), r);
        const row: canvas.Text = .{
            .x = l.x,
            .y = l.y,
            .size = l.size,
            .layer = l.layer,
            .rot = l.rot,
        };
        const labels: lcgf_app.Labels = if (p.label_gen == null) .{} else p.labels;
        writeLabel(&p.shapes, labels, row, t.texts.text.items[c.start..c.end]) catch {
            p.short.labels = true;
        };
    }

    /// Makes the buffer hold `cap` instances and `verts` polygon points.
    fn reserve(p: *Pack, gpa: Allocator, cap: u32, verts: u32) !void {
        if (p.buf.len > 0 and p.shapes.cap >= cap and p.shapes.vert_cap >= verts) return;
        const o: Instances.Options = .{ .colors = true };
        const c = @max(cap, p.capOf() * 2);
        const v = @max(verts, 256);
        const bytes = Instances.requiredBytes(c, v, DIRTY, o);
        const buf = try gpa.alignedAlloc(u8, .fromByteUnits(lcgf.mem.column_align), bytes);
        gpa.free(p.buf);
        p.buf = buf;
        var carver: lcgf.mem.Carver = .{ .buf = buf };
        p.shapes = Instances.init(&carver, c, v, DIRTY, o);
        p.marked.clearRetainingCapacity();
        assert(p.shapes.cap >= cap);
        assert(p.shapes.vert_cap >= verts);
    }

    fn capOf(p: *const Pack) u32 {
        return if (p.buf.len == 0) 0 else p.shapes.cap;
    }
};

/// The generation of the window's label atlas, null when the window draws no real-font labels.
pub fn labelGen(h: lcgf_app.Labels) ?u32 {
    assert(!h.available() or h.text != null); // run fills both
    return if (h.available()) h.generation() else null;
}

/// Appends the glyphs of `bytes` as label row `l` to `s`: `labels`' (the window's fonts), or the
/// bundled font's, one a byte, when it has none. Fails when the window's atlas is full: it starts
/// again empty, and every label made before is stale.
pub fn writeLabel(
    s: *Instances,
    labels: lcgf_app.Labels,
    l: canvas.Text,
    bytes: []const u8,
) error{Full}!void {
    assert(l.size > 0);
    const turns: u2 = @intCast(l.rot % 4);
    // Both writers add each glyph's offset to the origin: one at the end of the i32 range
    // is moved in by the label's length.
    const reach: i64 = @min(@as(i64, l.size) * (@as(i64, @intCast(bytes.len)) + 4), 1 << 30);
    const far: i32 = @intCast(std.math.maxInt(i32) - reach);
    const lx = std.math.clamp(l.x, -far, far);
    const ly = std.math.clamp(l.y, -far, far);
    if (labelGen(labels) == null) {
        // LCGF's bundled font in the window's own atlas (the default `.atlas`).
        const range = (lcgf.protocol.Mono{}).canvasGlyphs(s, bytes, .{ lx, ly }, .{
            .px = @intCast(l.size),
            .layer = l.layer,
            .turns = turns,
        });
        assert(range.count == bytes.len);
        return;
    }
    // The scene anchors a label at its line box's top-left; a font's at its baseline, four
    // fifths of an em below it (turned with the label), as the vector exports put it: capitals
    // stand in the middle of the box, and the box holds what hangs below the line.
    const rise: i32 = @intCast(@divTrunc(@as(i64, l.size) * 4, 5));
    const down_x = [4]i32{ 0, -rise, 0, rise };
    const down_y = [4]i32{ rise, 0, -rise, 0 };
    const o: lcgf_app.text.labels.Label = .{
        .origin = .{ lx + down_x[turns], ly + down_y[turns] },
        .px = @intCast(l.size),
        .layer = l.layer,
        .turns = turns,
    };
    // A label of more glyphs or font changes than the label maker's scratch holds (`≤a≤a…`)
    // is cut to the start of it that fits; the instances were counted a glyph a byte.
    var fit = bytes;
    const first = s.len;
    while (fit.len > 0) {
        const range = labels.label(s, fit, o) catch |e| switch (e) {
            error.Full => return error.Full,
            error.NoSpace => {
                s.len = first; // the glyphs it wrote before the scratch ran out
                var n = fit.len / 2;
                while (n > 0 and fit[n] & 0xc0 == 0x80) n -= 1; // a character's start
                fit = fit[0..n];
                continue;
            },
            error.Unavailable => unreachable, // excluded by `labelGen`
        };
        assert(range.count <= bytes.len);
        return;
    }
}

/// Dirty ranges an `Instances` keeps before it marks everything dirty.
const DIRTY = 64;

fn add(a: [2]u32, b: [2]u32) [2]u32 {
    return .{ a[0] + b[0], a[1] + b[1] };
}

/// Instances and polygon points a whole pack of `t` writes.
fn count(t: *const Prims, fill: u64) [2]u32 {
    var n = [2]u32{ 0, 0 };
    defer assert(n[1] <= t.polygons.points.len);
    inline for (0..KINDS) |k| {
        const len = t.lens()[k];
        for (0..len) |r| n = add(n, countRow(t, @fromBackingInt(k), @intCast(r), fill));
    }
    return n;
}

/// Instances and polygon points row `r` of `kind` writes (none when dead).
fn countRow(t: *const Prims, kind: Table, r: u32, fill: u64) [2]u32 {
    switch (kind) {
        .lines => return .{ @intFromBool(t.lines.items(.layer)[r] != DEAD), 0 },
        .rects => {
            const l = t.rects.get(r);
            if (l.layer == DEAD) return .{ 0, 0 };
            if (l.style.dash() == 0) return .{ 1, 0 };
            return .{ 4 + @as(u32, @intFromBool(fills(fill, l.layer, l.style))), 0 };
        },
        .arcs => {
            const a = t.arcs.get(r);
            if (a.layer == DEAD) return .{ 0, 0 };
            const disc = fullTurn(a.sweep) and fills(fill, a.layer, a.style);
            return .{ 1 + @as(u32, @intFromBool(disc and a.style.dash() > 0)), 0 };
        },
        .polylines, .polygons => {
            const ps = if (kind == .polygons) &t.polygons else &t.polylines;
            const ch = ps.chains.get(r);
            if (ch.layer == DEAD) return .{ 0, 0 };
            const m = canvas.chain(ps.chains.items(.end), r).len();
            assert(m >= 2);
            if (kind == .polylines) return .{ m - 1, 0 };
            const f = fills(fill, ch.layer, ch.style);
            return .{ m + @intFromBool(f), if (f) m else 0 };
        },
        .texts => {
            if (t.texts.labels.items(.layer)[r] == DEAD) return .{ 0, 0 };
            return .{ canvas.chain(t.texts.labels.items(.end), r).len(), 0 };
        },
    }
}

/// The pen rule: a closed shape fills when its layer or its style fills.
fn fills(fill: u64, layer: u8, style: canvas.LineStyle) bool {
    assert(layer < canvas.LAYERS);
    return (fill >> @intCast(layer)) & 1 != 0 or style.fills();
}

fn fullTurn(sweep: i32) bool {
    return @abs(sweep) >= 360_000;
}

fn lineOf(pen: u8) Instances.Line {
    comptime assert(PENS - 1 == std.math.maxInt(u8)); // every slot fits the layer byte
    return .{ .layer = pen, .cap = .round };
}

fn emitRect(s: *Instances, l: canvas.Line, pen: u8, fill: bool) void {
    assert(l.layer < canvas.LAYERS);
    assert(l.style.isPacked());
    const lo = [2]i32{ @min(l.x0, l.x1), @min(l.y0, l.y1) };
    const hi = [2]i32{ @max(l.x0, l.x1), @max(l.y0, l.y1) };
    if (l.style.dash() == 0) {
        _ = s.rect(lo, hi, .{ .layer = pen, .fill = fill, .stroke = true });
        return;
    }
    if (fill) _ = s.rect(lo, hi, .{ .layer = pen, .fill = true, .stroke = false });
    // Dashes run clockwise from the top-left corner along the perimeter.
    const ring = [5][2]i32{ lo, .{ hi[0], lo[1] }, hi, .{ lo[0], hi[1] }, lo };
    _ = s.polyline(&ring, lineOf(pen));
}

fn emitArc(s: *Instances, a: canvas.Arc, pen: u8, fill: bool) void {
    assert(a.r >= 0);
    assert(a.layer < canvas.LAYERS);
    const c = [2]i32{ a.cx, a.cy };
    const r: u32 = @intCast(a.r);
    if (fullTurn(a.sweep) and fill) {
        const solid = a.style.dash() == 0;
        _ = s.circle(c, r, .{ .layer = pen, .fill = true, .stroke = solid });
        if (solid) return;
    }
    const deg = std.math.pi / 180_000.0;
    _ = s.arc(c, r, .{
        .layer = pen,
        .start = @floatCast(@as(f64, @floatFromInt(a.start)) * deg),
        .sweep = @floatCast(@as(f64, @floatFromInt(a.sweep)) * deg),
        .cap = .round,
    });
}

/// One chain of a polyline or polygon table.
const ChainAt = struct { ps: *const canvas.Polys, r: u32, closed: bool };

fn emitPoly(p: *Pack, gpa: Allocator, at: ChainAt) !void {
    const s = &p.shapes;
    const pts = &p.pts;
    const ch = at.ps.chains.get(at.r);
    if (ch.layer == DEAD) return;
    const span = canvas.chain(at.ps.chains.items(.end), at.r);
    const m = span.len();
    assert(m >= 2);
    try pts.resize(gpa, m + 1);
    for (pts.items[0..m], span.start..span.end) |*q, j| {
        q.* = .{ at.ps.points.items(.x)[j], at.ps.points.items(.y)[j] };
    }
    const pen = lineOf(p.penOf(ch.layer, ch.style));
    if (!at.closed) {
        _ = s.polyline(pts.items[0..m], pen);
        return;
    }
    if (fills(p.fill, ch.layer, ch.style)) {
        _ = s.polygon(pts.items[0..m], .{ .layer = ch.layer, .stroke = false });
    }
    pts.items[m] = pts.items[0];
    _ = s.polyline(pts.items[0 .. m + 1], pen);
    assert(pts.items.len == m + 1);
}
