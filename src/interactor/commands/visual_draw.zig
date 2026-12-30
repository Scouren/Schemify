//! The visual diff's overlay: a `DocDiff` drawn as decor rows over the scene of its new side, on
//! the diff layers. Added objects get a box on `diff.add` and a `+` badge; removed ones a ghost of
//! what they were on `diff.del` and a `-`; modified ones a box on `diff.mod` and their changed
//! values as a label; moved or edited-in-place ones a faint ghost at the old place and an arrow to
//! the new one; the wires of every net a change touches are haloed on `diff.net`.
//!
//! The decor rows carry no scene object (owner `NONE`, as the junction dots), so a pick never
//! hits them and the next scene build drops them. A ghost is the old object's own primitives,
//! copied out of a scene of the old version onto the ghost layer. Texts are ASCII.
//! Changed objects are recoloured (`tint`); one that draws nothing is boxed. ponytail: no hover
//! tooltip (the changes list rows carry it). Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const canvas = @import("../../entity/canvas/canvas.zig");
const doc = @import("../../entity/doc/doc.zig");
const scene = @import("../../entity/scene/scene.zig");
const format = @import("../../entity/format/format.zig");
const selection = @import("../../entity/selection/selection.zig");
const text = @import("visual_text.zig");

const Build = scene.build_mod.Build;
const Scene = scene.Scene;
const Document = doc.Document;
const DocDiff = doc.docdiff.DocDiff;
const ObjKey = selection.ObjKey;
const TableId = doc.TableId;
const layer = canvas.layer;
const NONE = scene.NONE;
const UNIT = scene.UNIT;

/// Text height of a badge and a change label.
const TEXT = 11 * UNIT;
/// Gap between an object's box and what is drawn beside it.
const PAD = 4 * UNIT;
/// Half the margin a changed object's box keeps from the object.
const MARGIN = 2 * UNIT;

/// The scene key of a record of `kind` keyed `key` at table row `row` of `d`.
fn objKey(kind: format.RecordKind, key: []const u8, row: u32, d: *const Document) ?ObjKey {
    const t = TableId.of(kind) orelse return null;
    const k: u32 = switch (kind.keyRule()) {
        .id => @backingInt(doc.ObjId.find(key, &d.strings) orelse return null),
        .name, .type_name, .position, .header => row,
    };
    return .init(t, k);
}

/// Whether a scene draws objects of table `t` (schematic objects, symbol pins and graphics).
fn drawn(t: TableId) bool {
    return switch (t) {
        .instances, .wires, .labels, .ports, .noconns, .texts, .shapes, .pins, .graphics => true,
        else => false,
    };
}

/// The scene object of each diff row on the new side, null for a removed object or one the
/// scene does not draw. `new` is the document the scene was built from.
pub fn objects(a: Allocator, sc: *const Scene, d: *const DocDiff, new: *const Document) ![]?u32 {
    const out = try a.alloc(?u32, d.len());
    for (out, 0..) |*o, i| {
        o.* = null;
        if (d.change[i] == .removed) continue;
        const key = objKey(d.kind[i], d.key[i], d.row[i][1], new) orelse continue;
        o.* = sc.find(key);
    }
    return out;
}

/// What `decorate` reads: the scene (of `new`) to draw into, the diff and each row's object,
/// and the old version with the symbol cache a ghost is drawn from.
pub const Input = struct {
    gpa: Allocator,
    sc: *Scene,
    diff: *const DocDiff,
    objs: []const ?u32,
    new: *const Document,
    old: *const Document,
    src: scene.Src,
    view: scene.View,
    /// The table the tint is made in, and the colours of an added and a changed object.
    tint: *canvas.Marks,
    colors: [2]u32,
};

/// Appends the overlay to `in.sc`'s primitives.
// tidy: allow-fn(function-too-long) one pass over the rows, a case per change
pub fn decorate(in: Input) !void {
    var arena: std.heap.ArenaAllocator = .init(in.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var b: Build = .{ .sc = in.sc, .gpa = in.gpa };
    const marked = try tint(a, in);
    for (try rewired(a, in)) |o| {
        const g = in.sc.objs.geoms()[o];
        try line(&b, .{ g[0], g[1] }, .{ g[2], g[3] }, layer.DIFF_NET);
    }
    var old_scene: ?Scene = null;
    defer if (old_scene) |*s| s.deinit(in.gpa);
    const d = in.diff;
    for (0..d.len()) |i| {
        const table = TableId.of(d.kind[i]) orelse continue;
        // The symbol's pins and shapes are drawn in the symbol, the rest in the schematic.
        const in_symbol = table == .pins or table == .graphics;
        if (!drawn(table) or in_symbol != (in.view == .symbol)) continue;
        const from, const to = .{ d.from[i], d.to[i] };
        const at: [4]i32 = .{ to[0], to[1], to[0], to[1] };
        const box: [4]i32 = if (in.objs[i]) |o| in.sc.objs.bbox(o) else at;
        switch (d.change[i]) {
            .added => {
                if (!isMarked(marked, in.objs[i])) try outline(&b, box, layer.DIFF_ADD);
                try badge(&b, box[2] +| PAD, box[1] -| PAD -| TEXT, layer.DIFF_ADD, "+");
            },
            .removed => {
                if (d.old[i] != null) {
                    try ghost(in, &b, &old_scene, i, layer.DIFF_DEL);
                }
                try badge(&b, from[0] +| PAD, from[1] -| PAD -| TEXT, layer.DIFF_DEL, "-");
            },
            .modified, .moved => {
                const shifted = !std.meta.eql(from, to);
                if (rerouted(d, i)) {
                    try ghost(in, &b, &old_scene, i, layer.DIFF_DEL);
                } else if (changedGeometry(d, i)) {
                    try ghost(in, &b, &old_scene, i, layer.DIFF_GHOST);
                }
                if (shifted) try arrow(&b, from, to);
                const after = if (changedGeometry(d, i)) layer.DIFF_ADD else layer.DIFF_MOD;
                if (!isMarked(marked, in.objs[i])) try outline(&b, box, after);
                if (d.change[i] == .modified) {
                    try badge(&b, box[0], box[3] +| PAD, layer.DIFF_MOD, try text.label(a, d, i));
                }
            },
        }
    }
    assert(in.sc.prims.texts.labels.len == in.sc.owner[5].items.len);
}

/// Marks added or relocated shapes with the addition color, property changes with the edit
/// color. Returns which scene objects took it; the rest are boxed instead.
fn tint(a: Allocator, in: Input) ![]const bool {
    assert(in.objs.len == in.diff.len());
    const n = in.sc.objs.len();
    const color = try a.alloc(u32, n);
    @memset(color, 0);
    for (in.objs, 0..) |maybe, i| {
        const o = maybe orelse continue;
        const added = in.diff.change[i] == .added or changedGeometry(in.diff, i);
        color[o] = if (added) in.colors[0] else in.colors[1];
    }
    const marked = try a.alloc(bool, n);
    @memset(marked, false);
    in.tint.deinit(in.gpa);
    in.tint.* = .{};
    for (0..5) |kind| for (in.sc.owner[kind].items, 0..) |own, row| {
        if (own >= n or color[own] == 0) continue; // `NONE` (a dot) is past `n`
        const k: u8 = @intCast(kind);
        try in.tint.push(in.gpa, @fromBackingInt(k), @intCast(row), color[own]);
        marked[own] = true;
    };
    // A text is no mark's: its row goes to the layer of that colour.
    const on = in.sc.prims.texts.labels.items(.layer);
    for (in.sc.owner[5].items, on) |own, *l| {
        if (own >= n or color[own] == 0) continue;
        l.* = if (color[own] == in.colors[0]) layer.DIFF_ADD else layer.DIFF_MOD;
        marked[own] = true;
    }
    return marked;
}

/// A relocated shape contributes an old footprint even if a property changed with its pose.
fn changedGeometry(d: *const DocDiff, i: usize) bool {
    if (d.change[i] == .moved or !std.meta.eql(d.from[i], d.to[i])) return true;
    if (rerouted(d, i)) return true;
    for (d.props(i)) |p| {
        if (std.mem.eql(u8, p.name, "at") or std.mem.eql(u8, p.name, "orient")) return true;
    }
    return false;
}

/// A changed wire route contributes both the removed segment and its replacement.
fn rerouted(d: *const DocDiff, i: usize) bool {
    if (d.kind[i] != .wire or d.change[i] != .modified) return false;
    for (d.props(i)) |p| {
        if (std.mem.eql(u8, p.name, "x") or std.mem.eql(u8, p.name, "y")) return true;
    }
    return false;
}

fn isMarked(marked: []const bool, obj: ?u32) bool {
    return if (obj) |o| marked[o] else false;
}

/// Draws old row `i` where it was, its primitives copied onto `on`; the old scene is built on
/// first use. A row the old scene does not draw leaves nothing.
fn ghost(in: Input, b: *Build, old: *?Scene, i: usize, on: u8) !void {
    assert(on < canvas.LAYERS);
    const key = objKey(in.diff.kind[i], in.diff.key[i], in.diff.row[i][0], in.old) orelse return;
    if (old.* == null) {
        old.* = .{};
        try scene.buildOf(&old.*.?, in.gpa, in.src, in.old, in.view);
    }
    const sc = &old.*.?;
    const o = sc.find(key) orelse return;
    const p = &sc.prims;
    for (sc.owner[0].items, 0..) |own, r| if (own == o) {
        var l = p.lines.get(r);
        l.layer = on;
        try b.sc.prims.line(b.gpa, l);
        try b.owned(.lines, NONE);
    };
    for (sc.owner[1].items, 0..) |own, r| if (own == o) {
        var l = p.rects.get(r);
        l.layer = on;
        try b.sc.prims.rect(b.gpa, l);
        try b.owned(.rects, NONE);
    };
    for (sc.owner[2].items, 0..) |own, r| if (own == o) {
        var arc = p.arcs.get(r);
        arc.layer = on;
        try b.sc.prims.arc(b.gpa, arc);
        try b.owned(.arcs, NONE);
    };
    try ghostChains(b, sc, o, on);
    for (sc.owner[5].items, 0..) |own, r| if (own == o) {
        const lb = p.texts.labels.get(r);
        const s = p.texts.text.items[canvas.chain(p.texts.labels.items(.end), r).start..lb.end];
        const row: canvas.Text = .{
            .x = lb.x,
            .y = lb.y,
            .size = lb.size,
            .layer = on,
            .rot = lb.rot,
        };
        try b.sc.prims.text(b.gpa, row, s);
        try b.owned(.texts, NONE);
    };
}

/// The polylines and polygons of object `o` of `sc`, copied onto `on`.
fn ghostChains(b: *Build, sc: *const Scene, o: u32, on: u8) !void {
    assert(o < sc.objs.len());
    for ([_]bool{ false, true }) |closed| {
        const polys = if (closed) &sc.prims.polygons else &sc.prims.polylines;
        const owners = sc.owner[if (closed) 4 else 3].items;
        for (owners, 0..) |own, r| if (own == o) {
            const span = canvas.chain(polys.chains.items(.end), r);
            const xs = polys.points.items(.x)[span.start..span.end];
            const ys = polys.points.items(.y)[span.start..span.end];
            if (xs.len < 2) continue;
            var small: [64][2]i32 = undefined;
            const pts = if (xs.len <= small.len)
                small[0..xs.len]
            else
                try b.gpa.alloc([2]i32, xs.len);
            defer if (xs.len > small.len) b.gpa.free(pts);
            for (pts, xs, ys) |*q, x, y| q.* = .{ x, y };
            const c = polys.chains.get(r);
            try b.sc.prims.poly(b.gpa, pts, closed, on, c.style);
            try b.owned(if (closed) .polygons else .polylines, NONE);
        };
    }
}

/// The wires of the nets a change touches, as scene objects: every wire connected (end to
/// end) to a connection point of an added, moved or modified object, or to where a removed
/// wire, label or port ended.
// ponytail: geometric connectivity through wire ends only; a T on a wire's middle and two
// labels of one name do not join (elab's nets would; upgrade: run `elab.connect` on both
// versions and compare pin sets per net).
fn rewired(a: Allocator, in: Input) ![]const u32 {
    const d = in.diff;
    var changed: std.ArrayList(u32) = .empty;
    var seeds: std.ArrayList([2]i32) = .empty;
    for (0..d.len()) |i| {
        if (!wiring(d.kind[i])) continue;
        if (in.objs[i]) |o| try changed.append(a, o);
        if (d.old[i]) |rec| try ends(a, &seeds, rec);
    }
    std.mem.sort(u32, changed.items, {}, std.sort.asc(u32));
    const conn = in.sc.conn.slice();
    for (conn.items(.p), conn.items(.owner)) |p, o| {
        if (std.sort.binarySearch(u32, changed.items, o, order) != null) try seeds.append(a, p);
    }
    if (seeds.items.len == 0) return &.{};
    var wires: std.ArrayList(u32) = .empty;
    for (in.sc.objs.keys(), 0..) |k, o| if (k.table() == .wires) try wires.append(a, @intCast(o));
    const parent = try a.alloc(u32, wires.items.len);
    for (parent, 0..) |*p, w| p.* = @intCast(w);
    var at: std.AutoHashMapUnmanaged([2]i32, u32) = .empty;
    for (wires.items, 0..) |o, w| {
        const g = in.sc.objs.geoms()[o];
        for ([_][2]i32{ .{ g[0], g[1] }, .{ g[2], g[3] } }) |p| {
            const got = try at.getOrPut(a, p);
            if (got.found_existing) {
                parent[find(parent, @intCast(w))] = find(parent, got.value_ptr.*);
            } else got.value_ptr.* = @intCast(w);
        }
    }
    const hit = try a.alloc(bool, wires.items.len);
    @memset(hit, false);
    for (seeds.items) |p| if (at.get(p)) |w| {
        hit[find(parent, w)] = true;
    };
    var out: std.ArrayList(u32) = .empty;
    for (wires.items, 0..) |o, w| if (hit[find(parent, @intCast(w))]) try out.append(a, o);
    assert(out.items.len <= wires.items.len);
    return out.items;
}

fn order(want: u32, have: u32) std.math.Order {
    return std.math.order(want, have);
}

fn find(parent: []u32, x: u32) u32 {
    var i = x;
    while (parent[i] != i) {
        parent[i] = parent[parent[i]];
        i = parent[i];
    }
    return i;
}

fn wiring(k: format.RecordKind) bool {
    return k == .wire or k == .label or k == .port or k == .inst;
}

/// Where a wire, label or port record connected: a wire's two ends, a label's or port's point
/// (an instance's pins are not known from the record alone).
fn ends(a: Allocator, out: *std.ArrayList([2]i32), rec: doc.RecordBuf) !void {
    const f = rec.fields;
    const c = struct {
        fn at(fs: [][]const u8, i: usize) ?i32 {
            return if (i < fs.len) format.parseCoord(fs[i]) catch null else null;
        }
    }.at;
    switch (rec.kind) {
        .wire => for ([_]usize{ 1, 3 }) |i| {
            if (c(f, i)) |x| if (c(f, i + 1)) |y| try out.append(a, .{ x, y });
        },
        .label, .port => if (c(f, 1)) |x| if (c(f, 2)) |y| try out.append(a, .{ x, y }),
        else => {},
    }
}

// ---- decor rows (owner NONE) ----

fn line(b: *Build, p: [2]i32, q: [2]i32, on: u8) !void {
    try b.sc.prims.line(b.gpa, .{ .x0 = p[0], .y0 = p[1], .x1 = q[0], .y1 = q[1], .layer = on });
    try b.owned(.lines, NONE);
}

/// A box around `box`, kept `MARGIN` from the object.
fn outline(b: *Build, box: [4]i32, on: u8) !void {
    const m = MARGIN;
    try b.sc.prims.rect(b.gpa, .{
        .x0 = box[0] -| m,
        .y0 = box[1] -| m,
        .x1 = box[2] +| m,
        .y1 = box[3] +| m,
        .layer = on,
    });
    try b.owned(.rects, NONE);
}

fn badge(b: *Build, x: i32, y: i32, on: u8, s: []const u8) !void {
    if (s.len == 0) return;
    try b.sc.prims.text(b.gpa, .{ .x = x, .y = y, .size = TEXT, .layer = on }, s);
    try b.owned(.texts, NONE);
}

/// A thin arrow from `p` to `q` on `diff.mod`.
fn arrow(b: *Build, p: [2]i32, q: [2]i32) !void {
    try line(b, p, q, layer.DIFF_MOD);
    const dx: f64 = @floatFromInt(@as(i64, q[0]) - p[0]);
    const dy: f64 = @floatFromInt(@as(i64, q[1]) - p[1]);
    const len = std.math.hypot(dx, dy);
    if (len < 1.0) return;
    const head = @min(@as(f64, @floatFromInt(6 * UNIT)), len / 2.0);
    const ux, const uy = .{ dx / len, dy / len };
    for ([_]f64{ 1.0, -1.0 }) |side| {
        const x = @as(f64, @floatFromInt(q[0])) - head * (ux - side * 0.5 * uy);
        const y = @as(f64, @floatFromInt(q[1])) - head * (uy + side * 0.5 * ux);
        try line(b, q, .{ canvas.camera.satI32(x), canvas.camera.satI32(y) }, layer.DIFF_MOD);
    }
}
