//! Symbols as instances stamp them: one cell's primitives in symbol-local coordinates (`SymPrims`),
//! the per-cell cache the scene reads (`Symbols`), and the attribute and text-metric helpers every
//! drawing step shares. A symbol's texts keep their parsed template (`{W}`), owned here. Allocation
//! failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const canvas = @import("../canvas/canvas.zig");
const doc = @import("../doc/doc.zig");
const expr = @import("../expr/expr.zig");
const format = @import("../format/format.zig");

const LineStyle = canvas.LineStyle;
const Document = doc.Document;
const DocHandle = doc.open.DocHandle;
const Span = doc.Span;
const Orient = format.Orient;

/// A point in milli-units.
pub const Pt = [2]i32;
/// One xschem unit in milli-units.
pub const UNIT: i32 = 1000;
/// Canvas text height per unit of a `size` attribute (xschem's 0.4 ≈ 20 units).
const TEXT_PER_SIZE: f64 = 50_000.0;
/// Half side of a pin square.
pub const PIN_HALF: i32 = 2_500;

/// A symbol line or rect: `[x0, y0, x1, y1]`.
const SymLine = struct { c: [4]i32, layer: u8, style: LineStyle };
/// A symbol arc: `[cx, cy, r, start, sweep]` (milli-degrees).
const SymArc = struct { c: [5]i32, layer: u8, style: LineStyle };
/// A symbol poly: points `points[start..end]`.
const SymPoly = struct { start: u32, end: u32, closed: bool, layer: u8, style: LineStyle };

/// A symbol text: its anchor, size, layer, orientation, raw bytes (`raw[raw_start..][0..len]`
/// of its `SymPrims`) and the parsed template when the text holds `{` and parses.
pub const SymText = struct {
    at: Pt,
    size: i32,
    raw_start: u32,
    raw_len: u32,
    template: ?expr.Template,
    layer: u8,
    hcenter: bool,
    orient: Orient,
};

/// One cell's symbol in symbol-local coordinates: what every instance of it stamps.
pub const SymPrims = struct {
    lines: std.ArrayList(SymLine) = .empty,
    rects: std.ArrayList(SymLine) = .empty,
    arcs: std.ArrayList(SymArc) = .empty,
    polys: std.ArrayList(SymPoly) = .empty,
    points: std.ArrayList(Pt) = .empty,
    texts: std.ArrayList(SymText) = .empty,
    raw: std.ArrayList(u8) = .empty,
    pins: std.ArrayList(Pt) = .empty,
    bbox: [4]i32 = @splat(0),

    /// Frees every column and template.
    pub fn deinit(p: *SymPrims, gpa: Allocator) void {
        assert(p.points.items.len >= 2 * p.polys.items.len);
        assert(p.bbox[0] <= p.bbox[2]);
        for (p.texts.items) |*t| if (t.template) |*tpl| tpl.deinit(gpa);
        inline for (.{ "lines", "rects", "arcs", "polys", "points", "texts", "raw", "pins" }) |f| {
            @field(p, f).deinit(gpa);
        }
        p.* = undefined;
    }

    /// The raw bytes of text `t`.
    pub fn rawOf(p: *const SymPrims, t: *const SymText) []const u8 {
        assert(t.raw_start + t.raw_len <= p.raw.items.len);
        return p.raw.items[t.raw_start..][0..t.raw_len];
    }

    /// The points of poly `q`.
    pub fn pointsOf(p: *const SymPrims, q: SymPoly) []const Pt {
        assert(q.start <= q.end);
        assert(q.end <= p.points.items.len);
        return p.points.items[q.start..q.end];
    }
};

/// One cache row: the source drawn (an open document, or the indexed symbol when `h` is
/// null, epoch 0) and its primitives.
const Entry = struct { h: ?DocHandle, epoch: u32, prims: SymPrims };

/// Symbol primitives per indexed cell row, rebuilt when the cell's source changes.
pub const Symbols = struct {
    rows: std.ArrayList(?Entry) = .empty,
    /// Advances whenever an entry changes; part of the scene's built key.
    epoch: u32 = 0,

    /// Frees every entry.
    pub fn deinit(s: *Symbols, gpa: Allocator) void {
        s.dropAll(gpa);
        s.rows.deinit(gpa);
        s.* = undefined;
    }

    /// Drops every entry (the library rows shifted); the epoch keeps advancing, so no scene
    /// built from the old entries matches again.
    pub fn clear(s: *Symbols, gpa: Allocator) void {
        const before = s.epoch;
        defer assert(s.rows.items.len == 0);
        s.dropAll(gpa);
        s.rows.clearRetainingCapacity();
        s.epoch +%= 1;
        assert(s.epoch != before);
    }

    /// Makes cell `row`'s entry current for `d`: open document `h` at edit `epoch`, or the
    /// indexed symbol (`h == null`, epoch 0). Rebuilds and advances `epoch` only when that
    /// source changed.
    pub fn refresh(
        s: *Symbols,
        gpa: Allocator,
        row: u32,
        h: ?DocHandle,
        epoch: u32,
        d: *const Document,
    ) Allocator.Error!void {
        assert(h != null or epoch == 0);
        if (s.rows.items.len <= row) try s.rows.appendNTimes(gpa, null, row + 1 - s.rows.items.len);
        const slot = &s.rows.items[row];
        if (slot.*) |*e| {
            if (std.meta.eql(e.h, h) and e.epoch == epoch) return;
        }
        var prims = try symPrims(gpa, d);
        errdefer prims.deinit(gpa);
        if (d.graphics.len == 0 and prims.pins.items.len > 0) try plainBox(gpa, &prims);
        if (slot.*) |*e| e.prims.deinit(gpa);
        slot.* = .{ .h = h, .epoch = epoch, .prims = prims };
        s.epoch +%= 1;
        assert(slot.* != null);
    }

    /// Makes every cell the document `h` instantiates current, as an open editor does (the
    /// project's open document or indexed symbol, epoch 0). `scratch` holds the sorted cell
    /// list and is not freed here.
    pub fn refreshAll(
        s: *Symbols,
        gpa: Allocator,
        scratch: Allocator,
        p: *const doc.project.Project,
        h: DocHandle,
    ) Allocator.Error!void {
        const d = p.doc(h) orelse return;
        return s.refreshOf(gpa, scratch, p, h, d);
    }

    /// `refreshAll` of `d`, a version of document `h` that is not its open one (a staged edit's
    /// may instantiate cells the open one does not).
    pub fn refreshOf(
        s: *Symbols,
        gpa: Allocator,
        scratch: Allocator,
        p: *const doc.project.Project,
        h: DocHandle,
        d: *const Document,
    ) Allocator.Error!void {
        const cells = try scratch.dupe(doc.Sym, d.instances.items(.cell));
        std.mem.sort(doc.Sym, cells, {}, struct {
            fn less(_: void, x: doc.Sym, y: doc.Sym) bool {
                return @backingInt(x) < @backingInt(y);
            }
        }.less);
        for (cells, 0..) |c, i| {
            if (i > 0 and cells[i - 1] == c) continue;
            const row = p.resolve(h, d.strings.get(c)) catch continue;
            const iface = p.interface(row) orelse continue;
            try s.refresh(gpa, row, p.openHandle(row), 0, iface);
        }
    }

    /// Caches cell `row`'s symbol (as `refreshAll` does) when it is not cached yet; nothing
    /// for a cell the project has no symbol for.
    pub fn ensure(
        s: *Symbols,
        gpa: Allocator,
        p: *const doc.project.Project,
        row: u32,
    ) Allocator.Error!void {
        if (s.get(row) != null) return;
        const iface = p.interface(row) orelse return;
        try s.refresh(gpa, row, p.openHandle(row), 0, iface);
    }

    /// Cell `row`'s primitives, when cached.
    pub fn get(s: *const Symbols, row: u32) ?*const SymPrims {
        if (row >= s.rows.items.len) return null;
        const e = &(s.rows.items[row] orelse return null);
        return &e.prims;
    }

    fn dropAll(s: *Symbols, gpa: Allocator) void {
        for (s.rows.items) |*r| if (r.*) |*e| e.prims.deinit(gpa);
        assert(s.rows.items.len <= std.math.maxInt(u32));
    }
};

/// The first value of attribute `key` in `span` (`""` for a key with no value).
pub fn attr(d: *const Document, span: Span, key: []const u8) ?[]const u8 {
    const v = d.pool.findAttr(&d.strings, span, key) orelse return null;
    if (v.len == 0) return "";
    return d.strings.get(v[0]);
}

/// The `layer` attribute when it names a drawing layer (`< 22`), else `default`.
pub fn layerAttr(d: *const Document, span: Span, default: u8) u8 {
    assert(default < 22);
    const v = attr(d, span, "layer") orelse return default;
    const l = parseU8(v) orelse return default;
    const out = if (l < 22) l else default;
    assert(out < 22);
    return out;
}

/// The `width`, `dash` and `fill` stroke attributes: a value that is not a finite number reads as
/// absent; the rest rounds and clamps in `LineStyle.new`.
pub fn styleAttr(d: *const Document, span: Span) LineStyle {
    const st = LineStyle.new(numAttr(d, span, "width", 1), numAttr(d, span, "dash", 0));
    const fill = attr(d, span, "fill") orelse "";
    return if (std.mem.eql(u8, fill, "true")) st.filled() else st;
}

/// A text size in milli-units from a `size` attribute (`default` when absent or not a
/// number), clamped to `[0.01, 100]` units of `TEXT_PER_SIZE`.
pub fn sizeOf(text: ?[]const u8, default: f64) i32 {
    assert(default > 0);
    var s = if (text) |t| parseF64(t) orelse default else default;
    // The default draws instead.
    if (std.math.isNan(s)) s = default;
    const size: i32 = @intFromFloat(std.math.clamp(s, 0.01, 100.0) * TEXT_PER_SIZE);
    assert(size > 0);
    return size;
}

/// The advances of the canvas's face (`assets/fonts/NotoSans-UI.ttf`), in thousandths of an em,
/// from the space to `~`; a character past them counts as `WIDE`.
// zig fmt: off
const ADVANCE = [_]u16{
    260, 269, 408, 646, 572, 831, 732, 225, 300, 300, 551, 572, 268, 322, 268, 372, 572, 572, 572,
    572, 572, 572, 572, 572, 572, 572, 268, 268, 572, 572, 572, 434, 899, 639, 650, 632, 730, 556,
    519, 728, 741, 339, 273, 619, 524, 907, 760, 781, 605, 781, 622, 549, 556, 731, 600, 930, 586,
    566, 572, 329, 372, 329, 572, 444, 281, 561, 615, 480, 615, 564, 344, 615, 618, 258, 258, 534,
    258, 935, 618, 605, 615, 615, 413, 479, 361, 618, 508, 786, 529, 510, 470, 380, 551, 380, 572,
};
// zig fmt: on
const WIDE = 600;

/// The box `(w, h)` of a line of text: its letters' advances (kerning takes a little off) by an em.
pub fn textSize(size: i32, text: []const u8) [2]i32 {
    assert(size >= 0);
    comptime assert(ADVANCE.len == '~' - ' ' + 1);
    var sum: i64 = 0;
    for (text) |c| {
        if (c & 0xc0 == 0x80) continue; // the rest of a character already counted
        sum += if (c >= ' ' and c <= '~') ADVANCE[c - ' '] else WIDE;
    }
    if (text.len == 0) sum = WIDE;
    const w = @divTrunc(@as(i128, size) * sum, 1000);
    return .{ @intCast(@min(w, std.math.maxInt(i32))), size };
}

/// The far corner of a `(w, h)` text box from its anchor after `rot` clockwise turns.
pub fn rotatedExtent(wh: [2]i32, rot: u8) [2]i32 {
    const w = wh[0];
    const h = wh[1];
    assert(w != std.math.minInt(i32));
    assert(h != std.math.minInt(i32));
    return switch (rot % 4) {
        0 => .{ w, h },
        1 => .{ -h, w },
        2 => .{ -w, -h },
        else => .{ h, -w },
    };
}

/// Where text `s` turned `rot` quarter turns about `at` is drawn from, and its drawn turns; null
/// when it draws nothing.
pub fn textStart(at: Pt, size: i32, s: []const u8, rot: u8) ?struct { Pt, u8 } {
    if (s.len == 0 or size <= 0) return null;
    const r = rot % 4;
    assert(r < 4);
    if (r < 2) return .{ at, r };
    const e = rotatedExtent(textSize(size, s), r);
    assert(r - 2 < 2);
    return .{ .{ at[0] +| e[0], at[1] +| e[1] }, r - 2 };
}

/// Where a symbol text turned `rot` with its anchor at `q` starts: the anchor; half its width back
/// for `hcenter`; its whole width back under a mirror.
pub fn symTextAt(q: Pt, t: *const SymText, text: []const u8, rot: u8, mirrored: bool) Pt {
    if (!t.hcenter and !mirrored) return q;
    const w = textSize(t.size, text)[0];
    const back = if (t.hcenter) @divTrunc(w, 2) else w;
    assert(back >= 0);
    const d = rotatedExtent(.{ -back, 0 }, rot);
    assert(@abs(d[0]) + @abs(d[1]) == back);
    return .{ q[0] +| d[0], q[1] +| d[1] };
}

/// The symbol primitives of a cell document: its rank-2 graphics and its pins.
pub fn symPrims(gpa: Allocator, d: *const Document) Allocator.Error!SymPrims {
    var p: SymPrims = .{};
    errdefer p.deinit(gpa);
    const max = std.math.maxInt(i32);
    const min = std.math.minInt(i32);
    var bbox = [4]i32{ max, max, min, min };
    const g = d.graphics.slice();
    for (0..g.len) |i| try graphic(gpa, &p, d, g.get(i), &bbox);
    const pins = d.pins.slice();
    try p.pins.ensureTotalCapacity(gpa, pins.len);
    for (pins.items(.x), pins.items(.y)) |x, y| {
        p.pins.appendAssumeCapacity(.{ x, y });
        grow(&bbox, x -| PIN_HALF, y -| PIN_HALF);
        grow(&bbox, x +| PIN_HALF, y +| PIN_HALF);
    }
    if (bbox[0] > bbox[2]) bbox = .{ -5 * UNIT, -5 * UNIT, 5 * UNIT, 5 * UNIT };
    assert(bbox[0] <= bbox[2]);
    assert(bbox[1] <= bbox[3]);
    assert(p.pins.items.len == pins.len);
    p.bbox = bbox;
    return p;
}

fn graphic(
    gpa: Allocator,
    p: *SymPrims,
    d: *const Document,
    g: doc.tables.GraphicOps.Row,
    bbox: *[4]i32,
) Allocator.Error!void {
    const c = d.pool.coords.items[g.coords.start..g.coords.end()];
    assert(c.len >= 2);
    const layer = layerAttr(d, g.attrs, 4);
    const style = styleAttr(d, g.attrs);
    switch (g.shape) {
        .line, .rect => {
            const l: SymLine = .{ .c = c[0..4].*, .layer = layer, .style = style };
            try (if (g.shape == .line) &p.lines else &p.rects).append(gpa, l);
            grow(bbox, c[0], c[1]);
            grow(bbox, c[2], c[3]);
        },
        .arc, .circle => {
            const arc = g.shape == .arc;
            const start = if (arc) degreesMilli(d, g.angles[0]) else 0;
            const sweep = if (arc) degreesMilli(d, g.angles[1]) else 360_000;
            const a = [5]i32{ c[0], c[1], @max(c[2], 0), start, sweep };
            try p.arcs.append(gpa, .{ .c = a, .layer = layer, .style = style });
            grow(bbox, c[0] -| c[2], c[1] -| c[2]);
            grow(bbox, c[0] +| c[2], c[1] +| c[2]);
        },
        .poly => {
            assert(c.len >= 4); // a poly has two points or more (E029)
            const start: u32 = @intCast(p.points.items.len);
            try p.points.ensureUnusedCapacity(gpa, c.len / 2);
            var k: usize = 0;
            while (k + 1 < c.len) : (k += 2) {
                p.points.appendAssumeCapacity(.{ c[k], c[k + 1] });
                grow(bbox, c[k], c[k + 1]);
            }
            const closed = std.mem.eql(u8, attr(d, g.attrs, "closed") orelse "", "true");
            const end: u32 = @intCast(p.points.items.len);
            try p.polys.append(gpa, .{
                .start = start,
                .end = end,
                .closed = closed,
                .layer = layer,
                .style = style,
            });
        },
        .stext => {
            try stext(gpa, p, d, g, c[0..2].*);
            grow(bbox, c[0], c[1]);
        },
        else => unreachable, // the graphics table holds the six graphic kinds only
    }
}

/// Draws a cell that has pins and no symbol yet as a named box through them, so that an instance
/// of it is seen, picked and read.
fn plainBox(gpa: Allocator, p: *SymPrims) Allocator.Error!void {
    assert(p.lines.items.len + p.rects.items.len + p.texts.items.len == 0);
    const least = 20 * UNIT;
    const b = &p.bbox;
    b.* = .{ b[0] +| PIN_HALF, b[1] +| PIN_HALF, b[2] -| PIN_HALF, b[3] -| PIN_HALF };
    if (b[2] -| b[0] < least) b[2] = b[0] +| 2 * least;
    if (b[3] -| b[1] < least) b[3] = b[1] +| least;
    try p.rects.append(gpa, .{ .c = b.*, .layer = 4, .style = .new(1, 0) });
    const x = b[0] +| 4 * UNIT;
    try words(gpa, p, "{name}", .{ x, b[1] -| 12 * UNIT }, sizeOf("0.2", 0.2));
    try words(gpa, p, "{cell}", .{ x, b[1] +| 4 * UNIT }, sizeOf("0.2", 0.2));
    b[1] -|= 12 * UNIT;
}

/// One left-aligned text line of `plainBox`.
fn words(
    gpa: Allocator,
    p: *SymPrims,
    raw: []const u8,
    at: Pt,
    size: i32,
) Allocator.Error!void {
    const start: u32 = @intCast(p.raw.items.len);
    try p.raw.appendSlice(gpa, raw);
    var template = try templateOf(gpa, raw);
    errdefer if (template) |*t| t.deinit(gpa);
    try p.texts.append(gpa, .{
        .at = at,
        .size = size,
        .raw_start = start,
        .raw_len = @intCast(raw.len),
        .template = template,
        .layer = 3,
        .hcenter = false,
        .orient = .R0,
    });
}

/// The parsed template of text `raw`; null: it has none, or draws raw because it does not parse.
fn templateOf(gpa: Allocator, raw: []const u8) Allocator.Error!?expr.Template {
    if (std.mem.indexOfScalar(u8, raw, '{') == null) return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var diag = expr.Diag.init(arena.allocator());
    return expr.Template.parse(gpa, raw, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

fn stext(
    gpa: Allocator,
    p: *SymPrims,
    d: *const Document,
    g: doc.tables.GraphicOps.Row,
    at: Pt,
) Allocator.Error!void {
    const raw = d.strings.get(g.text);
    assert(g.shape == .stext);
    const start: u32 = @intCast(p.raw.items.len);
    try p.raw.appendSlice(gpa, raw);
    var template = try templateOf(gpa, raw);
    errdefer if (template) |*t| t.deinit(gpa);
    try p.texts.append(gpa, .{
        .at = at,
        .size = sizeOf(attr(d, g.attrs, "size"), 0.3),
        .raw_start = start,
        .raw_len = @intCast(raw.len),
        .template = template,
        .layer = layerAttr(d, g.attrs, 3),
        .hcenter = attr(d, g.attrs, "hcenter") != null,
        .orient = g.orient,
    });
    assert(p.raw.items.len == start + raw.len);
}

fn grow(b: *[4]i32, x: i32, y: i32) void {
    b[0] = @min(b[0], x);
    b[1] = @min(b[1], y);
    b[2] = @max(b[2], x);
    b[3] = @max(b[3], y);
}

fn degreesMilli(d: *const Document, s: doc.Sym) i32 {
    const v = parseF64(d.strings.get(s)) orelse 0;
    return satF64(v * 1000.0);
}

/// `v` rounded toward zero into the `i32` range (NaN → 0), as Rust's `as` does.
pub fn satF64(v: f64) i32 {
    if (std.math.isNan(v)) return 0;
    const c = std.math.clamp(v, std.math.minInt(i32), std.math.maxInt(i32));
    return @intFromFloat(c);
}

/// Rust's `str::parse::<f64>` for the forms files hold (decimal, exponent, sign); null for
/// anything else. ponytail: hex floats and `_` are refused, not parsed as std would.
pub fn parseF64(s: []const u8) ?f64 {
    if (s.len == 0 or std.mem.indexOfAny(u8, s, "_xX") != null) return null;
    return std.fmt.parseFloat(f64, s) catch null;
}

/// Rust's `str::parse::<u8>`: an optional `+`, then decimal digits.
fn parseU8(s: []const u8) ?u8 {
    const body = if (s.len > 0 and s[0] == '+') s[1..] else s;
    if (body.len == 0) return null;
    var v: u32 = 0;
    for (body) |ch| {
        if (ch < '0' or ch > '9') return null;
        v = v * 10 + (ch - '0');
        if (v > 255) return null;
    }
    return @intCast(v);
}

fn numAttr(d: *const Document, span: Span, key: []const u8, absent: u8) u8 {
    const v = parseF64(attr(d, span, key) orelse return absent) orelse return absent;
    if (!std.math.isFinite(v)) return absent;
    return @intFromFloat(std.math.clamp(@round(v), 0, 255));
}

test "text metrics: boxes turn, upside-down text starts from the far corner" {
    try std.testing.expectEqual([2]i32{ 1656, 1000 }, textSize(1000, "abc"));
    try std.testing.expectEqual([2]i32{ 1200, 1000 }, textSize(1000, "\u{b5}\u{3a9}"));
    try std.testing.expectEqual([2]i32{ 600, 1000 }, textSize(1000, ""));
    try std.testing.expectEqual([2]i32{ -1000, 1800 }, rotatedExtent(.{ 1800, 1000 }, 1));
    try std.testing.expectEqual(@as(?struct { Pt, u8 }, null), textStart(.{ 0, 0 }, 1000, "", 0));
    const s = textStart(.{ 10, 20 }, 1000, "abc", 2).?;
    try std.testing.expectEqual(Pt{ 10 - 1656, 20 - 1000 }, s[0]);
    try std.testing.expectEqual(@as(u8, 0), s[1]);
    try std.testing.expectEqual(@as(i32, 15_000), sizeOf("0.3", 0.4));
    try std.testing.expectEqual(@as(i32, 20_000), sizeOf("big", 0.4));
    try std.testing.expectEqual(@as(?u8, 7), parseU8("+7"));
    try std.testing.expectEqual(@as(?u8, null), parseU8("256"));
}

test "a cell with pins and no drawing gets a named box; one with a drawing keeps its own" {
    const gpa = std.testing.allocator;
    var why: std.ArrayList(u8) = .empty;
    defer why.deinit(gpa);
    const head = "schemify 1 shcomp\n\npin a in 0 0\npin y out 60 0\n\n";
    for ([_][]const u8{ "", "line 0 0 60 0\n\n" }, [_]usize{ 1, 0 }) |drawn, rects| {
        const text = try std.mem.concat(gpa, u8, &.{ head, "impl sch schematic\n\n", drawn });
        defer gpa.free(text);
        var d = try Document.fromText(gpa, text, 1, &why);
        defer d.deinit(gpa);
        var s: Symbols = .{};
        defer s.deinit(gpa);
        try s.refresh(gpa, 0, null, 0, &d);
        const p = s.get(0).?;
        try std.testing.expectEqual(rects, p.rects.items.len);
        try std.testing.expectEqual(2 * rects, p.texts.items.len);
    }
}

test "the advances are those of the face the canvas draws with" {
    const gpa = std.testing.allocator;
    const face = @import("../exports/face.zig");
    var all: [ADVANCE.len]u8 = undefined;
    for (&all, ' '..) |*c, i| c.* = @intCast(i);
    var glyphs: std.ArrayList(face.Glyph) = .empty;
    defer glyphs.deinit(gpa);
    try face.glyphs(gpa, &all, &glyphs);
    const upem = face.info(0).upem;
    for (glyphs.items, ADVANCE) |g, want| {
        try std.testing.expectEqual(want, @divTrunc(@as(u32, g.advance) * 1000 + upem / 2, upem));
    }
}
