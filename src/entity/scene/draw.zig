//! Drawing one document row as primitives: wires, labels, ports, noconns, texts and shapes
//! (instances are `instance.zig`'s), each one object appended through `Build`. A malformed shape
//! draws nothing.

const std = @import("std");
const assert = std.debug.assert;
const canvas = @import("../canvas/canvas.zig");
const doc = @import("../doc/doc.zig");
const elab = @import("../elab/elab.zig");
const format = @import("../format/format.zig");
const scene = @import("scene.zig");
const symbols = @import("symbols.zig");
const geometry = @import("geometry.zig");
const Build = @import("build.zig").Build;

const Document = doc.Document;
const ObjKey = scene.ObjKey;
const Pt = scene.Pt;
const UNIT = scene.UNIT;
const PIN_HALF = scene.PIN_HALF;
const L = canvas.layer;

/// Draws wire row `i` and its two connection points (dots are `symview.redot`'s).
pub fn wire(b: *Build, d: *const Document, i: usize) !void {
    const w = d.wires.get(i);
    const key: ObjKey = .init(.wires, @backingInt(w.id));
    const bus = std.mem.eql(u8, symbols.attr(d, w.attrs, "bus") orelse "", "true");
    const a = Pt{ w.x1, w.y1 };
    const c = Pt{ w.x2, w.y2 };
    assert(!geometry.lessPt(c, a)); // doc normalizes wire ends
    const obj = try b.sc.objs.push(b.gpa, key, .{ a[0], a[1], c[0], c[1] }, .segment);
    try b.line(a, c, .{ .layer = if (bus) L.BUS else L.WIRE }, obj);
    try b.connAt(a, obj);
    try b.connAt(c, obj);
    assert(obj + 1 == b.sc.objs.len());
}

/// Labels, ports, noconns, texts and shapes, in that table order.
pub fn otherObjects(b: *Build, d: *const Document) !void {
    const n0 = b.sc.objs.len();
    inline for (.{ .labels, .ports, .noconns, .texts, .shapes }) |t| {
        for (0..d.tableLen(t)) |i| try oneOther(b, d, t, i);
    }
    assert(b.sc.objs.len() >= n0);
    const rows = d.labels.len + d.ports.len + d.noconns.len + d.texts.len + d.shapes.len;
    assert(b.sc.objs.len() <= n0 + rows);
}

/// Draws row `i` of a label, port, noconn, text or shape table.
pub fn oneOther(b: *Build, d: *const Document, t: doc.TableId, i: usize) !void {
    const objects = b.sc.objs.len();
    switch (t) {
        .labels, .ports => {
            const r = if (t == .labels) d.labels.get(i) else d.ports.get(i);
            const key: ObjKey = .init(t, @backingInt(r.id));
            const name = d.strings.get(r.text);
            const kind: Mark = if (t == .labels) .label else switch (portDir(d, i)) {
                .in => .in,
                .out => .out,
                .inout => .inout,
            };
            if (t == .labels) if (netGlyph(d, i, name)) |glyph| {
                return netSymbol(b, key, .{ r.x, r.y }, r.orient, name, glyph);
            };
            try placed(b, key, .{ r.x, r.y }, r.orient, name, kind);
        },
        .noconns => try noconn(b, d, i),
        .texts => {
            const r = d.texts.get(i);
            const key: ObjKey = .init(t, @backingInt(r.id));
            const f: scene.Font = .{
                .size = symbols.sizeOf(symbols.attr(d, r.attrs, "size"), 0.4),
                .layer = symbols.layerAttr(d, r.attrs, L.TEXT),
                .rot = r.orient.quarterTurns(),
            };
            const obj = try b.sc.objs.push(b.gpa, key, .{ r.x, r.y, r.x, r.y }, .box);
            const bx = try b.text(.{ r.x, r.y }, f, d.strings.get(r.text), obj);
            b.sc.objs.geoms()[obj] = bx;
        },
        .shapes => try shape(b, d, i),
        else => unreachable, // no canvas objects
    }
    // A malformed shape draws nothing; every other row draws one object.
    assert(b.sc.objs.len() <= objects + 1);
    assert(t == .shapes or b.sc.objs.len() == objects + 1);
}

fn noconn(b: *Build, d: *const Document, i: usize) !void {
    const n = d.noconns.get(i);
    const key: ObjKey = .init(.noconns, @backingInt(n.id));
    const r = 4 * UNIT;
    const x = n.x;
    const y = n.y;
    const obj = try b.sc.objs.push(b.gpa, key, .{ x -| r, y -| r, x +| r, y +| r }, .box);
    assert(obj < b.sc.objs.len());
    try b.line(.{ x -| r, y -| r }, .{ x +| r, y +| r }, .{ .layer = L.SYMBOL }, obj);
    try b.line(.{ x -| r, y +| r }, .{ x +| r, y -| r }, .{ .layer = L.SYMBOL }, obj);
    try b.connAt(.{ x, y }, obj);
    assert(obj + 1 == b.sc.objs.len());
}

/// Draws schematic graphic row `i` on its `layer` (default 4, the symbol layer).
pub fn shape(b: *Build, d: *const Document, i: usize) !void {
    const objects = b.sc.objs.len();
    const sh = d.shapes.get(i);
    const key: ObjKey = .init(.shapes, @backingInt(sh.id));
    const c = d.pool.coords.items[sh.coords.start..sh.coords.end()];
    assert(sh.coords.end() <= d.pool.coords.items.len);
    const pen: scene.Pen = .{
        .layer = symbols.layerAttr(d, sh.attrs, L.SYMBOL),
        .style = symbols.styleAttr(d, sh.attrs),
    };
    switch (sh.form) {
        .line => if (c.len == 4) {
            const obj = try b.sc.objs.push(b.gpa, key, c[0..4].*, .segment);
            try b.line(.{ c[0], c[1] }, .{ c[2], c[3] }, pen, obj);
        },
        .rect => if (c.len == 4) {
            const obj = try b.sc.objs.push(b.gpa, key, c[0..4].*, .box);
            try b.rect(.{ c[0], c[1] }, .{ c[2], c[3] }, pen, obj);
        },
        .arc, .circle => if (c.len >= 3) {
            const angles: [2]i32 = if (c.len == 5) .{ c[3], c[4] } else .{ 0, 360_000 };
            const r = @max(c[2], 0);
            const g = [4]i32{ c[0] -| r, c[1] -| r, c[0] +| r, c[1] +| r };
            const obj = try b.sc.objs.push(b.gpa, key, g, .box);
            try b.arc(.{ c[0], c[1] }, r, angles, pen, obj);
        },
        .poly => if (c.len >= 4) {
            const pts: []const Pt = @ptrCast(c[0 .. c.len / 2 * 2]);
            const closed = std.mem.eql(u8, symbols.attr(d, sh.attrs, "closed") orelse "", "true");
            const g = [4]i32{ pts[0][0], pts[0][1], pts[0][0], pts[0][1] };
            const obj = try b.sc.objs.push(b.gpa, key, g, .box);
            try b.poly(pts, closed, pen, obj);
        },
        else => {},
    }
    assert(b.sc.objs.len() <= objects + 1);
}

/// What is drawn at a label's or port's anchor: a label's pin square, or a port's arrow by the
/// direction of the cell's pin of its name (an input points at the wire, an output away from it).
pub const Mark = enum { label, in, out, inout };

/// The direction of port row `i`: its pin's when the symbol has one of its name, else what the port
/// says (`dir`), else how it is turned: an unturned one is an input, a half turn makes an output.
pub fn portDir(d: *const Document, i: usize) doc.PinDir {
    const p = d.ports.get(i);
    for (d.pins.items(.name), d.pins.items(.dir)) |n, dir| if (n == p.text) return dir;
    if (symbols.attr(d, p.attrs, "dir")) |word| return doc.PinDir.parse(word) catch .inout;
    return switch (p.orient) {
        .R0, .MR180 => .in,
        .R180, .MR0 => .out,
        else => .inout,
    };
}

const Glyph = enum { ground, supply };

/// The symbol a label draws as; null: its name beside a pin square.
fn netGlyph(d: *const Document, i: usize, name: []const u8) ?Glyph {
    const down = geometry.place(d.labels.items(.orient)[i], .{ 0, 0 }, .{ 1, 0 });
    if (std.mem.eql(u8, name, "0")) return if (down[1] > 0) .ground else null;
    return if (down[1] < 0 and elab.nets.labelIsGlobal(d, i)) .supply else null;
}

/// A ground (three bars below the point) or a supply (one bar above it, and its name).
fn netSymbol(
    b: *Build,
    key: ObjKey,
    at: Pt,
    o: format.Orient,
    name: []const u8,
    glyph: Glyph,
) !void {
    assert(name.len > 0);
    const obj = try b.sc.objs.push(b.gpa, key, .{ at[0], at[1], at[0], at[1] }, .box);
    // Along the label's direction, in tenths of a unit: the stem, then each bar's half width.
    const bars: []const [2]i32 = switch (glyph) {
        .ground => &.{ .{ 100, 75 }, .{ 137, 50 }, .{ 175, 25 } },
        .supply => &.{.{ 100, 75 }},
    };
    const pen: scene.Pen = .{ .layer = L.SYMBOL };
    const tenth = UNIT / 10;
    var box = [4]i32{ at[0] -| PIN_HALF, at[1] -| PIN_HALF, at[0] +| PIN_HALF, at[1] +| PIN_HALF };
    try b.rect(.{ box[0], box[1] }, .{ box[2], box[3] }, .{ .layer = L.PIN }, obj);
    try b.line(at, geometry.place(o, at, .{ bars[0][0] * tenth, 0 }), pen, obj);
    for (bars) |bar| {
        const p = geometry.place(o, at, .{ bar[0] * tenth, -bar[1] * tenth });
        const q = geometry.place(o, at, .{ bar[0] * tenth, bar[1] * tenth });
        try b.line(p, q, .{ .layer = L.SYMBOL, .style = .new(2, 0) }, obj);
        box = geometry.cover(box, .{ p[0], p[1], p[0], p[1] });
        box = geometry.cover(box, .{ q[0], q[1], q[0], q[1] });
    }
    if (glyph == .supply) {
        const size = 10 * UNIT;
        const wh = symbols.textSize(size, name);
        const above: Pt = .{ at[0] -| @divTrunc(wh[0], 2), box[1] -| wh[1] -| 2 * UNIT };
        box = geometry.cover(box, try b.text(above, .{ .size = size, .layer = L.WIRE }, name, obj));
    }
    b.sc.objs.geoms()[obj] = box;
    try b.connAt(at, obj);
}

/// A port's outline along its axis, in grid units: `u` away from the anchor, `v` across. Each
/// is 16 long and 8 wide, the name 3 beyond its far end.
const IN = [_][2]i32{ .{ 0, 0 }, .{ 4, -4 }, .{ 16, -4 }, .{ 16, 4 }, .{ 4, 4 } };
const OUT = [_][2]i32{ .{ 0, -4 }, .{ 12, -4 }, .{ 16, 0 }, .{ 12, 4 }, .{ 0, 4 } };
const INOUT = [_][2]i32{ .{ 0, 0 }, .{ 4, -4 }, .{ 12, -4 }, .{ 16, 0 }, .{ 12, 4 }, .{ 4, 4 } };
const PORT_LEN = 16;

/// A label or port: a pin square or an arrow at the anchor and the name beside it, on the side
/// the orientation points to.
pub fn placed(
    b: *Build,
    key: ObjKey,
    at: Pt,
    o: format.Orient,
    name: []const u8,
    kind: Mark,
) !void {
    const port = kind != .label;
    const obj = try b.sc.objs.push(b.gpa, key, .{ at[0], at[1], at[0], at[1] }, .box);
    const dir = geometry.place(o, .{ 0, 0 }, .{ 1, 0 });
    const size = 16 * UNIT;
    const pin: scene.Pen = .{ .layer = L.PIN };
    var bx = [4]i32{ at[0] -| PIN_HALF, at[1] -| PIN_HALF, at[0] +| PIN_HALF, at[1] +| PIN_HALF };
    if (port) {
        const uv: []const [2]i32 = switch (kind) {
            .in => &IN,
            .out => &OUT,
            .inout, .label => &INOUT,
        };
        var buf: [INOUT.len]Pt = undefined;
        const arrow = buf[0..uv.len];
        for (uv, arrow) |q, *p| {
            const u = q[0] * UNIT;
            const v = q[1] * UNIT;
            p.* = .{ at[0] -| dir[0] * u +| dir[1] * v, at[1] -| dir[1] * u -| dir[0] * v };
            bx = geometry.cover(bx, .{ p[0], p[1], p[0], p[1] });
        }
        try b.poly(arrow, true, pin, obj);
    } else {
        try b.rect(.{ bx[0], bx[1] }, .{ bx[2], bx[3] }, pin, obj);
    }
    const at_name = nameAt(at, dir, symbols.textSize(size, name), port);
    const tb = try b.text(at_name, .{ .size = size, .layer = L.WIRE }, name, obj);
    bx = geometry.cover(bx, tb);
    assert(bx[0] <= at[0]);
    assert(at[0] <= bx[2]);
    assert(bx[1] <= at[1]);
    assert(at[1] <= bx[3]);
    b.sc.objs.geoms()[obj] = bx;
    try b.connAt(at, obj);
}

/// The top-left corner of a label's or port's name, by the orientation's direction.
fn nameAt(at: Pt, dir: Pt, wh: [2]i32, port: bool) Pt {
    const off = if (port) (PORT_LEN + 3) * UNIT else 4 * UNIT;
    const w = wh[0];
    const h = wh[1];
    const half = @divTrunc(h, 2);
    assert(w >= 0);
    const above = at[1] -| h -| UNIT;
    if (dir[1] == 0 and dir[0] == 1) {
        return if (port) .{ at[0] -| off -| w, at[1] -| half } else .{ at[0] +| off, above };
    }
    if (dir[1] == 0 and dir[0] == -1) {
        return if (port) .{ at[0] +| off, at[1] -| half } else .{ at[0] -| off -| w, above };
    }
    assert(dir[0] == 0);
    // A port's name is beyond its far end, as across: the arrow runs against `dir`.
    const ahead = (dir[1] > 0) != port;
    const x = if (port) at[0] -| @divTrunc(w, 2) else at[0] +| UNIT;
    return if (ahead) .{ x, at[1] +| off } else .{ x, at[1] -| off -| h };
}

test "a `0` label pointing down draws a ground, a global one pointing up a supply" {
    const gpa = std.testing.allocator;
    var why: std.ArrayList(u8) = .empty;
    defer why.deinit(gpa);
    const text = "schemify 1 shcomp\n\nimpl sch schematic\n\nlabel 0a0001 0 0 R90 0\n" ++
        "label 0a0002 0 0 R0 0\nlabel 0a0003 0 0 R270 VDD\n  global true\n" ++
        "label 0a0004 0 0 R270 vb\n";
    var d = try Document.fromText(gpa, text, 1, &why);
    defer d.deinit(gpa);
    const want = [_]?Glyph{ .ground, null, .supply, null };
    for (want, 0..) |g, i| {
        try std.testing.expectEqual(g, netGlyph(&d, i, d.strings.get(d.labels.items(.text)[i])));
    }
}
