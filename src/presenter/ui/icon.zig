//! Vector icons as data: SVG path data in a `BOX`-unit square in, an 8-bit coverage image of the
//! icon at a pixel size out, rasterised with LCGF's path pipeline (`lcgf.paths`: flatten, stroke,
//! fill).
//!
//! Syntax: one or more paths separated by `;`. A path is stroked (`STROKE` units wide), or filled
//! when it starts with `F`. Path data takes the SVG commands `M L H V C Q Z` (absolute) and
//! `m l h v c q z` (relative), numbers separated by spaces or commas, implicit repeats (extra pairs
//! after `M` are lines). Any syntax error, a non-finite number, an empty icon or more than
//! `POINTS_MAX` points is refused: the caller then shows the label.
//!
//! Pure: text in, coverage bytes out; every buffer is the caller's `Raster`.

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const paths = lcgf.paths;

/// What closes something.
pub const CROSS = "M 4 4 L 12 12 M 12 4 L 4 12";
/// It opens a list: a dropdown's, after its text (`view/gui/row.zig`).
pub const CARET = "M 5 6.5 L 8 9.5 L 11 6.5";
/// It is on: a checked menu item, a ticked box.
pub const TICK = "M3 8.5 L6.5 12 L13 4.5";
/// There is more behind it: a cascade's, and a shut row's.
pub const SHUT = "M 6 3.5 L 10.5 8 L 6 12.5";

/// Side of the icon coordinate square.
pub const BOX: f32 = 16;
/// Stroke width of stroked paths, in icon units.
pub const STROKE: f32 = 1.5;
/// Points one icon may hold.
const POINTS_MAX = 512;
/// Largest pixel side `raster` draws.
const PX_MAX = 64;

/// Polyline points after flattening and stroking (curves are cut into chords, joins and
/// caps add arcs); an icon needing more is refused.
const LINE_MAX = 1 << 14;
const TOLERANCE = 0.1;

/// The caller's buffers for `raster` (about 0.6 MB: keep one, on the heap).
pub const Raster = struct {
    verb: [2][POINTS_MAX]paths.Verb = undefined,
    px: [2][POINTS_MAX]f32 = undefined,
    py: [2][POINTS_MAX]f32 = undefined,
    lx: [2][LINE_MAX]f32 = undefined,
    ly: [2][LINE_MAX]f32 = undefined,
    end: [2][LINE_MAX]u32 = undefined,
    closed: [2][LINE_MAX]bool = undefined,
    s: [5][LINE_MAX]f32 = undefined,
    cd: [LINE_MAX]i32 = undefined,
    acc: [paths.accLen(.{ .w = PX_MAX, .h = PX_MAX })]f32 = undefined,
    img: [paths.imageLen(.{ .w = PX_MAX, .h = PX_MAX })]u8 = undefined,

    fn line(r: *Raster, k: usize) paths.Polyline {
        assert(k < 2);
        assert(r.lx[k].len == r.end[k].len);
        return .{ .x = &r.lx[k], .y = &r.ly[k], .end = &r.end[k], .closed = &r.closed[k] };
    }

    fn scratch(r: *Raster) paths.Scratch {
        assert(r.cd.len == r.s[0].len);
        return .{
            .x0 = &r.s[0],
            .y0 = &r.s[1],
            .y1 = &r.s[2],
            .dxdy = &r.s[3],
            .cross_x = &r.s[4],
            .cross_d = &r.cd,
        };
    }
};

/// Rasterises icon `src` as a `px` × `px` coverage image into `out` (row by row, `px * px`
/// bytes). False, writing nothing, when `src` is not icon data or does not fit.
pub fn raster(r: *Raster, src: []const u8, px: u32, out: []u8) bool {
    assert(src.len < 1 << 16);
    assert(px > 0);
    assert(px <= PX_MAX);
    assert(out.len >= px * px);
    const scale = @as(f32, @floatFromInt(px)) / BOX;
    var p: [2]paths.Path = .{
        .init(&r.verb[0], &r.px[0], &r.py[0]),
        .init(&r.verb[1], &r.px[1], &r.py[1]),
    };
    if (!parse(src, scale, &p)) return false;
    const n = @as(usize, px) * px;
    const box: paths.Box = .{ .w = px, .h = px };
    @memset(out[0..n], 0);
    // 0: the filled paths; 1: the stroked ones, as the outline of their stroke.
    for (0..2) |k| {
        if (p[k].verbs == 0) continue;
        const flat = paths.flattenLen(&p[k], TOLERANCE);
        if (flat.points > LINE_MAX or flat.contours > LINE_MAX) return false;
        var l = r.line(k);
        paths.flatten(&p[k], TOLERANCE, &l);
        var shape = l;
        if (k == 1) {
            const st: paths.Stroke = .{ .width = STROKE * scale, .join = .round, .cap = .round };
            const need = paths.strokeLen(&l, st, TOLERANCE);
            if (need.points > LINE_MAX or need.contours > LINE_MAX) return false;
            shape = r.line(0);
            paths.stroke(&l, st, TOLERANCE, &shape);
        }
        paths.fill(&shape, box, .nonzero, r.scratch(), &r.acc);
        paths.coverage(&r.acc, &r.img, n);
        for (out[0..n], r.img[0..n]) |*o, v| o.* = @max(o.*, v);
    }
    return true;
}

/// Parses `src` into the filled (`out[0]`) and stroked (`out[1]`) paths, scaled by `scale`.
pub fn parse(src: []const u8, scale: f32, out: *[2]paths.Path) bool {
    assert(std.math.isFinite(scale));
    assert(scale > 0);
    assert(out[0].verb.len >= POINTS_MAX);
    assert(out[1].verb.len >= POINTS_MAX);
    var points: usize = 0;
    var parts = std.mem.splitScalar(u8, src, ';');
    while (parts.next()) |raw| {
        const part = std.mem.trim(u8, raw, " \t\r\n");
        if (part.len == 0) continue;
        const fill = part[0] == 'F';
        const p = &out[@intFromBool(!fill)];
        const before = p.points;
        if (!path(if (fill) part[1..] else part, scale, p, POINTS_MAX - points)) return false;
        points += p.points - before;
    }
    assert(points <= POINTS_MAX);
    return out[0].verbs + out[1].verbs > 0;
}

/// Appends one path's verbs and absolute points to `p`; at most `room` points.
fn path(data: []const u8, scale: f32, p: *paths.Path, room: usize) bool {
    assert(room <= POINTS_MAX);
    var t: Tokens = .{ .data = data };
    var cur: [2]f32 = .{ 0, 0 };
    var start = cur;
    var cmd: u8 = 0;
    var open = false;
    const first = p.points;
    // Bounded: every pass consumes a token or returns.
    while (t.peek()) |tok| {
        switch (tok) {
            .cmd => |c| {
                cmd = c;
                t.skip();
            },
            .num => if (cmd == 0 or cmd == 'z' or cmd == 'Z') return false,
            .bad => return false,
        }
        const rel = std.ascii.isLower(cmd);
        const base: [2]f32 = if (rel) cur else .{ 0, 0 };
        const up = std.ascii.toUpper(cmd);
        if (up != 'M' and up != 'Z' and !open) return false; // a drawing command before `M`
        const need: usize = if (up == 'C') 3 else if (up == 'Q') 2 else 1;
        if (p.points - first + need > room or p.verbs + 1 >= p.verb.len) return false;
        switch (up) {
            'M' => {
                const q = t.pair(base) orelse return false;
                p.moveTo(q[0] * scale, q[1] * scale);
                cur = q;
                start = q;
                open = true;
                cmd = if (rel) 'l' else 'L'; // extra pairs are lines
            },
            'L', 'H', 'V' => {
                const q: [2]f32 = switch (up) {
                    'L' => t.pair(base) orelse return false,
                    'H' => .{ base[0] + (t.num() orelse return false), cur[1] },
                    else => .{ cur[0], base[1] + (t.num() orelse return false) },
                };
                p.lineTo(q[0] * scale, q[1] * scale);
                cur = q;
            },
            'C' => {
                const a = t.pair(base) orelse return false;
                const b = t.pair(base) orelse return false;
                const c = t.pair(base) orelse return false;
                const s = scale;
                p.cubicTo(a[0] * s, a[1] * s, b[0] * s, b[1] * s, c[0] * s, c[1] * s);
                cur = c;
            },
            'Q' => {
                const a = t.pair(base) orelse return false;
                const b = t.pair(base) orelse return false;
                p.quadTo(a[0] * scale, a[1] * scale, b[0] * scale, b[1] * scale);
                cur = b;
            },
            'Z' => if (open) {
                p.close();
                cur = start;
                open = false;
            } else return false,
            else => return false,
        }
    }
    assert(p.points - first <= room);
    return !t.bad;
}

/// Path data as commands and numbers, read one at a time.
const Tokens = struct {
    data: []const u8,
    at: usize = 0,
    bad: bool = false,

    const Tok = union(enum) { cmd: u8, num, bad };

    fn space(t: *Tokens) void {
        assert(t.at <= t.data.len);
        while (t.at < t.data.len) : (t.at += 1) {
            const c = t.data[t.at];
            if (!std.ascii.isWhitespace(c) and c != ',') return;
        }
    }

    fn peek(t: *Tokens) ?Tok {
        t.space();
        assert(!t.bad);
        if (t.at >= t.data.len) return null;
        const c = t.data[t.at];
        if (std.mem.indexOfScalar(u8, "MLHVCQZmlhvcqz", c) != null) return .{ .cmd = c };
        if (c == '-' or c == '+' or c == '.' or std.ascii.isDigit(c)) return .num;
        t.bad = true;
        return .bad;
    }

    fn skip(t: *Tokens) void {
        assert(t.at < t.data.len);
        assert(std.mem.indexOfScalar(u8, "MLHVCQZmlhvcqz", t.data[t.at]) != null);
        t.at += 1;
    }

    /// The next number, else null.
    fn num(t: *Tokens) ?f32 {
        t.space();
        if (t.at >= t.data.len) return null;
        const s = t.at;
        const c = t.data[s];
        if (!(c == '-' or c == '+' or c == '.' or std.ascii.isDigit(c))) return null;
        t.at += 1;
        var dot = c == '.';
        while (t.at < t.data.len) : (t.at += 1) {
            const d = t.data[t.at];
            if (!(std.ascii.isDigit(d) or (d == '.' and !dot))) break;
            dot = dot or d == '.';
        }
        assert(t.at > s);
        const v = std.fmt.parseFloat(f32, t.data[s..t.at]) catch return null;
        return if (std.math.isFinite(v)) v else null;
    }

    fn pair(t: *Tokens, base: [2]f32) ?[2]f32 {
        assert(std.math.isFinite(base[0]));
        assert(std.math.isFinite(base[1]));
        const x = t.num() orelse return null;
        const y = t.num() orelse return null;
        assert(std.math.isFinite(x));
        assert(std.math.isFinite(y));
        return .{ base[0] + x, base[1] + y };
    }
};

test "strokes, fills, relative and implicit lines parse; bad data is refused" {
    const T = struct {
        var r: Raster = .{};
    };
    var p: [2]paths.Path = .{
        .init(&T.r.verb[0], &T.r.px[0], &T.r.py[0]),
        .init(&T.r.verb[1], &T.r.px[1], &T.r.py[1]),
    };
    const ok = "M1 2 3 4 h2 v-1 Z; F m4,2 l10 6 L4 14 z; M0 0 C1 1 2 2 3 3 Q4 4 5 5";
    try std.testing.expect(parse(ok, 1, &p));
    try std.testing.expectEqual(@as(u32, 3), p[0].points); // the filled triangle
    try std.testing.expectEqual(@as(u32, 4 + 1 + 3 + 2), p[1].points);
    try std.testing.expectEqualSlices(f32, &.{ 1, 3, 5, 5 }, p[1].x[0..4]);
    const bads = [_][]const u8{ "", " ; ", "L1 2", "M1", "M1 2 x", "M1 2 Z 3 4", "1 2", "M1e9 2" };
    for (bads ++ [_][]const u8{ "M--1 2", "Fx" }) |bad| {
        p[0].clear();
        p[1].clear();
        try std.testing.expect(!parse(bad, 1, &p));
    }
}

test "a stroked square rasterises to a ring of coverage" {
    const T = struct {
        var r: Raster = .{};
        var img: [16 * 16]u8 = undefined;
    };
    try std.testing.expect(raster(&T.r, "M2 2 L14 2 L14 14 L2 14 Z", 16, &T.img));
    try std.testing.expect(T.img[2 * 16 + 8] > 128); // on the top edge
    try std.testing.expectEqual(@as(u8, 0), T.img[8 * 16 + 8]); // the inside is empty
    try std.testing.expect(!raster(&T.r, "M1", 16, &T.img));
}
