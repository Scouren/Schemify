//! What a gesture draws over the scene: the symbol, label, port, text or records being placed, a
//! selection moved with a turn, the wires that follow a move, and the boxes of selected texts. Out:
//! world segments and lines of text in the caller's arena, for `presenter_canvas.overlay`.
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const canvas = @import("entity/canvas/canvas.zig");
const doc = @import("entity/doc/doc.zig");
const format = @import("entity/format/format.zig");
const scene = @import("entity/scene/scene.zig");
const editor = @import("interactor/commands/editor.zig");
const Label = @import("presenter/canvas/canvas.zig").overlay.Label;

const Editor = editor.Editor;
const Pt = scene.Pt;
const Orient = format.Orient;
const geometry = scene.geometry;
const xrecord = scene.xrecord;

/// Half sides of the boxes drawn for a pasted record of no shape and an unknown cell.
const RECORD_HALF = 5 * scene.UNIT;
const CELL_HALF = 10 * scene.UNIT;
/// Chords an arc is drawn with.
const CHORDS = 32;
const STAY: xrecord.Xform = .{ .m = .{ 1, 0, 0, 1 }, .t = .{ 0, 0 } };

/// What the gesture draws.
pub const Preview = struct { segs: []const [4]i32, texts: []const Label };

/// The segments and texts of `e`'s gesture, and the boxes of its selected texts.
pub fn preview(a: Allocator, e: *Editor) Allocator.Error!Preview {
    var out: Out = .{ .a = a };
    switch (e.g.tool) {
        .place => |p| try placing(&out, e, p),
        .shape => |sh| try shape(&out, sh.form, sh.pts, sh.to),
        .move => |m| if (turned(e)) try moving(&out, e, m) else try following(&out, e, m),
        else => {},
    }
    if (e.scene.built != null) for (e.selected()) |k| {
        // The selection's colour alone is too near a text's own.
        if (k.table() != .texts) continue;
        const o = e.scene.find(k) orelse continue;
        const b = e.scene.objs.bbox(o);
        const pad = 2 * scene.UNIT;
        try out.box(.{ b[0] -| pad, b[1] -| pad, b[2] +| pad, b[3] +| pad });
    };
    assert(out.segs.items.len == 0 or e.active() != null);
    return .{ .segs = out.segs.items, .texts = out.texts.items };
}

/// Whether the move in progress turns or mirrors what it carries: the presenter's ghost (the
/// selection shifted) cannot show it, the segments do.
pub fn turned(e: *const Editor) bool {
    return switch (e.g.tool) {
        .move => |m| !std.meta.eql(m.lin, .identity),
        else => false,
    };
}

const Out = struct {
    a: Allocator,
    segs: std.ArrayList([4]i32) = .empty,
    texts: std.ArrayList(Label) = .empty,

    fn line(o: *Out, p: Pt, q: Pt) Allocator.Error!void {
        try o.segs.append(o.a, .{ p[0], p[1], q[0], q[1] });
    }

    fn box(o: *Out, b: [4]i32) Allocator.Error!void {
        try o.line(.{ b[0], b[1] }, .{ b[2], b[1] });
        try o.line(.{ b[2], b[1] }, .{ b[2], b[3] });
        try o.line(.{ b[2], b[3] }, .{ b[0], b[3] });
        try o.line(.{ b[0], b[3] }, .{ b[0], b[1] });
    }

    fn square(o: *Out, c: Pt, half: i32) Allocator.Error!void {
        try o.box(.{ c[0] -| half, c[1] -| half, c[0] +| half, c[1] +| half });
    }

    /// The arc about `c` from `start` through `sweep` (milli-degrees, clockwise on screen).
    fn arc(o: *Out, c: Pt, r: i32, start: i32, sweep: i32) Allocator.Error!void {
        var p = onArc(c, r, start);
        for (1..CHORDS + 1) |k| {
            const part = @divTrunc(@as(i64, sweep) * @as(i64, @intCast(k)), CHORDS);
            const q = onArc(c, r, start + part);
            try o.line(p, q);
            p = q;
        }
    }
};

fn onArc(c: Pt, r: i32, milli: i64) Pt {
    const t = std.math.degreesToRadians(@as(f64, @floatFromInt(milli)) / 1000.0);
    const rf: f64 = @floatFromInt(r);
    return .{
        c[0] +| @as(i32, @intFromFloat(@round(rf * @cos(t)))),
        c[1] +| @as(i32, @intFromFloat(@round(rf * @sin(t)))),
    };
}

fn placing(
    out: *Out,
    e: *Editor,
    p: @FieldType(@TypeOf(e.g.tool), "place"),
) Allocator.Error!void {
    const x: xrecord.Xform = .{ .m = p.lin.m, .t = .{ 0, 0 } };
    switch (p.what) {
        .inst => |cell| try stamp(out, e, cell, xrecord.orient(x, .R0), p.at),
        .label => |t| try named(out, p.at, xrecord.orient(x, .R0), t, .label),
        .port => |q| {
            const o = xrecord.orient(x, if (q.output) .R180 else .R0);
            try named(out, p.at, o, q.name, if (q.output) .out else .in);
        },
        .text => |t| {
            const symbol_view = e.active().?[1] == .symbol;
            const size = scene.symbols.sizeOf(null, if (symbol_view) 0.3 else 0.4);
            try words(out, p.at, size, xrecord.orient(x, .R0).quarterTurns(), t);
        },
        .sym_pin => |t| {
            try out.square(p.at, scene.PIN_HALF);
            const beside: Pt = .{ p.at[0] +| 5 * scene.UNIT, p.at[1] -| 4 * scene.UNIT };
            try words(out, beside, 8 * scene.UNIT, 0, t);
        },
        .paste => |recs| {
            const to: xrecord.Xform = .{
                .m = p.lin.m,
                .t = .{ p.lin.t[0] + p.at[0], p.lin.t[1] + p.at[1] },
            };
            for (recs) |r| try record(out, e, r, to);
        },
    }
}

/// A label or port as the scene draws it, at `at`.
fn named(
    out: *Out,
    at: Pt,
    o: Orient,
    name: []const u8,
    mark: scene.draw.Mark,
) Allocator.Error!void {
    var sc: scene.Scene = .{};
    var b: scene.build_mod.Build = .{ .sc = &sc, .gpa = out.a };
    try scene.draw.placed(&b, .init(.labels, 0), at, o, name, mark);
    for (0.., sc.prims.lens()) |kind, n| for (0..n) |row| {
        try prim(out, &sc.prims, .{ .kind = @intCast(kind), .row = @intCast(row) }, STAY);
    };
    const t = &sc.prims.texts;
    if (t.labels.len == 0) return;
    const l = t.labels.get(0);
    const row: canvas.Text = .{ .x = l.x, .y = l.y, .size = l.size, .layer = l.layer };
    try out.texts.append(out.a, .{ .row = row, .text = name });
}

/// Text `s` turned `rot` quarter turns about `at`.
fn words(out: *Out, at: Pt, size: i32, rot: u8, s: []const u8) Allocator.Error!void {
    const start = scene.symbols.textStart(at, size, s, rot) orelse return;
    const row: canvas.Text = .{
        .x = start[0][0],
        .y = start[0][1],
        .size = size,
        .layer = 0,
        .rot = start[1],
    };
    try out.texts.append(out.a, .{ .row = row, .text = s });
}

/// The shape the next click would make (a line's and a polygon's chain is the overlay's path).
fn shape(
    out: *Out,
    form: anytype,
    pts: []const Pt,
    to: Pt,
) Allocator.Error!void {
    assert(pts.len > 0);
    switch (form) {
        .line, .poly => {},
        .rect => try out.box(.{ pts[0][0], pts[0][1], to[0], to[1] }),
        .circle => try out.arc(pts[0], editor.finish.dist(pts[0], to), 0, 360_000),
        .arc => {
            const fit = if (pts.len > 1) editor.finish.arc3(pts[0], pts[1], to) else null;
            if (fit) |f| return out.arc(f.center, f.r, f.start, f.sweep);
            for (pts, 0..) |p, i| try out.line(p, if (i + 1 < pts.len) pts[i + 1] else to);
        },
    }
}

/// A pasted record through `x`: a wire or line as drawn, a rect, an instance's symbol, a label or
/// port with its name, a text, else a small box at its anchor.
fn record(out: *Out, e: *Editor, r: doc.RecordBuf, x: xrecord.Xform) Allocator.Error!void {
    var c = try r.clone(out.a);
    if (!try xrecord.transform(out.a, &c, x)) return;
    const f = c.fields;
    switch (c.kind) {
        .wire => if (seg(f, 1)) |s| return out.segs.append(out.a, s),
        .line => if (seg(f, 0)) |s| return out.segs.append(out.a, s),
        .rect => if (seg(f, 0)) |s| return out.box(s),
        .inst => {
            const at = c.findAttr("at") orelse return;
            const p = xrecord.anchor(&c) orelse return;
            if (at.values.len != 3 or f.len < 2) return;
            return stamp(out, e, f[1], Orient.parse(at.values[2]) catch return, p);
        },
        .label, .port, .text => if (f.len > 4) {
            const p = xrecord.anchor(&c) orelse return;
            const o = Orient.parse(f[3]) catch return;
            if (c.kind == .text) {
                const size = if (c.findAttr("size")) |s| s.values[0] else null;
                return words(out, p, scene.symbols.sizeOf(size, 0.4), o.quarterTurns(), f[4]);
            }
            return named(out, p, o, f[4], if (c.kind == .label) .label else .inout);
        },
        else => {},
    }
    if (xrecord.anchor(&c)) |p| try out.square(p, RECORD_HALF);
}

/// The four coordinates of `f` from field `i`.
fn seg(f: []const []const u8, i: usize) ?[4]i32 {
    if (f.len < i + 4) return null;
    var s: [4]i32 = undefined;
    for (&s, f[i..][0..4]) |*v, t| v.* = xrecord.readCoord(t) orelse return null;
    return s;
}

/// Cell `cell`'s symbol at `at` turned `o` (a box when it has none).
fn stamp(out: *Out, e: *Editor, cell: []const u8, o: Orient, at: Pt) Allocator.Error!void {
    const p = try symbol(e, cell) orelse return out.square(at, CELL_HALF);
    for (p.lines.items) |l| {
        try out.line(geometry.place(o, at, l.c[0..2].*), geometry.place(o, at, l.c[2..4].*));
    }
    for (p.rects.items) |l| {
        const q = geometry.place(o, at, l.c[0..2].*);
        const s = geometry.place(o, at, l.c[2..4].*);
        try out.box(.{ q[0], q[1], s[0], s[1] });
    }
    for (p.arcs.items) |r| {
        const t = geometry.arcPlaced(o, r.c[3], r.c[4]);
        try out.arc(geometry.place(o, at, r.c[0..2].*), r.c[2], t[0], t[1]);
    }
    for (p.polys.items) |q| {
        const pts = p.pointsOf(q);
        for (pts[0 .. pts.len - 1], pts[1..]) |u, v| {
            try out.line(geometry.place(o, at, u), geometry.place(o, at, v));
        }
        const ends = .{ pts[pts.len - 1], pts[0] };
        if (q.closed) try out.line(geometry.place(o, at, ends[0]), geometry.place(o, at, ends[1]));
    }
    for (p.pins.items) |pin| try out.square(geometry.place(o, at, pin), scene.PIN_HALF);
}

/// The cached primitives of `cell` as the shown document resolves it; a cell nothing in the
/// document uses yet is cached now.
fn symbol(e: *Editor, cell: []const u8) Allocator.Error!?*const scene.symbols.SymPrims {
    const h, _ = e.active() orelse return null;
    const row = e.project.resolve(h, cell) catch return null;
    try e.syms.ensure(e.gpa, &e.project, row);
    return e.syms.get(row);
}

/// The wires that follow the move, where a click now would put them.
fn following(
    out: *Out,
    e: *Editor,
    m: @FieldType(@TypeOf(e.g.tool), "move"),
) Allocator.Error!void {
    const h, _ = e.active() orelse return;
    var rng = e.rng; // the ids drawn here are shown to nobody
    var ids: scene.edit.Ids = .{ .rng = &rng, .a = out.a };
    const x = editor.xform.translate(m.to[0] -| m.from[0], m.to[1] -| m.from[1]);
    const moved = try editor.finish.stretched(e, out.a, h, x, m.carry, &ids) orelse return;
    for (moved.ops) |op| switch (op) {
        .put => |p| if (p.rec.kind == .wire) try out.segs.append(out.a, seg(p.rec.fields, 1).?),
        .insert => |i| try out.segs.append(out.a, seg(i.rec.fields, 1).?),
        else => {},
    };
}

/// The selection's primitives where the move's turn and offset put them.
fn moving(
    out: *Out,
    e: *Editor,
    m: @FieldType(@TypeOf(e.g.tool), "move"),
) Allocator.Error!void {
    if (e.scene.built == null) return;
    const dx = @as(i64, m.to[0]) - m.from[0];
    const dy = @as(i64, m.to[1]) - m.from[1];
    const x: xrecord.Xform = .{ .m = m.lin.m, .t = .{ m.lin.t[0] + dx, m.lin.t[1] + dy } };
    var objs: std.ArrayList(u32) = .empty;
    for (e.selected()) |k| if (e.scene.find(k)) |o| try objs.append(out.a, o);
    var sel: scene.Selected = .{};
    try sel.set(out.a, e.scene.objs.len(), objs.items);
    var rows: std.ArrayList(scene.select.PrimRow) = .empty;
    try scene.selectedPrims(&e.scene, out.a, &sel, &rows);
    for (rows.items) |r| try prim(out, &e.scene.prims, r, x);
}

/// Primitive row `r` of `p` through `x`; a text is not drawn.
fn prim(
    out: *Out,
    p: *const canvas.CanvasPrims,
    r: scene.select.PrimRow,
    x: xrecord.Xform,
) Allocator.Error!void {
    switch (r.kind) {
        0, 1 => {
            const t = if (r.kind == 0) p.lines.get(r.row) else p.rects.get(r.row);
            const q = xrecord.point(x, .{ t.x0, t.y0 });
            const s = xrecord.point(x, .{ t.x1, t.y1 });
            if (r.kind == 0) try out.line(q, s) else try out.box(.{ q[0], q[1], s[0], s[1] });
        },
        2 => {
            const t = p.arcs.get(r.row);
            const start = xrecord.arcStart(x, degrees(t.start), degrees(t.sweep));
            const milli: i32 = @intFromFloat(@round(start * 1000.0));
            try out.arc(xrecord.point(x, .{ t.cx, t.cy }), t.r, milli, t.sweep);
        },
        3, 4 => {
            const polys = if (r.kind == 3) &p.polylines else &p.polygons;
            const span = canvas.chain(polys.chains.items(.end), r.row);
            const xs = polys.points.items(.x)[span.start..span.end];
            const ys = polys.points.items(.y)[span.start..span.end];
            for (xs, ys, 0..) |px, py, i| {
                const last = i + 1 == xs.len;
                if (last and r.kind == 3) break;
                const j = if (last) 0 else i + 1;
                const q = xrecord.point(x, .{ px, py });
                try out.line(q, xrecord.point(x, .{ xs[j], ys[j] }));
            }
        },
        else => {},
    }
}

fn degrees(milli: i32) f64 {
    return @as(f64, @floatFromInt(milli)) / 1000.0;
}
