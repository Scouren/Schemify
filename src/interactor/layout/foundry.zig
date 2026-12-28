//! What a drawn GDS puts over the kit's own cells: a legality guard, not a design rule. A shape
//! of the block on a device layer (diffusion, tap, poly, contact) that adds area inside the
//! devices of a placed foundry cell changes that cell; no deck and no LVS is sure to say so.
//! Metal is not looked at: routing over and into a cell is how it is used, shorts are LVS's.
//!
//! A foundry cell is a placed structure the kit ships by that name: a `<name>.mag` in one of its
//! `libs.ref/<library>/maglef` directories (`mag` when a library has no `maglef`). Names only:
//! no kit file is read. A kit without those, or whose layers `tech.zig` does not know, is not
//! checked, and the result says so (`checked`).
//!
//! References are placed with mirroring, quarter turns and arrays. Bounds: `STEPS_MAX` elements
//! visited and pairs compared in all, `DEPTH_MAX` levels, `HITS_MAX` hits; past one, `cut`.
//! ponytail: other angles and magnifications place by translation, and an outline that is not
//! rectilinear is its bounding box; a real polygon clip if a kit needs it.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per check, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const gds = @import("../gds/gds.zig");
const report_gds = @import("report_gds.zig");
const tech = @import("tech.zig");
const flat = @import("shapes.zig");

/// Most hits one result keeps.
pub const HITS_MAX: usize = 64;
/// Reference levels followed.
const DEPTH_MAX: u8 = 16;
/// Elements visited, plus pairs of rectangles compared.
const STEPS_MAX: usize = 1 << 22;
/// Structures of one file looked up in the kit.
const NAMES_MAX: usize = 1 << 12;

/// One place where the block draws over foundry cell `cell`: nm, x0 y0 x1 y1.
pub const Hit = struct { cell: []const u8, box_nm: [4]i32 };

/// The guard's answer; `checked` is false when the kit does not say what its cells are.
pub const Result = struct { hits: []const Hit = &.{}, checked: bool = false, cut: bool = false };

/// x0, y0, x1, y1.
pub const Rect = [4]i64;
const Layer = tech.Layer;
/// A drawn rectangle, and the placed foundry cell it belongs to (null: the block's own).
const Drawn = struct { layer: u8, r: Rect };

/// What GDS `bytes` draws over the cells of the kit at `kit_dir`; a stream that does not parse is
/// the caller's to report and has no hits here.
pub fn over(io: Io, a: Allocator, bytes: []const u8, kit_dir: []const u8) Allocator.Error!Result {
    if (kit_dir.len == 0) return .{};
    const layers = layersOf(std.fs.path.basename(kit_dir)) orelse return .{};
    var lib: gds.Library = .{};
    if (try report_gds.parse(a, bytes, &lib) != null) return .{};
    const foundry = try a.alloc(bool, lib.structs.len);
    if (!try shipped(io, a, &lib, kit_dir, foundry)) return .{};
    return find(a, &lib, foundry, &layers);
}

/// `hits` as the evidence keeps them: a JSON array of `{cell, box_nm}`.
pub fn hitsJson(a: Allocator, hits: []const Hit) Allocator.Error![]const u8 {
    assert(hits.len <= HITS_MAX);
    var out: std.Io.Writer.Allocating = .init(a);
    std.json.Stringify.value(hits, .{}, &out.writer) catch return error.OutOfMemory;
    assert(out.written().len >= 2);
    return out.written();
}

/// The shapes of GDS `bytes` that are the project's own into the empty `out` (rows in `a`): what
/// is inside the cells the kit at `kit_dir` ships ("": no kit) is left out. Why not, or null: the
/// stream does not parse, or the kit does not say which cells are its own.
pub fn ownShapes(
    io: Io,
    a: Allocator,
    bytes: []const u8,
    kit_dir: []const u8,
    out: *flat.Flat,
) Allocator.Error!?[]const u8 {
    var lib: gds.Library = .{};
    if (try report_gds.parse(a, bytes, &lib)) |why| return why;
    if (kit_dir.len == 0) {
        try flat.flatten(a, &lib, out);
        return null;
    }
    const skip = try a.alloc(bool, lib.structs.len);
    // Past `NAMES_MAX` a structure is not looked up: it is not known to be the project's own.
    if (lib.structs.len > NAMES_MAX or !try shipped(io, a, &lib, kit_dir, skip)) {
        return "the kit does not say which cells are its own, and a kit's layout is never " ++
            "shown: layout.read gives the facts";
    }
    try flat.flattenOwn(a, &lib, skip, out);
    return null;
}

/// The device layers of the kit named `kit`; null for one `tech.zig` does not know.
fn layersOf(kit: []const u8) ?[4]Layer {
    for (tech.TECHS) |k| if (std.mem.indexOf(u8, kit, k.name) != null)
        return .{ k.diff, k.tap, k.poly, k.cont };
    return null;
}

/// Which of `lib`'s structures the kit ships, into `out`; false when it ships no list of its cells.
fn shipped(
    io: Io,
    a: Allocator,
    lib: *const gds.Library,
    kit_dir: []const u8,
    out: []bool,
) Allocator.Error!bool {
    assert(out.len == lib.structs.len);
    @memset(out, false);
    const root = try std.fs.path.join(a, &.{ kit_dir, "libs.ref" });
    var d = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return false;
    defer d.close(io);
    var dirs: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (dirs.items.len < 64) { // ends: the directory's entries, or 64 libraries
        const e = (it.next(io) catch break) orelse break;
        for ([_][]const u8{ "maglef", "mag" }) |kind| {
            const sub = try std.fs.path.join(a, &.{ e.name, kind });
            d.access(io, sub, .{}) catch continue;
            try dirs.append(a, sub);
            break;
        }
    }
    const names = lib.structs.items(.name);
    for (names[0..@min(names.len, NAMES_MAX)], out[0..@min(names.len, NAMES_MAX)]) |n, *o| {
        const name = lib.str(n);
        if (name.len == 0 or std.mem.indexOfAny(u8, name, "/\\\x00") != null) continue;
        for (dirs.items) |dir| {
            const file = try std.fmt.allocPrint(a, "{s}/{s}.mag", .{ dir, name });
            d.access(io, file, .{}) catch continue;
            o.* = true;
            break;
        }
    }
    return dirs.items.len > 0;
}

/// A placement: mirror about x, then quarter turns, then a shift.
pub const Place = struct {
    mirror: bool = false,
    turns: u2 = 0,
    x: i64 = 0,
    y: i64 = 0,

    /// Where point (`x`, `y`) lies.
    pub fn point(p: Place, x: i64, y: i64) [2]i64 {
        const my = if (p.mirror) -y else y;
        const r: [2]i64 = switch (p.turns) {
            0 => .{ x, my },
            1 => .{ -my, x },
            2 => .{ -x, -my },
            3 => .{ my, -x },
        };
        return .{ r[0] + p.x, r[1] + p.y };
    }

    /// Where `r` lies.
    pub fn rect(p: Place, r: Rect) Rect {
        const u = p.point(r[0], r[1]);
        const v = p.point(r[2], r[3]);
        return .{ @min(u[0], v[0]), @min(u[1], v[1]), @max(u[0], v[0]), @max(u[1], v[1]) };
    }

    /// `inner`, as it lies in what `p` places.
    pub fn then(p: Place, inner: Place) Place {
        const at = p.point(inner.x, inner.y);
        const turns = if (p.mirror) 0 -% inner.turns else inner.turns;
        return .{
            .mirror = p.mirror != inner.mirror,
            .turns = p.turns +% turns,
            .x = at[0],
            .y = at[1],
        };
    }
};

/// A reference: where its first copy lies, how many there are, and how far the last one is.
pub const Placed = struct {
    first: Place,
    cols: i64 = 1,
    rows: i64 = 1,
    across: [2]i64 = .{ 0, 0 },
    up: [2]i64 = .{ 0, 0 },

    /// Reference `e`; null when it says no place.
    pub fn of(lib: *const gds.Library, e: gds.Elem) ?Placed {
        const xy = lib.xy(e);
        if (xy.len == 0) return null;
        var out: Placed = .{ .first = .{ .x = xy[0].x, .y = xy[0].y } };
        if (e.opt == gds.no_opts) return out;
        const o = lib.opts.items[e.opt];
        if (o.strans) |st| {
            out.first.mirror = st.bits[0] & 0x80 != 0;
            const q = @round((st.angle orelse 0) / 90.0);
            if (@abs(q) < 1e6) out.first.turns = @intCast(@mod(@as(i64, @intFromFloat(q)), 4));
        }
        if (e.kind != .aref or xy.len < 3) return out;
        out.cols, out.rows = .{ @max(1, o.cols), @max(1, o.rows) };
        out.across = .{ xy[1].x - out.first.x, xy[1].y - out.first.y };
        out.up = .{ xy[2].x - out.first.x, xy[2].y - out.first.y };
        return out;
    }

    /// Copy (`c`, `r`).
    pub fn at(p: *const Placed, c: i64, r: i64) Place {
        assert(c < p.cols);
        assert(r < p.rows);
        var q = p.first;
        q.x += @divTrunc(p.across[0] * c, p.cols) + @divTrunc(p.up[0] * r, p.rows);
        q.y += @divTrunc(p.across[1] * c, p.cols) + @divTrunc(p.up[1] * r, p.rows);
        return q;
    }
};

/// One placed foundry cell: its device rectangles, `Walk.rects[start..][0..len]`, and their hull.
const Cell = struct { name: []const u8, start: u32, len: u32, hull: Rect };

const Walk = struct {
    a: Allocator,
    lib: *const gds.Library,
    foundry: []const bool,
    layers: *const [4]Layer,
    index: std.StringHashMapUnmanaged(u32) = .empty,
    rects: std.ArrayList(Drawn) = .empty,
    own: std.ArrayList(Drawn) = .empty,
    cells: std.ArrayList(Cell) = .empty,
    steps: usize = 0,
    cut: bool = false,

    /// Structure `i` placed at `at`; `inside`: below a foundry cell, so its shapes are the cell's.
    fn cell(w: *Walk, i: u32, at: Place, depth: u8, inside: bool) Allocator.Error!void {
        assert(i < w.lib.structs.len);
        w.steps += 1; // an empty structure placed often is work too
        if (depth > DEPTH_MAX or w.steps > STEPS_MAX) return w.stop();
        const starts = !inside and w.foundry[i];
        const from: u32 = @intCast(w.rects.items.len);
        const s = w.lib.structs.get(i);
        for (s.elem_start..s.elem_start + s.elem_len) |k| {
            w.steps += 1; // tidy: allow(member-accumulator) the calls below add to it too
            if (w.steps > STEPS_MAX) return w.stop();
            const e = w.lib.elems.get(k);
            switch (e.kind) {
                .boundary, .box, .path => try w.shape(e, at, inside or starts),
                .sref, .aref => try w.ref(e, at, depth, inside or starts),
                .text, .node => {},
            }
        }
        if (!starts or w.rects.items.len == from) return;
        var hull = w.rects.items[from].r;
        for (w.rects.items[from..]) |d| hull = joined(hull, d.r);
        try w.cells.append(w.a, .{
            .name = w.lib.str(s.name),
            .start = from,
            .len = @intCast(w.rects.items.len - from),
            .hull = hull,
        });
    }

    fn stop(w: *Walk) void {
        w.cut = true;
        w.steps = STEPS_MAX;
    }

    fn ref(w: *Walk, e: gds.Elem, at: Place, depth: u8, inside: bool) Allocator.Error!void {
        assert(e.kind == .sref or e.kind == .aref);
        const to = w.index.get(w.lib.str(e.name)) orelse return;
        const p = Placed.of(w.lib, e) orelse return;
        var c: i64 = 0;
        while (c < p.cols) : (c += 1) {
            var r: i64 = 0;
            while (r < p.rows) : (r += 1) {
                if (w.cut) return;
                try w.cell(to, at.then(p.at(c, r)), depth + 1, inside);
            }
        }
    }

    /// A shape on a device layer as rectangles, of the foundry cell being placed or of the block.
    fn shape(w: *Walk, e: gds.Elem, at: Place, inside: bool) Allocator.Error!void {
        const layer = for (w.layers, 0..) |l, i| {
            if (l.l == e.layer and l.d == e.dtype) break @as(u8, @intCast(i));
        } else return;
        const pts = w.lib.xy(e);
        if (pts.len < 2) return;
        w.steps += pts.len * pts.len / 16; // what `slabs` does over them
        var rs: std.ArrayList(Rect) = .empty;
        if (e.kind == .path) try strips(w.a, w.lib, e, pts, &rs) else try slabs(w.a, pts, &rs);
        const to = if (inside) &w.rects else &w.own;
        for (rs.items) |r| try to.append(w.a, .{ .layer = layer, .r = at.rect(r) });
    }
};

/// A path's segments, each as wide as the path and half that longer where two of them meet (and at
/// an end that is square).
pub fn strips(
    a: Allocator,
    lib: *const gds.Library,
    e: gds.Elem,
    pts: []const gds.Point,
    out: *std.ArrayList(Rect),
) Allocator.Error!void {
    assert(pts.len >= 2);
    if (e.opt == gds.no_opts) return;
    const o = lib.opts.items[e.opt];
    const half = @divTrunc(@as(i64, @intCast(@abs(o.width orelse 0))), 2);
    if (half == 0) return;
    const square = (o.path_type orelse 0) == 2;
    for (pts[0 .. pts.len - 1], pts[1..], 0..) |p, q, i| {
        const s = if (i > 0 or square) half else 0;
        const e2 = if (i + 2 < pts.len or square) half else 0;
        const dx: i64 = std.math.sign(@as(i64, q.x) - p.x);
        const dy: i64 = std.math.sign(@as(i64, q.y) - p.y);
        const u = [2]i64{ p.x - dx * s, p.y - dy * s };
        const v = [2]i64{ q.x + dx * e2, q.y + dy * e2 };
        const hx: i64 = if (dx == 0 or dy != 0) half else 0;
        const hy: i64 = if (dy == 0 or dx != 0) half else 0;
        try out.append(a, .{
            @min(u[0], v[0]) - hx, @min(u[1], v[1]) - hy,
            @max(u[0], v[0]) + hx, @max(u[1], v[1]) + hy,
        });
    }
}

/// The rectangles of outline `pts`: one for each slab between two y of a rectilinear one and pair
/// of crossings there, else its bounding box.
pub fn slabs(a: Allocator, pts: []const gds.Point, out: *std.ArrayList(Rect)) Allocator.Error!void {
    assert(pts.len >= 2);
    var b: Rect = .{ pts[0].x, pts[0].y, pts[0].x, pts[0].y };
    const ys = try a.alloc(i64, pts.len);
    var straight = true;
    for (pts, ys, 0..) |p, *y, i| {
        const q = pts[(i + 1) % pts.len];
        straight = straight and (p.x == q.x or p.y == q.y);
        y.* = p.y;
        b = joined(b, .{ p.x, p.y, p.x, p.y });
    }
    if (!straight or pts.len <= 5) return out.append(a, b);
    std.mem.sort(i64, ys, {}, std.sort.asc(i64));
    var xs: std.ArrayList(i64) = .empty;
    for (ys[0 .. ys.len - 1], ys[1..]) |y0, y1| {
        if (y0 == y1) continue;
        xs.clearRetainingCapacity();
        for (pts, 0..) |p, i| {
            const q = pts[(i + 1) % pts.len];
            if (p.x == q.x and @min(p.y, q.y) <= y0 and @max(p.y, q.y) >= y1) try xs.append(a, p.x);
        }
        std.mem.sort(i64, xs.items, {}, std.sort.asc(i64));
        var k: usize = 0;
        while (k + 1 < xs.items.len) : (k += 2) {
            try out.append(a, .{ xs.items[k], y0, xs.items[k + 1], y1 });
        }
    }
}

fn joined(x: Rect, y: Rect) Rect {
    return .{ @min(x[0], y[0]), @min(x[1], y[1]), @max(x[2], y[2]), @max(x[3], y[3]) };
}

/// The overlap of `x` and `y`; null when it has no area.
fn common(x: Rect, y: Rect) ?Rect {
    const r: Rect = .{ @max(x[0], y[0]), @max(x[1], y[1]), @min(x[2], y[2]), @min(x[3], y[3]) };
    return if (r[0] < r[2] and r[1] < r[3]) r else null;
}

/// The hits of `lib`, `foundry` saying which of its structures are the kit's.
fn find(
    a: Allocator,
    lib: *const gds.Library,
    foundry: []const bool,
    layers: *const [4]Layer,
) Allocator.Error!Result {
    assert(foundry.len == lib.structs.len);
    var w: Walk = .{ .a = a, .lib = lib, .foundry = foundry, .layers = layers };
    try w.index.ensureTotalCapacity(a, @intCast(lib.structs.len));
    for (lib.structs.items(.name), 0..) |name, i| {
        const e = w.index.getOrPutAssumeCapacity(lib.str(name));
        if (!e.found_existing) e.value_ptr.* = @intCast(i);
    }
    for (try report_gds.tops(a, lib)) |top| try w.cell(top, .{}, 0, false);
    w.steps = 0;
    const nm = lib.units[1] * 1e9;
    var hits: std.ArrayList(Hit) = .empty;
    // By left edge: a cell meets only the shapes from one widest shape left of it to its right.
    std.mem.sort(Drawn, w.own.items, {}, leftmost);
    var widest: i64 = 0;
    for (w.own.items) |d| widest = @max(widest, d.r[2] - d.r[0]);
    const own = w.own.items;
    outer: for (w.cells.items) |c| for (own[firstFrom(own, c.hull[0] - widest)..]) |d| {
        if (d.r[0] >= c.hull[2]) break;
        w.steps += 1;
        if (w.steps > STEPS_MAX or hits.items.len == HITS_MAX) {
            w.cut = true;
            break :outer;
        }
        const clip = common(d.r, c.hull) orelse continue;
        const its = w.rects.items[c.start..][0..c.len];
        const left = try added(a, clip, d.layer, its, &w.steps) orelse continue;
        try hits.append(a, .{ .cell = c.name, .box_nm = .{
            um(left[0], nm), um(left[1], nm), um(left[2], nm), um(left[3], nm),
        } });
    };
    return .{ .hits = hits.items, .checked = true, .cut = w.cut };
}

fn leftmost(_: void, x: Drawn, y: Drawn) bool {
    return x.r[0] < y.r[0];
}

/// The first of `own` (by left edge) at `x` or right of it.
fn firstFrom(own: []const Drawn, x: i64) usize {
    var lo: usize = 0;
    var hi: usize = own.len;
    while (lo < hi) { // ends: each pass halves hi - lo
        const mid = lo + (hi - lo) / 2;
        if (own[mid].r[0] < x) lo = mid + 1 else hi = mid;
    }
    assert(lo <= own.len);
    return lo;
}

fn um(v: i64, nm: f64) i32 {
    return @intFromFloat(std.math.clamp(@round(@as(f64, @floatFromInt(v)) * nm), -2e9, 2e9));
}

/// The hull of what `clip` adds to the cell's own rectangles on `layer`; null when nothing.
fn added(
    a: Allocator,
    clip: Rect,
    layer: u8,
    own: []const Drawn,
    steps: *usize,
) Allocator.Error!?Rect {
    assert(clip[0] < clip[2]);
    assert(clip[1] < clip[3]);
    var work = steps.*;
    defer steps.* = work;
    var left: std.ArrayList(Rect) = .empty;
    try left.append(a, clip);
    for (own) |o| {
        if (o.layer != layer) continue;
        work += left.items.len + 1;
        if (work > STEPS_MAX) return clip; // not shown to be the cell's own: a hit, and `cut`
        var n: usize = left.items.len;
        while (n > 0) { // ends: n falls; the pieces added are past it and outside `o`
            n -= 1;
            const r = left.items[n];
            const c = common(r, o.r) orelse continue;
            _ = left.swapRemove(n);
            for ([4]Rect{
                .{ r[0], r[1], r[2], c[1] }, .{ r[0], c[3], r[2], r[3] },
                .{ r[0], c[1], c[0], c[3] }, .{ c[2], c[1], r[2], c[3] },
            }) |p| if (p[0] < p[2] and p[1] < p[3]) try left.append(a, p);
        }
    }
    if (left.items.len == 0) return null;
    var hull = left.items[0];
    for (left.items[1..]) |r| hull = joined(hull, r);
    return hull;
}

const t = std.testing;

/// The GDS of a block: `stdinv` (a U of poly over a diffusion, 2 x 1 um) placed at (10, 0) um by
/// `place`, and `shapes` of the block's own.
fn block(a: Allocator, place: gds.Opts, at: gds.Point, shapes: []const Own) ![]u8 {
    assert(shapes.len < 8);
    var lib: gds.Library = .{};
    const name = try lib.addStr(a, "stdinv");
    try lib.addStruct(a, name, @splat(0));
    const poly = tech.TECHS[0].poly;
    const diff = tech.TECHS[0].diff;
    try outline(a, &lib, diff, &box(.{ 0, 300, 2000, 700 }));
    const u = [_]gds.Point{
        .{ .x = 200, .y = 0 },     .{ .x = 200, .y = 1000 }, .{ .x = 350, .y = 1000 },
        .{ .x = 350, .y = 150 },   .{ .x = 1000, .y = 150 }, .{ .x = 1000, .y = 1000 },
        .{ .x = 1150, .y = 1000 }, .{ .x = 1150, .y = 0 },   .{ .x = 200, .y = 0 },
    };
    try outline(a, &lib, poly, &u);
    try lib.addStruct(a, try lib.addStr(a, "dp"), @splat(0));
    const start = try lib.addPoints(a, &.{at});
    const opt = try lib.addOpts(a, place);
    const ref = gds.Elem{ .kind = .sref, .name = name, .opt = opt, .xy_start = start, .xy_len = 1 };
    try lib.addElem(a, ref);
    for (shapes) |s| try outline(a, &lib, s[0], &box(s[1]));
    lib.units = gds_units;
    var out: std.Io.Writer.Allocating = .init(a);
    var diag: gds.Diag = .none;
    try gds.write(&lib, &out.writer, &diag);
    return out.written();
}

const gds_units = [2]f64{ 1e-3, 1e-9 };
const Own = struct { Layer, [4]i32 };

fn outline(a: Allocator, lib: *gds.Library, l: Layer, pts: []const gds.Point) !void {
    const start = try lib.addPoints(a, pts);
    var e: gds.Elem = .{ .kind = .boundary, .layer = l.l, .dtype = l.d, .xy_start = start };
    e.xy_len = @intCast(pts.len);
    try lib.addElem(a, e);
}

fn box(r: [4]i32) [5]gds.Point {
    return .{
        .{ .x = r[0], .y = r[1] }, .{ .x = r[2], .y = r[1] }, .{ .x = r[2], .y = r[3] },
        .{ .x = r[0], .y = r[3] }, .{ .x = r[0], .y = r[1] },
    };
}

test "device shapes over a placed foundry cell are found; routing and its own shapes are not" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const kit = try std.fs.path.join(a, &.{ root, "sky130A" });
    const poly = tech.TECHS[0].poly;
    const diff = tech.TECHS[0].diff;
    const m1 = tech.TECHS[0].m1;
    const at: gds.Point = .{ .x = 10_000, .y = 0 };
    const crossing = [_]Own{.{ poly, .{ 10_500, -500, 10_650, 1500 } }};
    // No list of the kit's cells: not checked, and it says so.
    try t.expect(!(try over(t.io, a, try block(a, .{}, at, &crossing), kit)).checked);
    try tmp.dir.createDirPath(t.io, "sky130A/libs.ref/sc/maglef");
    const listed = "sky130A/libs.ref/sc/maglef/stdinv.mag";
    try tmp.dir.writeFile(t.io, .{ .sub_path = listed, .data = "" });
    const Case = struct { []const Own, ?[4]i32 };
    for ([_]Case{
        .{ &crossing, .{ 10_500, 150, 10_650, 1000 } },
        .{ &.{.{ m1, .{ 10_000, 0, 12_000, 1000 } }}, null },
        .{ &.{.{ poly, .{ 12_000, 0, 12_500, 1000 } }}, null }, // beside it
        .{ &.{.{ poly, .{ 10_200, -800, 10_350, 1000 } }}, null }, // along its own poly, from below
        .{ &.{.{ diff, .{ 9_000, 300, 10_500, 700 } }}, null }, // what the cell draws there already
        .{ &.{.{ diff, .{ 9_000, 300, 10_500, 900 } }}, .{ 10_000, 700, 10_500, 900 } },
    }) |c| {
        const r = try over(t.io, a, try block(a, .{}, at, c[0]), kit);
        try t.expect(r.checked and !r.cut);
        try t.expectEqual(@as(usize, if (c[1] == null) 0 else 1), r.hits.len);
        if (c[1]) |b| try t.expectEqual(b, r.hits[0].box_nm);
        if (c[1] != null) try t.expectEqualStrings("stdinv", r.hits[0].cell);
    }
    // Mirrored about x and turned a half: the cell lies at x 8000..10000, y 0..1000.
    const turned: gds.Opts = .{ .strans = .{ .bits = .{ 0x80, 0 }, .angle = 180 } };
    const b = try block(a, turned, at, &.{.{ poly, .{ 9_000, 100, 9_100, 2000 } }});
    const over_b = try over(t.io, a, b, kit);
    try t.expectEqual([4]i32{ 9_000, 150, 9_100, 1000 }, over_b.hits[0].box_nm);
    // A block that places no cell of the kit, a kit nobody knows, bytes that are no GDS.
    const own = try block(a, .{}, at, &crossing);
    try t.expect(!(try over(t.io, a, own, root)).checked);
    try t.expectEqual(@as(usize, 0), (try over(t.io, a, "no gds", kit)).hits.len);
}

test "a file built to be slow is cut: nested arrays of an empty cell, a structure in itself" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lib: gds.Library = .{};
    var names: [4]gds.Str = undefined;
    const words = [_][]const u8{ "empty", "many", "more", "loop" };
    for (&names, words) |*n, s| n.* = try lib.addStr(a, s);
    const o: gds.Opts = .{ .cols = 32767, .rows = 32767 };
    const corners = [_]gds.Point{ .{ .x = 0, .y = 0 }, .{ .x = 9, .y = 0 }, .{ .x = 0, .y = 9 } };
    const start = try lib.addPoints(a, &corners);
    try lib.addStruct(a, names[0], @splat(0));
    for ([_][2]usize{ .{ 1, 0 }, .{ 2, 1 }, .{ 3, 3 } }) |x| {
        try lib.addStruct(a, names[x[0]], @splat(0));
        const opt = try lib.addOpts(a, o);
        var e: gds.Elem = .{ .kind = .aref, .name = names[x[1]], .opt = opt, .xy_start = start };
        e.xy_len = corners.len;
        try lib.addElem(a, e);
    }
    const layers = layersOf("sky130A").?;
    const r = try find(a, &lib, &.{ false, false, false, false }, &layers);
    try t.expect(r.cut and r.hits.len == 0);
}
