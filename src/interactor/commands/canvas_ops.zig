//! The editor's scene and the edit helpers the arms share: the scene kept up to date with the
//! active document, ids drawn from the editor's generator, the selection's pivot and box, and a
//! camera fit.
//!
//! The scene is the Editor's (`e.scene`, `e.syms`); `refresh` rebuilds it when the active
//! document or view changes and follows the document log otherwise. Ops live in the frame
//! arena. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const camera = @import("../../entity/camera/camera.zig");
const expr = @import("../../entity/expr/expr.zig");
const scene = @import("../../entity/scene/scene.zig");
const tool_mod = @import("../../entity/tool/tool.zig");
const ed = @import("editor.zig");
const apply = @import("apply.zig");
const op_marks = @import("op_marks.zig");
const visual_cmd = @import("visual_cmd.zig");
const Editor = ed.Editor;
const Pt = [2]i32;

/// Brings `e.scene` up to the active document and view, its symbol texts evaluated by the
/// document's elab state when that is current. Nothing without an active tab.
pub fn refresh(e: *Editor) Allocator.Error!void {
    const h, const shown = e.active() orelse return;
    const view: scene.View = if (shown == .symbol) .symbol else .schematic;
    const src: scene.Src = .{
        .project = &e.project,
        .h = h,
        .syms = &e.syms,
        .epoch = e.generation,
        .values = e.elab.current(e),
        .look = look(e),
    };
    if (try visual_cmd.sceneFor(e, src, view)) return; // a diff under review draws its own
    const b = e.scene.built;
    const op = op_marks.wanted(e);
    // The operating point's texts and the colours of what changed since the last commit are no
    // object's: with them the scene is only built whole.
    const over = e.visual.wanted();
    const marked = e.op.drawn.done or op.done or e.visual.over != null or over != null;
    const same = b != null and b.?.h.eql(h) and b.?.view == view and
        std.meta.eql(op, e.op.drawn) and std.meta.eql(over, e.visual.over) and
        std.meta.eql(b.?.look, src.look);
    if (same and b.?.epoch == e.generation) return; // idle: zero work
    // Before an update too: a placed or pasted instance of a cell not drawn yet needs its
    // symbol, else it draws as the missing-cell placeholder. Cached cells cost a compare.
    if (view == .schematic) try refreshSymbols(e, h);
    if (same and !marked and try scene.update(&e.scene, e.gpa, src, try computed(e, h))) return;
    try scene.build(&e.scene, e.gpa, src, view);
    e.op.drawn = op;
    if (op.done) try op_marks.draw(e);
    try visual_cmd.overlay(e, src, view);
    assert(e.scene.built == null or e.scene.built.?.h.eql(h));
}

/// How the canvas draws instances (Symbol, Draw symbols as; View, Show, Text in symbols).
pub fn look(e: *const Editor) scene.Look {
    return .{ .boxes = @fromBackingInt(e.opts.show_symbols), .texts = e.opts.symbol_text };
}

/// The instances of `h` with an override that is an expression (`2*wunit`): what they show may
/// change with an edit elsewhere. In the frame arena.
fn computed(e: *Editor, h: doc.open.DocHandle) Allocator.Error![]const scene.ObjKey {
    const d = e.project.doc(h) orelse return &.{};
    var out: std.ArrayList(scene.ObjKey) = .empty;
    const rows = d.instances.slice();
    for (rows.items(.id), rows.items(.attrs)) |id, attrs| {
        const text = for (attrs.start..attrs.end()) |i| {
            const v = d.pool.values(@intCast(i));
            if (v.len == 1 and isExpr(d, v[0])) break true;
        } else false;
        if (text) try out.append(e.frame.allocator(), .init(.instances, @backingInt(id)));
    }
    return out.items;
}

/// Whether value `v` is computed: from a parameter of `d` by its name, or by an operator.
fn isExpr(d: *const doc.Document, v: doc.Sym) bool {
    const text = d.strings.get(v);
    if (d.params.len > 0 and doc.open.paramDefault(d, text) != null) return true;
    if (std.mem.indexOfAny(u8, text, "+-*/(") == null) return false;
    return expr.num_text.parseNum(text) == .err;
}

/// The id drawer of one transaction (the editor's generator, ids in the frame arena).
pub fn ids(e: *Editor) scene.edit.Ids {
    assert(e.opts.snap > 0);
    return .{ .rng = &e.rng, .a = e.frame.allocator() };
}

/// A tool transform as the scene's value type.
pub fn xf(x: tool_mod.Xform) scene.xrecord.Xform {
    return .{ .m = x.m, .t = x.t };
}

/// The snapped mean of the selection's anchors (the pointer when none has one).
pub fn pivot(e: *Editor, d: *const doc.Document) Allocator.Error!Pt {
    const recs = try scene.edit.selectedRecords(e.frame.allocator(), d, e.selected());
    var n: f64 = 0;
    for (recs) |r| n += @floatFromInt(@intFromBool(scene.xrecord.anchor(&r.rec) != null));
    if (n == 0) return e.pointerWorld();
    var c: [2]f64 = .{ 0, 0 };
    for (recs) |r| if (scene.xrecord.anchor(&r.rec)) |p| {
        c[0] += @as(f64, @floatFromInt(p[0])) / n;
        c[1] += @as(f64, @floatFromInt(p[1])) / n;
    };
    assert(n <= @as(f64, @floatFromInt(e.selected().len)));
    return .{ scene.xrecord.snap(c[0], e.opts.snap), scene.xrecord.snap(c[1], e.opts.snap) };
}

/// The union of the selected objects' boxes in the scene; null when none is drawn.
pub fn selectionBox(e: *const Editor) ?[4]i32 {
    var b: ?[4]i32 = null;
    for (e.selected()) |k| {
        const i = e.scene.find(k) orelse continue;
        const o = e.scene.objs.bbox(i);
        b = if (b) |c| .{
            @min(c[0], o[0]),
            @min(c[1], o[1]),
            @max(c[2], o[2]),
            @max(c[3], o[3]),
        } else o;
    }
    assert(b == null or (b.?[0] <= b.?[2] and b.?[1] <= b.?[3]));
    return b;
}

/// The least a fit shows, units: one part is not blown up to the whole window.
const LEAST_W = 400;
const LEAST_H = 240;

/// Fits the camera to `b` padded by 20 units (nothing on an empty canvas).
pub fn fit(e: *Editor, b: [4]i32) void {
    assert(b[0] <= b[2]);
    assert(b[1] <= b[3]);
    if (e.canvas.x1 <= e.canvas.x0 or e.canvas.y1 <= e.canvas.y0) return;
    const dx = @max(20, @divTrunc(LEAST_W - @divTrunc(b[2] -| b[0], scene.UNIT), 2)) * scene.UNIT;
    const dy = @max(20, @divTrunc(LEAST_H - @divTrunc(b[3] -| b[1], scene.UNIT), 2)) * scene.UNIT;
    fitBox(e, .{ b[0] -| dx, b[1] -| dy, b[2] +| dx, b[3] +| dy });
}

/// The view strip floats over this much of the canvas, px from its top, in an interface of its
/// normal size.
const STRIP: f64 = 38;

/// The canvas below its view strip; all of it when that would leave nothing.
fn below(e: *const Editor) camera.Rect {
    var out = e.canvas;
    out.y0 += STRIP * @as(f64, @floatFromInt(e.opts.ui_zoom)) / 100;
    return if (out.y1 > out.y0) out else e.canvas;
}

/// Fits the camera to world box `b` in the canvas below its view strip.
pub fn fitBox(e: *Editor, b: [4]i32) void {
    const room = below(e);
    var cam = e.camera();
    cam.fit(room, b);
    cam.cy -= (room.y0 - e.canvas.y0) / 2 / cam.scale; // the camera's middle is all the canvas's
    assert(cam.scale > 0);
    e.setCamera(cam);
}

/// The first look at a drawing. An empty cell opens at 1 px per unit (a resistor ~60 px, as xschem
/// opens), not fitted: fitting the first object placed in it would zoom onto that one symbol, and
/// the next clicks would land on top of it.
pub fn fitFirst(e: *Editor) void {
    if (e.scene.objs.len() == 0) return e.setCamera(.{ .cx = 0, .cy = 0, .scale = 0.001 });
    fit(e, e.scene.extent);
    e.refitted = e.camera(); // again when the window gets its real size
}

/// Brings the selection into sight: the camera stays when it is all on screen, else its middle goes
/// to the middle of the view, zoomed out when it is larger than that.
pub fn reveal(e: *Editor) void {
    const b = selectionBox(e) orelse return;
    const view = below(e);
    if (view.x1 <= view.x0 or view.y1 <= view.y0 or within(e, view, b)) return;
    var cam = e.camera();
    const w = @as(f64, @floatFromInt(b[2] -| b[0])) * cam.scale;
    const h = @as(f64, @floatFromInt(b[3] -| b[1])) * cam.scale;
    if (w > view.width() or h > view.height()) return fit(e, b);
    cam.cx = (@as(f64, @floatFromInt(b[0])) + @as(f64, @floatFromInt(b[2]))) / 2;
    cam.cy = (@as(f64, @floatFromInt(b[1])) + @as(f64, @floatFromInt(b[3]))) / 2;
    e.setCamera(cam);
    assert(within(e, e.canvas, b));
}

/// The canvas was laid out at `now`. A drawing that was whole on screen stays so in less room (a
/// half opens beside it, a dock, the divider). A rectangle without room is the one frame in which
/// the panes change places: the canvas keeps the last it had.
pub fn resize(e: *Editor, now: camera.Rect) void {
    if (now.x1 <= now.x0 or now.y1 <= now.y0) return;
    const was = e.canvas;
    e.canvas = now;
    keepWhole(e, was);
    assert(e.canvas.x1 > e.canvas.x0);
}

/// Fits the drawing again, under the view strip, when it was whole in the canvas rectangle `was`
/// and is cut in the one there is now. A camera set here follows the canvas, also to more room,
/// until something else moves it: panes that change places pass through small sizes.
fn keepWhole(e: *Editor, was: camera.Rect) void {
    const level = e.session.tabs.level() orelse return;
    if (level.cam == null or e.scene.objs.len() == 0) return; // the first fit is still to come
    if (std.meta.eql(was, e.canvas)) return;
    const ours = e.refitted != null and std.meta.eql(e.refitted.?, e.camera());
    const top = e.camera().toScreen(e.canvas, 0, e.scene.extent[1])[1];
    if (!ours and (!whole(e, was) or (whole(e, e.canvas) and top >= below(e).y0))) return;
    fitBox(e, e.scene.extent);
    e.refitted = e.camera();
    e.flags.status_stale = true; // this frame's canvas is drawn already: it owes one more
    assert(e.camera().scale > 0);
}

/// Whether the drawing lies in `view` as the camera shows it there.
fn whole(e: *const Editor, view: camera.Rect) bool {
    return within(e, view, e.scene.extent);
}

/// Whether box `b` of the drawing does.
fn within(e: *const Editor, view: camera.Rect, b: [4]i32) bool {
    assert(b[0] <= b[2]);
    assert(b[1] <= b[3]);
    const lo = e.camera().toScreen(view, b[0], b[1]);
    const hi = e.camera().toScreen(view, b[2], b[3]);
    return lo[0] >= view.x0 and lo[1] >= view.y0 and hi[0] <= view.x1 and hi[1] <= view.y1;
}

/// The scene object under the pointer.
pub fn hitAt(e: *Editor) Allocator.Error!?u32 {
    const p = e.g.pointer;
    const w = e.camera().toWorld(e.canvas, p[0], p[1]);
    const o = try e.scene.pick(e.frame.allocator(), w, tool_mod.HIT_PX / e.camera().scale);
    assert(o == null or o.? < e.scene.objs.len());
    return o;
}

/// Tools → Break wires at mouse position: cuts the wire under the pointer there (snapped
/// with `align`, else the pointer projected onto an axis-aligned wire).
pub fn cutWire(
    e: *Editor,
    reqs: *apply.Reqs,
    h: doc.open.DocHandle,
    aligned: bool,
) Allocator.Error!void {
    const o = try hitAt(e) orelse return e.refuse("no wire under the pointer");
    if (e.scene.objs.keys()[o].table() != .wires) return e.refuse("no wire under the pointer");
    const g = e.scene.objs.geoms()[o];
    const w = e.camera().toWorld(e.canvas, e.g.pointer[0], e.g.pointer[1]);
    var p: Pt = if (aligned) e.pointerWorld() else .{ roundI32(w[0]), roundI32(w[1]) };
    if (g[1] == g[3]) p[1] = g[1] else if (g[0] == g[2]) p[0] = g[0];
    const d = e.project.doc(h) orelse return;
    var id = ids(e);
    const ops = try scene.cut.breakAt(e.frame.allocator(), d, &.{p}, &id);
    if (ops.len == 0) try e.refuse("the cut point is not inside the wire");
    try apply.commit(e, reqs, h, "cut wire", ops);
}

/// Refreshes `e.syms` for every cell document `h` instantiates (symbol epoch 0).
pub fn refreshSymbols(e: *Editor, h: doc.open.DocHandle) Allocator.Error!void {
    try e.syms.refreshAll(e.gpa, e.frame.allocator(), &e.project, h);
}

fn roundI32(v: f64) i32 {
    if (std.math.isNan(v)) return 0;
    return @intFromFloat(std.math.clamp(@round(v), std.math.minInt(i32), std.math.maxInt(i32)));
}

test "a part picked in a list comes into sight, and one in sight moves nothing" {
    const t = std.testing;
    const dispatch_test = @import("test/dispatch_test.zig");
    const text = try dispatch_test.fixture("ota5t.shcomp");
    defer t.allocator.free(text);
    var e = try dispatch_test.open(text, "ota5t.shcomp");
    defer e.deinit();
    const frame = @import("frame.zig");
    const zoom = [1]@import("dispatch.zig").Request{.{ .command = "view.zoom_full" }};
    _ = try frame.step(&e, .{}, 1);
    _ = try frame.step(&e, .{ .routed = &zoom }, 2);
    const row = [1]@import("dispatch.zig").Request{
        .{ .command = "explorer.pick", .node = "explorer.inst.0" },
    };
    _ = try frame.step(&e, .{ .routed = &row }, 3);
    try t.expect(e.flags.reveal and e.selected().len == 1);
    const whole_view = e.camera();
    reveal(&e);
    try t.expectEqual(whole_view, e.camera());
    var away = whole_view;
    away.cx += 4000 * scene.UNIT;
    e.setCamera(away);
    try t.expect(!within(&e, e.canvas, selectionBox(&e).?));
    reveal(&e);
    try t.expect(within(&e, e.canvas, selectionBox(&e).?));
    try t.expectEqual(whole_view.scale, e.camera().scale); // it only moved
    away.scale *= 1000; // closer than the part is large
    e.setCamera(away);
    reveal(&e);
    try t.expect(within(&e, e.canvas, selectionBox(&e).?));
}

test "a drawing that is whole on screen stays whole in less room; one zoomed into stays put" {
    const t = std.testing;
    const dispatch_test = @import("test/dispatch_test.zig");
    const text = try dispatch_test.fixture("ota5t.shcomp");
    defer t.allocator.free(text);
    var e = try dispatch_test.open(text, "ota5t.shcomp");
    defer e.deinit();
    const zoom = [1]@import("dispatch.zig").Request{.{ .command = "view.zoom_full" }};
    _ = try @import("frame.zig").step(&e, .{}, 1);
    _ = try @import("frame.zig").step(&e, .{ .routed = &zoom }, 2);
    const was = e.canvas;
    try t.expect(whole(&e, was));
    // Clear of the view strip, in an interface of any size.
    for ([_]u16{ 100, 250 }) |size| {
        e.opts.ui_zoom = size;
        fit(&e, e.scene.extent);
        const top = e.camera().toScreen(was, 0, e.scene.extent[1])[1];
        try t.expect(top >= was.y0 + STRIP * @as(f64, @floatFromInt(size)) / 100);
        try t.expect(whole(&e, was));
    }
    e.opts.ui_zoom = 100;
    fit(&e, e.scene.extent);
    var third = was;
    third.x1 = was.x0 + was.width() / 3;
    try t.expect(!whole(&e, third));
    const least = e.camera().scale / 6; // a third of the width, and not the smallest scale
    var none = was;
    none.x1 = was.x0; // the frame in which a dock opens
    e.flags.status_stale = false;
    resize(&e, none);
    resize(&e, third);
    try t.expect(whole(&e, third));
    try t.expect(e.flags.status_stale); // a still pointer brings no frame to draw it in
    try t.expect(e.camera().scale > least);
    const small = e.camera().scale;
    resize(&e, was); // the room is back, and no one moved the camera: it follows
    try t.expect(whole(&e, was) and e.camera().scale > 1.5 * small);
    resize(&e, third);
    var near = e.camera();
    near.scale *= 8;
    e.setCamera(near);
    third.x1 -= 50;
    resize(&e, third);
    try t.expectEqual(near, e.camera());
}

test "a symbol shows what its overrides come to, and follows an edit of what they name" {
    const t = std.testing;
    const dispatch_test = @import("test/dispatch_test.zig");
    const text = "schemify 1 shcomp\n\nparam wunit 1u\n\nimpl sch schematic\n\n" ++
        "inst 0m0001 core:nmos4\n  at 0 0 R0\n  name M1\n  w 2*wunit\n";
    var e = try dispatch_test.open(text, "p.shcomp");
    defer e.deinit();
    const core = [_]doc.index.File{
        .{ .path = "nmos4.shprim", .bytes = doc.core_lib.coreFile("nmos4").? },
    };
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(t.allocator);
    _ = try e.project.indexLibrary(t.allocator, "core", "/core", &core, &pd);
    e.generation += 1; // the index is new
    const frame = @import("frame.zig");
    _ = try frame.step(&e, .{}, 1);
    try t.expect(std.mem.indexOf(u8, e.scene.prims.texts.text.items, "2u/180n") != null);
    const set: @import("dispatch.zig").Request = .{
        .command = "cell.set",
        .arg = "cell.param.0.default 3u",
    };
    _ = try frame.step(&e, .{ .routed = &.{set} }, 2);
    _ = try frame.step(&e, .{}, 3);
    try t.expect(std.mem.indexOf(u8, e.scene.prims.texts.text.items, "6u/180n") != null);
}
