//! A symbol document drawn as its own view: every graphic row and every pin is its own object; plus
//! the junction dots of a schematic view (`redot`), which belong to no object.

const std = @import("std");
const assert = std.debug.assert;
const canvas = @import("../canvas/canvas.zig");
const doc = @import("../doc/doc.zig");
const scene = @import("scene.zig");
const symbols = @import("symbols.zig");
const geometry = @import("geometry.zig");
const Build = @import("build.zig").Build;
const EMPTY_EXT = @import("build.zig").EMPTY_EXT;

const Document = doc.Document;
const ObjKey = scene.ObjKey;
const Pt = scene.Pt;
const UNIT = scene.UNIT;
const PIN_HALF = scene.PIN_HALF;
const NONE = scene.NONE;
const L = canvas.layer;

/// Makes the junction dots at `points` (sorted, unique) match xschem's rule for the current
/// wiring: adds missing dots (full-circle arcs, owner `NONE`), kills stale ones.
pub fn redot(b: *Build, points: []const Pt) !void {
    const w = &b.sc.wiring;
    for (points, 0..) |p, k| {
        if (k > 0) assert(geometry.lessPt(points[k - 1], p));
        const now = w.dotAt(p);
        const row = w.dots.get(p);
        if (row == null and now) {
            const r: u32 = @intCast(b.sc.prims.arcs.len);
            try w.dots.put(b.gpa, p, r);
            try b.sc.prims.arc(b.gpa, .{
                .cx = p[0],
                .cy = p[1],
                .r = scene.DOT_R,
                .start = 0,
                .sweep = 360_000,
                .layer = L.JUNCTION,
            });
            try b.owned(.arcs, NONE);
        } else if (row != null and !now) {
            const r = row.?;
            _ = w.dots.remove(p);
            assert(b.sc.prims.arcs.items(.cx)[r] == p[0]);
            assert(b.sc.prims.arcs.items(.cy)[r] == p[1]);
            try b.sc.prims.kill(b.gpa, .arcs, r);
            b.sc.dead += 1;
        }
    }
}

/// `redot` over every wire end (a build).
pub fn redotAll(b: *Build) !void {
    const xy = b.sc.wiring.xy.items;
    var n: usize = 0;
    for (xy, 0..) |p, i| {
        if (i > 0 and std.meta.eql(xy[i - 1], p)) continue;
        n += 1;
    }
    assert(n <= xy.len);
    var ends = try std.ArrayList(Pt).initCapacity(b.gpa, n);
    defer ends.deinit(b.gpa);
    for (xy, 0..) |p, i| {
        if (i > 0 and std.meta.eql(xy[i - 1], p)) continue;
        ends.appendAssumeCapacity(p);
    }
    assert(ends.items.len == n);
    try redot(b, ends.items);
}

/// Draws a symbol document: one object per graphic row in table order (each paired with
/// its `SymPrims` entry by count per kind), then one per pin with its name.
pub fn symbol(b: *Build, d: *const Document) !void {
    var p = try symbols.symPrims(b.gpa, d);
    defer p.deinit(b.gpa);
    var n: [5]usize = @splat(0); // lines, rects, arcs, polys, texts
    const shapes = d.graphics.items(.shape);
    for (shapes, 0..) |kind, row| {
        const key: ObjKey = .init(.graphics, @intCast(row));
        switch (kind) {
            .line, .rect => {
                const line = kind == .line;
                const k: usize = if (line) 0 else 1;
                const l = (if (line) p.lines else p.rects).items[n[k]];
                n[k] += 1;
                const obj = try b.sc.objs.push(b.gpa, key, l.c, if (line) .segment else .box);
                const a = Pt{ l.c[0], l.c[1] };
                const c = Pt{ l.c[2], l.c[3] };
                const pen: scene.Pen = .{ .layer = l.layer, .style = l.style };
                try (if (line) b.line(a, c, pen, obj) else b.rect(a, c, pen, obj));
            },
            .arc, .circle => {
                const a = p.arcs.items[n[2]];
                n[2] += 1;
                const c = a.c;
                const g = [4]i32{ c[0] -| c[2], c[1] -| c[2], c[0] +| c[2], c[1] +| c[2] };
                const obj = try b.sc.objs.push(b.gpa, key, g, .box);
                const pen: scene.Pen = .{ .layer = a.layer, .style = a.style };
                try b.arc(c[0..2].*, c[2], c[3..5].*, pen, obj);
            },
            .poly => {
                const q = p.polys.items[n[3]];
                n[3] += 1;
                const pts = p.pointsOf(q);
                var bx = EMPTY_EXT;
                for (pts) |pt| {
                    bx = geometry.cover(bx, .{ pt[0], pt[1], pt[0], pt[1] });
                }
                const obj = try b.sc.objs.push(b.gpa, key, bx, .box);
                try b.poly(pts, q.closed, .{ .layer = q.layer, .style = q.style }, obj);
            },
            .stext => {
                const t = &p.texts.items[n[4]];
                n[4] += 1;
                const g = [4]i32{ t.at[0], t.at[1], t.at[0], t.at[1] };
                const obj = try b.sc.objs.push(b.gpa, key, g, .box);
                const rot = t.orient.quarterTurns();
                const raw = p.rawOf(t);
                const at = symbols.symTextAt(t.at, t, raw, rot, t.orient.mirrored());
                const f: scene.Font = .{ .size = t.size, .layer = t.layer, .rot = rot };
                b.sc.objs.geoms()[obj] = try b.text(at, f, raw, obj);
            },
            else => {},
        }
    }
    // Every primitive is paired with its graphic row.
    assert(n[0] == p.lines.items.len);
    assert(n[1] == p.rects.items.len);
    assert(n[2] == p.arcs.items.len);
    assert(n[3] == p.polys.items.len);
    assert(n[4] == p.texts.items.len);
    try pins(b, d, @divTrunc(p.bbox[0] +| p.bbox[2], 2));
}

/// The pins, each with its name on the side away from the symbol, whose middle is at `mid`.
fn pins(b: *Build, d: *const Document, mid: i32) !void {
    const t = d.pins.slice();
    for (t.items(.x), t.items(.y), t.items(.name), 0..) |x, y, name, i| {
        const key: ObjKey = .init(.pins, @intCast(i));
        const lo = Pt{ x -| PIN_HALF, y -| PIN_HALF };
        const hi = Pt{ x +| PIN_HALF, y +| PIN_HALF };
        const obj = try b.sc.objs.push(b.gpa, key, .{ lo[0], lo[1], hi[0], hi[1] }, .box);
        try b.rect(lo, hi, .{ .layer = L.PIN }, obj);
        const f: scene.Font = .{ .size = 8 * UNIT, .layer = L.PIN };
        const text = d.strings.get(name);
        const off = PIN_HALF + 2 * UNIT;
        const left = if (x < mid) x -| off -| symbols.textSize(f.size, text)[0] else x +| off;
        const tb = try b.text(.{ left, y -| @divTrunc(f.size, 2) }, f, text, obj);
        const g = &b.sc.objs.geoms()[obj];
        g.* = .{ @min(g[0], tb[0]), @min(g[1], tb[1]), @max(g[2], tb[2]), @max(g[3], tb[3]) };
        try b.connAt(.{ x, y }, obj);
    }
    assert(b.sc.objs.len() >= t.len);
}
