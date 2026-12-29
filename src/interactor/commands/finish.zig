//! Gesture ends: what a release or click does once the pointer state machine ends a tool.
//!
//! The op lists come from `scene.edit`, `scene.stretch`; each gesture end is one transaction (one
//! undo) in `reqs`. The tool transitions around them (constraint reset, persistent wires and lines,
//! the selection of what was made, the partial wire ends) are the
//! editor's. Vertex moves are `vertex_cmd.zig`'s. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const tool_mod = @import("../../entity/tool/tool.zig");
const selection = @import("../../entity/selection/selection.zig");
const session_mod = @import("../../entity/session/session.zig");
const ed = @import("editor.zig");
const xform = @import("xform.zig");
const scene = @import("../../entity/scene/scene.zig");
const apply = @import("apply.zig");
const ops_mod = @import("canvas_ops.zig");
const Editor = ed.Editor;
const Pt = selection.Pt;
const ObjKey = selection.ObjKey;
const End = selection.End;
const DocHandle = doc.open.DocHandle;

/// The scene columns the pointer reads: per object its key, its world bounding box
/// `[x0, y0, x1, y1]` and its geometry (a wire's ends `[ax, ay, bx, by]`); and the connection
/// points with their object.
pub const Scene = struct {
    keys: []const ObjKey = &.{},
    bbox: []const [4]i32 = &.{},
    geom: []const [4]i32 = &.{},
    conns: []const Conn = &.{},

    /// A connection point and its object's index.
    pub const Conn = struct { p: Pt, obj: u32 };

    /// The pointer's view of scene `sc`, in `a`.
    // ponytail: O(objects) copies per frame with pointer input; the pointer reads
    // `scene.pick`/`selectBox` directly once gesture.zig moves onto the scene.
    pub fn of(a: Allocator, sc: *const scene.Scene) Allocator.Error!Scene {
        const n = sc.objs.len();
        const bbox = try a.alloc([4]i32, n);
        for (bbox, 0..) |*b, i| b.* = sc.objs.bbox(i);
        const conns = try a.alloc(Conn, sc.conn.len);
        var k: usize = 0;
        // A removed object's points stay in the table without an owner (`scene.NONE`)
        // until the next build: the pointer never sees them.
        for (sc.conn.items(.p), sc.conn.items(.owner)) |p, o| if (o != scene.NONE) {
            assert(o < n);
            conns[k] = .{ .p = p, .obj = o };
            k += 1;
        };
        assert(sc.objs.keys().len == n);
        const objs = &sc.objs;
        return .{ .keys = objs.keys(), .bbox = bbox, .geom = objs.geoms(), .conns = conns[0..k] };
    }
};

/// A circle through three points as an arc: center, radius, start and sweep in
/// milli-degrees clockwise on screen.
const ArcFit = struct { center: Pt, r: i32, start: i32, sweep: i32 };

/// The circumcircle arc from `a` through `b` to `c`'s side; null for collinear or repeated points,
/// or one out of the `i32` range.
pub fn arc3(a: Pt, b: Pt, c: Pt) ?ArcFit {
    const ax: f64 = @floatFromInt(a[0]);
    const ay: f64 = @floatFromInt(a[1]);
    const bx: f64 = @floatFromInt(b[0]);
    const by: f64 = @floatFromInt(b[1]);
    const cx: f64 = @floatFromInt(c[0]);
    const cy: f64 = @floatFromInt(c[1]);
    const d = 2.0 * (ax * (by - cy) + bx * (cy - ay) + cx * (ay - by));
    if (@abs(d) < 1e-6) return null;
    const a2 = ax * ax + ay * ay;
    const b2 = bx * bx + by * by;
    const c2 = cx * cx + cy * cy;
    const ux = (a2 * (by - cy) + b2 * (cy - ay) + c2 * (ay - by)) / d;
    const uy = (a2 * (cx - bx) + b2 * (ax - cx) + c2 * (bx - ax)) / d;
    const r = std.math.hypot(ax - ux, ay - uy);
    const ta = angle(ax - ux, ay - uy);
    const tb = angle(bx - ux, by - uy);
    const tc = angle(cx - ux, cy - uy);
    // Clockwise from a passes c before b, else the arc from b clockwise to a holds c.
    const start, const sweep = if (cw(ta, tc) <= cw(ta, tb))
        .{ ta, cw(ta, tb) }
    else
        .{ tb, cw(tb, ta) };
    const max: f64 = std.math.maxInt(i32);
    if (!(@abs(ux) < max and @abs(uy) < max and @abs(r) < max) or sweep < 1) return null;
    const fit: ArcFit = .{
        .center = .{ @intFromFloat(@round(ux)), @intFromFloat(@round(uy)) },
        .r = @intFromFloat(@round(r)),
        .start = @intFromFloat(@mod(start, 360_000.0)),
        .sweep = @intFromFloat(sweep),
    };
    assert(fit.start >= 0);
    assert(fit.start < 360_000);
    assert(fit.sweep > 0);
    assert(fit.sweep < 360_000);
    return fit;
}

/// The wire points from `from` to `to` in the Manhattan mode (`opts.orthogonal` picks it
/// by the longer axis): `[from, corner, to]` or `[from, to]`. Returns the count in `out`.
pub fn manhattanPoints(e: *const Editor, from: Pt, to: Pt, out: *[3]Pt) usize {
    assert(e.opts.manhattan <= 2);
    const mode: u2 = if (e.opts.orthogonal)
        (if (@abs(@as(i64, to[0]) - from[0]) >= @abs(@as(i64, to[1]) - from[1])) 1 else 2)
    else
        e.opts.manhattan;
    out[0] = from;
    switch (mode) {
        1 => out[1] = .{ to[0], from[1] },
        2 => out[1] = .{ from[0], to[1] },
        else => {
            out[1] = to;
            return 2;
        },
    }
    out[2] = to;
    return 3;
}

/// A wire gesture's end. One transaction per gesture (label `draw wire`); with
/// `persistent` and a real segment, the next segment starts at `to`.
pub fn finishWire(e: *Editor, reqs: *apply.Reqs, from: Pt, to: Pt) Allocator.Error!void {
    e.opts.constrain = 0;
    var pts: [3]Pt = undefined;
    const n = manhattanPoints(e, from, to, &pts);
    assert(n >= 2);
    const h, _ = e.active().?;
    const d = e.project.doc(h) orelse return;
    var ids = ops_mod.ids(e);
    const made = try scene.edit.wires(e.frame.allocator(), d, pts[0..n], &ids);
    try apply.commit(e, reqs, h, "draw wire", made.ops);
    if (e.opts.auto_trim) e.g.trim_after = h;
    if (e.opts.persistent and !std.meta.eql(from, to)) {
        e.g.tool = .{ .wire = .{ .from = to, .to = to, .drag = false } };
    }
}

/// A move gesture's end: an identity non-copy does nothing; anything else is the edit
/// port's (`move`, `copy`, `stretch move`, `kissing move`).
pub fn finishMove(
    e: *Editor,
    reqs: *apply.Reqs,
    from: Pt,
    to: Pt,
    lin: tool_mod.Xform,
    carry: tool_mod.Carry,
) Allocator.Error!void {
    e.opts.constrain = 0;
    const x = xform.then(lin, xform.translate(to[0] -| from[0], to[1] -| from[1]));
    const identity = xform.isTranslation(x) and x.t[0] == 0 and x.t[1] == 0;
    if (identity and carry != .copy) return;
    const h, _ = e.active().?;
    const d = e.project.doc(h) orelse return;
    const a = e.frame.allocator();
    if (carry != .copy and (carry != .plain or e.partialEnds().len > 0)) {
        try finishStretch(e, reqs, h, x, carry);
        if (e.opts.auto_trim) e.g.trim_after = h;
    } else if (carry == .copy) {
        var ids = ops_mod.ids(e);
        const made = try scene.edit.duplicate(a, d, e.selected(), ops_mod.xf(x), &ids);
        try apply.commit(e, reqs, h, "copy", made.ops);
        if (made.keys.len > 0) try e.setSelection(made.keys);
    } else {
        try apply.commit(
            e,
            reqs,
            h,
            "move",
            try scene.edit.transform(a, d, e.selected(), ops_mod.xf(x)),
        );
    }
    assert(e.opts.constrain == 0);
}

/// A move whose attached wires follow (a translation; one rotated in flight is plain).
/// The selection stays what moved; partial ends follow their move.
fn finishStretch(
    e: *Editor,
    reqs: *apply.Reqs,
    h: DocHandle,
    x: tool_mod.Xform,
    carry: tool_mod.Carry,
) Allocator.Error!void {
    assert(carry != .copy);
    const a = e.frame.allocator();
    const sel = e.selected();
    var ends: std.ArrayList(End) = try .initCapacity(a, e.partialEnds().len);
    for (e.partialEnds()) |p| {
        const whole = std.sort.binarySearch(ObjKey, sel, p.obj, orderKey) != null;
        if (!whole) ends.appendAssumeCapacity(p);
    }
    const d = e.project.doc(h) orelse return;
    if (!xform.isTranslation(x) or (carry == .plain and ends.items.len == 0)) {
        return apply.commit(e, reqs, h, "move", try scene.edit.transform(a, d, sel, ops_mod.xf(x)));
    }
    var ids = ops_mod.ids(e);
    const m: scene.stretch.Moved = .{
        .sel = sel,
        .ends = ends.items,
        .follow = carry != .plain,
        .kiss = carry == .kiss,
        .manhattan = e.opts.manhattan,
    };
    const out = try scene.stretch.stretch(a, &e.project, h, m, ops_mod.xf(x), &ids);
    const label = switch (carry) {
        .kiss => "kissing move",
        .stretch => "stretch move",
        else => "move",
    };
    try apply.commit(e, reqs, h, label, out.ops);
    for (ends.items) |*p| p.at = xform.point(x, p.at);
    try e.setPartial(ends.items);
    try e.sayf("{s}: {d} wire(s) followed", .{ label, out.wires.len });
}

/// A placement's click at `at` through `lin`: instances, labels, ports and texts belong in
/// the schematic view of a non-primitive, a symbol pin in the symbol view, a paste
/// anywhere. What was placed becomes the selection.
pub fn finishPlace(
    e: *Editor,
    reqs: *apply.Reqs,
    h: DocHandle,
    view: session_mod.View,
    place: @FieldType(tool_mod.Tool, "place"),
) Allocator.Error!void {
    const what = place.what;
    const at = place.at;
    const lin = place.lin;
    const d = e.project.doc(h).?;
    assert(d.kind == .shcomp or d.kind == .shprim or d.kind == .shbench);
    const fits = switch (what) {
        .port => view == .schematic and d.kind == .shcomp,
        .inst, .label, .text => view == .schematic and d.kind != .shprim,
        .sym_pin => view == .symbol,
        .paste => true,
    };
    if (!fits) return e.refuse("that object does not belong in this view");
    const a = e.frame.allocator();
    const x = ops_mod.xf(lin);
    var ids = ops_mod.ids(e);
    var made: scene.edit.Inserted = .{};
    const label: []const u8 = switch (what) {
        .inst => |cell| if (elab.cells.netSymbol(cell)) blk: {
            const id = try ids.draw(d);
            const net: scene.edit.Net = if (std.mem.endsWith(u8, cell, "gnd")) .ground else .supply;
            const rec = try scene.edit.netLabel(a, net, at, x, id.text);
            made = try one(a, rec, .init(.labels, id.key));
            break :blk "place label";
        } else blk: {
            const iface = if (e.project.resolve(h, cell)) |r| e.project.interface(r) else |_| null;
            const prefix = if (iface) |i| i.headerValue("prefix") orelse "X" else "X";
            var taken: std.StringHashMapUnmanaged(void) = .empty;
            const name = try scene.edit.uniqueName(a, d, prefix, &taken);
            const id = try ids.draw(d);
            const o = scene.xrecord.orient(x, .R0);
            made = try one(
                a,
                try scene.edit.instance(a, cell, at, o, name, id.text),
                .init(.instances, id.key),
            );
            break :blk "place instance";
        },
        .label => |t| blk: {
            made = try placed(
                a,
                d,
                &ids,
                .{ .kind = .label, .at = at, .o = scene.xrecord.orient(x, .R0), .text = t },
            );
            break :blk "place label";
        },
        .port => |p| blk: {
            const o = scene.xrecord.orient(x, if (p.output) .R180 else .R0);
            made = try placed(a, d, &ids, .{ .kind = .port, .at = at, .o = o, .text = p.name });
            break :blk "place port";
        },
        .text => |t| blk: {
            made = try placed(
                a,
                d,
                &ids,
                .{ .kind = .text, .at = at, .o = scene.xrecord.orient(x, .R0), .text = t },
            );
            break :blk "place text";
        },
        .sym_pin => |name| blk: {
            const ops = try a.alloc(doc.Op, 1);
            ops[0] = .{ .insert = .{ .rec = try scene.edit.pin(a, name, at) } };
            made = .{ .ops = ops };
            break :blk "place pin";
        },
        .paste => |recs| blk: {
            var copies: std.ArrayList(doc.RecordBuf) = try .initCapacity(a, recs.len);
            for (recs) |r| {
                // A bench has no ports: the rest of a cell's drawing pastes without them.
                if (d.kind == .shbench and r.kind == .port) continue;
                copies.appendAssumeCapacity(try r.clone(a));
            }
            const to = xform.then(lin, xform.translate(at[0], at[1]));
            made = try scene.edit.insertCopies(a, d, copies.items, ops_mod.xf(to), &ids);
            break :blk "paste";
        },
    };
    assert(made.keys.len <= made.ops.len);
    try apply.commit(e, reqs, h, label, made.ops);
    if (made.keys.len > 0) try e.setSelection(made.keys);
}

fn one(a: Allocator, rec: doc.RecordBuf, key: ObjKey) Allocator.Error!scene.edit.Inserted {
    const ops = try a.alloc(doc.Op, 1);
    ops[0] = .{ .insert = .{ .rec = rec } };
    const keys = try a.alloc(ObjKey, 1);
    keys[0] = key;
    return .{ .ops = ops, .keys = keys };
}

fn placed(
    a: Allocator,
    d: *const doc.Document,
    ids: *scene.edit.Ids,
    s: struct {
        kind: @import("../../entity/format/format.zig").RecordKind,
        at: Pt,
        o: @import("../../entity/format/format.zig").Orient,
        text: []const u8,
    },
) Allocator.Error!scene.edit.Inserted {
    const kind = s.kind;
    const id = try ids.draw(d);
    const table: doc.TableId = switch (kind) {
        .label => .labels,
        .port => .ports,
        else => .texts,
    };
    return one(a, try scene.edit.placed(a, kind, s.at, s.o, s.text, id.text), .init(table, id.key));
}

/// Whether a drawn polygon closes on its first point.
const Outline = enum(u1) { open, closed };

/// A click of a shape tool: a polygon clicked on its first point (≥ 3 points) closes, on
/// its last (≥ 2) ends open; otherwise the point is added and the shape ends when its form
/// has its points (a persistent line restarts there).
pub fn shapeClick(
    e: *Editor,
    reqs: *apply.Reqs,
    form: tool_mod.Form,
    pts0: []const Pt,
    p: Pt,
) Allocator.Error!void {
    assert(pts0.len >= 1);
    defer e.opts.constrain = 0;
    if (form == .poly and pts0.len >= 3 and std.meta.eql(p, pts0[0])) {
        return finishShape(e, reqs, form, pts0, .closed);
    }
    if (form == .poly and pts0.len >= 2 and std.meta.eql(p, pts0[pts0.len - 1])) {
        return finishShape(e, reqs, form, pts0, .open);
    }
    const a = e.tool_arena.allocator(); // the tool's own arena: earlier points stay
    const add = !std.meta.eql(p, pts0[pts0.len - 1]) and pts0.len < tool_mod.POLY_MAX;
    const pts = try a.alloc(Pt, pts0.len + @intFromBool(add));
    @memcpy(pts[0..pts0.len], pts0);
    if (add) pts[pts0.len] = p;
    if (form.points() != null and form.points().? == pts.len) {
        try finishShape(e, reqs, form, pts, .open);
        if (form == .line and e.opts.persistent) try restartLine(e, p);
        return;
    }
    e.g.tool = .{ .shape = .{ .form = form, .pts = pts, .to = p } };
}

/// Commits a drawn shape: symbol graphics in the symbol view, a `shape` record (then
/// selected) in a schematic; a status line when the points make no shape.
pub fn finishShape(
    e: *Editor,
    reqs: *apply.Reqs,
    form: tool_mod.Form,
    pts: []const Pt,
    outline: Outline,
) Allocator.Error!void {
    assert(pts.len > 0);
    assert(outline == .open or form == .poly);
    e.g.tool = .idle;
    const h, const view = e.active().?;
    const d = e.project.doc(h) orelse return;
    const schematic = view == .schematic;
    if (schematic and d.kind == .shprim) {
        return e.refuse("a primitive has no schematic: draw in its symbol");
    }
    var ids = ops_mod.ids(e);
    const id = if (schematic) try ids.draw(d) else null;
    const a = e.frame.allocator();
    const rec = try shapeRecord(
        a,
        form,
        pts,
        outline,
        e.opts.layer,
        if (id) |i| i.text else null,
    ) orelse
        return e.refuse("that shape has no extent");
    const ops = try a.alloc(doc.Op, 1);
    ops[0] = .{ .insert = .{ .rec = rec } };
    try apply.commit(e, reqs, h, switch (form) {
        .line => "draw line",
        .rect => "draw rect",
        .poly => "draw polygon",
        .arc => "draw arc",
        .circle => "draw circle",
    }, ops);
    if (id) |i| try e.setSelection(&.{.init(.shapes, i.key)});
}

/// One shape's points as a record: rank-2 graphics (`id` null) or a rank-3 `shape`; null
/// when the points make no shape (a degenerate rect, a polygon under two points, an arc
/// through collinear points).
fn shapeRecord(
    a: Allocator,
    form: tool_mod.Form,
    pts: []const Pt,
    outline: Outline,
    layer: u5,
    id: ?[]const u8,
) Allocator.Error!?doc.RecordBuf {
    const closed = outline == .closed;
    var vals: std.ArrayList(i32) = .empty;
    const word: []const u8 = switch (form) {
        .line, .rect => blk: {
            if (pts.len < 2) return null;
            const p = pts[0];
            const q = pts[1];
            if (std.meta.eql(
                p,
                q,
            ) or (form == .rect and (p[0] == q[0] or p[1] == q[1]))) return null;
            try vals.appendSlice(a, &.{ p[0], p[1], q[0], q[1] });
            break :blk if (form == .line) "line" else "rect";
        },
        .circle => blk: {
            if (pts.len < 2) return null;
            const r = dist(pts[0], pts[1]);
            if (r == 0) return null;
            try vals.appendSlice(a, &.{ pts[0][0], pts[0][1], r });
            break :blk "circle";
        },
        .arc => blk: {
            if (pts.len < 3) return null;
            const f = arc3(pts[0], pts[1], pts[2]) orelse return null;
            try vals.appendSlice(a, &.{ f.center[0], f.center[1], f.r, f.start, f.sweep });
            break :blk "arc";
        },
        .poly => blk: {
            if (pts.len < 2 or (closed and pts.len < 3)) return null;
            for (pts) |p| try vals.appendSlice(a, &p);
            break :blk "poly";
        },
    };
    const RecordKind = @import("../../entity/format/format.zig").RecordKind;
    var rec: doc.RecordBuf = if (id) |i| try (try doc.RecordBuf.init(.shape).field(a, i)).field(
        a,
        word,
    ) else .init(
        std.meta.stringToEnum(RecordKind, word).?,
    );
    for (vals.items) |v| rec = try rec.field(a, try scene.xrecord.coord(a, v));
    if (layer != 4) rec = try rec.attr(a, "layer", &.{try std.fmt.allocPrint(a, "{d}", .{layer})});
    if (form == .poly and closed) rec = try rec.attr(a, "closed", &.{"true"});
    assert(rec.fields.len >= vals.items.len);
    return rec;
}

/// The rounded distance from `p` to `q`, clamped to `[0, maxInt(i32)]`.
pub fn dist(p: Pt, q: Pt) i32 {
    const dx = @as(f64, @floatFromInt(q[0])) - @as(f64, @floatFromInt(p[0]));
    const dy = @as(f64, @floatFromInt(q[1])) - @as(f64, @floatFromInt(p[1]));
    const r = @round(std.math.hypot(dx, dy));
    return @intFromFloat(std.math.clamp(r, 0, std.math.maxInt(i32)));
}

/// The partial wire ends after a box: the base is the current ends when the box adds or
/// unselects, else none; unselect drops the ends inside; partial adds each unselected
/// wire's one end inside the box.
pub fn boxPartial(
    e: *Editor,
    view: *const Scene,
    from: [2]f64,
    to: [2]f64,
    flags: tool_mod.BoxFlags,
) Allocator.Error!void {
    assert(std.math.isFinite(from[0]));
    assert(std.math.isFinite(to[1]));
    assert(view.keys.len == view.geom.len);
    const box: [4]f64 = .{
        @min(from[0], to[0]), @min(from[1], to[1]),
        @max(from[0], to[0]), @max(from[1], to[1]),
    };
    var ends: std.ArrayList(End) = .empty;
    defer ends.deinit(e.gpa);
    if (flags.additive or flags.unselect) {
        for (e.partialEnds()) |x| {
            if (!flags.unselect or !inside(box, x.at)) try ends.append(e.gpa, x);
        }
    }
    if (!flags.unselect and flags.partial) {
        const sel = e.selected();
        for (view.keys, view.geom) |k, g| {
            if (k.table() != .wires) continue;
            if (std.sort.binarySearch(ObjKey, sel, k, orderKey) != null) continue;
            const pa: Pt = .{ g[0], g[1] };
            const pb: Pt = .{ g[2], g[3] };
            const ia = inside(box, pa);
            if (ia == inside(box, pb)) continue; // whole: selected; outside: not
            try ends.append(e.gpa, .{ .obj = k, .at = if (ia) pa else pb });
        }
    }
    try e.setPartial(ends.items);
}

/// Fits the camera to the world box of corners `p` and `q`.
pub fn fitWorld(e: *Editor, p: [2]f64, q: [2]f64) void {
    const b: [4]i32 = .{
        satI32(@min(p[0], q[0])), satI32(@min(p[1], q[1])),
        satI32(@max(p[0], q[0])), satI32(@max(p[1], q[1])),
    };
    assert(b[0] <= b[2]);
    assert(b[1] <= b[3]);
    var cam = e.camera();
    cam.fit(e.canvas, b);
    e.setCamera(cam);
}

fn restartLine(e: *Editor, p: Pt) Allocator.Error!void {
    const pts = try e.toolArena().alloc(Pt, 1);
    pts[0] = p;
    e.g.tool = .{ .shape = .{ .form = .line, .pts = pts, .to = p } };
}

fn inside(b: [4]f64, p: Pt) bool {
    const x: f64 = @floatFromInt(p[0]);
    const y: f64 = @floatFromInt(p[1]);
    return x >= b[0] and x <= b[2] and y >= b[1] and y <= b[3];
}

fn orderKey(a: ObjKey, b: ObjKey) std.math.Order {
    return std.math.order(@backingInt(a), @backingInt(b));
}

fn angle(x: f64, y: f64) f64 {
    return @round(std.math.atan2(y, x) * (180.0 / std.math.pi) * 1000.0);
}

fn cw(from: f64, to: f64) f64 {
    return @mod(to - from, 360_000.0);
}

fn satI32(x: f64) i32 {
    if (std.math.isNan(x)) return 0;
    return @intFromFloat(std.math.clamp(@trunc(x), std.math.minInt(i32), std.math.maxInt(i32)));
}

test "three-point arcs pass through their points" {
    const a = arc3(.{ 10_000, 0 }, .{ 0, 10_000 }, .{ 6_000, 8_000 }).?;
    try std.testing.expectEqual(Pt{ 0, 0 }, a.center);
    try std.testing.expectEqual(@as(i32, 10_000), a.r);
    try std.testing.expectEqual(@as(i32, 0), a.start);
    try std.testing.expectEqual(@as(i32, 90_000), a.sweep);
    const b = arc3(.{ 10_000, 0 }, .{ 0, 10_000 }, .{ -10_000, 0 }).?;
    try std.testing.expectEqual(@as(i32, 90_000), b.start);
    try std.testing.expectEqual(@as(i32, 270_000), b.sweep);
    try std.testing.expect(arc3(.{ 0, 0 }, .{ 1, 1 }, .{ 2, 2 }) == null);
}
