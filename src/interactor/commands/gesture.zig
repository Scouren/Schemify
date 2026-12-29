//! Canvas pointer events through the tool state machine: presses, drags, boxes, zoom boxes, pans,
//! the wheel, mouse chords from the keymap, and a plugin tool's pointer events.
//!
//! The scene is read through `finish.Scene` (`frame` makes it from the editor's scene): hits and
//! box selections use each object's bounding box with the pick tolerance (`HIT_PX / scale`). A
//! gesture end that edits a document goes to `finish.zig`. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const keymap = @import("../../entity/keymap/keymap.zig");
const tool_mod = @import("../../entity/tool/tool.zig");
const selection = @import("../../entity/selection/selection.zig");
const ed = @import("editor.zig");
const finish = @import("finish.zig");
const placing = @import("placing.zig");
const dispatch = @import("dispatch.zig");
const arms = @import("arms.zig");
const apply = @import("apply.zig");
const props_cmd = @import("props_cmd.zig");
const vertex_cmd = @import("vertex_cmd.zig");
const Editor = ed.Editor;
const Scene = finish.Scene;
const ObjKey = selection.ObjKey;
const Pt = selection.Pt;
const Mods = keymap.Mods;
const Press = @FieldType(tool_mod.Tool, "press");
const Cmd = @import("../../entity/commands/cmd.zig").Cmd;

/// A mouse button.
pub const Button = enum(u8) { left, middle, right };

/// One canvas input event (logical px); keys and text are routed elsewhere.
pub const InputEvent = union(enum(u8)) {
    move: [2]f32,
    down: struct { at: [2]f32, button: Button },
    up: struct { at: [2]f32, button: Button },
    wheel: struct { at: [2]f32, dy: f32 },
};

/// One canvas event through the tool state machine. Returns whether anything changed.
pub fn gesture(
    e: *Editor,
    reqs: *apply.Reqs,
    scene: *const Scene,
    ev: InputEvent,
    now: u64,
) Allocator.Error!bool {
    assert(scene.keys.len == scene.bbox.len);
    if (e.active() == null) return false;
    if (e.g.tool == .plugin and e.g.pan == null) if (pluginPointer(ev)) |p| {
        e.g.pointer = p.at;
        const w = worldSnapped(e, p.at);
        try e.out.pointer.append(e.gpa, .{
            .owner = e.g.tool.plugin.owner,
            .phase = p.phase,
            .button = p.button,
            .at = w,
            .mods = e.g.mods,
        });
        return true;
    };
    return switch (ev) {
        .move => |at| pointerMove(e, scene, at),
        .down => |d| pointerDown(e, reqs, scene, d.at, d.button, now),
        .up => |u| pointerUp(e, reqs, scene, u.at, u.button),
        .wheel => |w| wheel(e, reqs, w.at, w.dy),
    };
}

/// The object under screen point `at`: the smallest bounding box within the pick
/// tolerance of the world point.
// ponytail: bounding boxes, O(objects); the scene's primitive pick and grid index when the
// scene port lands.
pub fn hitAt(e: *const Editor, scene: *const Scene, at: [2]f32) ?u32 {
    const w = worldAt(e, at);
    const tol = tool_mod.HIT_PX / e.camera().scale;
    var best: ?u32 = null;
    var area: f64 = std.math.inf(f64);
    for (scene.bbox, 0..) |b, i| {
        const x0 = @as(f64, @floatFromInt(b[0])) - tol;
        const y0 = @as(f64, @floatFromInt(b[1])) - tol;
        const x1 = @as(f64, @floatFromInt(b[2])) + tol;
        const y1 = @as(f64, @floatFromInt(b[3])) + tol;
        if (w[0] < x0 or w[0] > x1 or w[1] < y0 or w[1] > y1) continue;
        const a = (x1 - x0) * (y1 - y0);
        if (a < area) {
            area = a;
            best = @intCast(i);
        }
    }
    assert(best == null or best.? < scene.keys.len);
    return best;
}

/// The objects inside the world box `b` (or touching it, `touch`), in scene order.
fn selectBox(
    gpa: Allocator,
    scene: *const Scene,
    b: [4]f64,
    touch: bool,
    out: *std.ArrayList(u32),
) Allocator.Error!void {
    const x0 = @min(b[0], b[2]);
    const y0 = @min(b[1], b[3]);
    const x1 = @max(b[0], b[2]);
    const y1 = @max(b[1], b[3]);
    for (scene.bbox, 0..) |o, i| {
        var f: [4]f64 = undefined;
        for (&f, o) |*x, v| x.* = @floatFromInt(v);
        const in = if (touch)
            f[0] <= x1 and f[2] >= x0 and f[1] <= y1 and f[3] >= y0
        else
            f[0] >= x0 and f[2] <= x1 and f[1] >= y0 and f[3] <= y1;
        if (in) try out.append(gpa, @intCast(i));
    }
    assert(out.items.len <= scene.bbox.len);
}

fn pointerMove(e: *Editor, scene: *const Scene, at: [2]f32) Allocator.Error!bool {
    assert(std.math.isFinite(at[0]));
    assert(std.math.isFinite(at[1]));
    const prev = e.g.pointer;
    e.g.pointer = at;
    if (e.g.pan) |p| {
        var cam = e.camera();
        cam.pan(@floatCast(at[0] - p[0]), @floatCast(at[1] - p[1]));
        e.setCamera(cam);
        e.g.pan = at;
        return true;
    }
    const w = worldSnapped(e, at);
    const raw = worldAt(e, at);
    const c = e.opts.constrain;
    if (e.g.start_pending) try startAt(e, w);
    switch (e.g.tool) {
        .press => |p| {
            const dx = at[0] - p.at[0];
            const dy = at[1] - p.at[1];
            const far = dx * dx + dy * dy >= tool_mod.DRAG_PX * tool_mod.DRAG_PX;
            if (far) startDrag(e, scene, p, w, raw);
        },
        .box => |*b| b.to = raw,
        .zoom => |*z| z.to = raw,
        .move => |*m| m.to = tool_mod.constrain(m.from, w, c),
        .wire => |*wr| wr.to = tool_mod.constrain(wr.from, w, c),
        .shape => |*s| s.to = tool_mod.constrain(s.pts[s.pts.len - 1], w, c),
        .place => |*p| p.at = w,
        .vertex => |*v| v.to = w,
        // The status line shows the pointer coordinates.
        .idle, .zoom_armed, .unselect_armed, .plugin => return prev[0] != at[0] or prev[1] != at[1],
    }
    return true;
}

/// Moves the start of the wire, shape or move that waits for its first press (`start_pending`).
fn startAt(e: *Editor, w: Pt) Allocator.Error!void {
    switch (e.g.tool) {
        .wire => |*wr| wr.* = .{ .from = w, .to = w, .drag = wr.drag },
        .move => |*m| m.from = w,
        .shape => |*s| {
            assert(s.pts.len == 1);
            if (std.meta.eql(s.pts[0], w)) return;
            const pts = try e.toolArena().alloc(Pt, 1);
            pts[0] = w;
            s.* = .{ .form = s.form, .pts = pts, .to = w };
        },
        else => e.g.start_pending = false, // Escape or another tool ended it
    }
}

/// A press dragged past `DRAG_PX`: a move of the selection when it started on a selected
/// object or partial wire, else a selection box.
fn startDrag(e: *Editor, scene: *const Scene, p: Press, w: Pt, raw: [2]f64) void {
    const shift = e.g.mods & Mods.SHIFT != 0;
    const ctrl = e.g.mods & Mods.CTRL != 0;
    const alt = e.g.mods & Mods.ALT != 0;
    const on_selected = if (p.hit) |o| blk: {
        const k = scene.keys[o];
        for (e.selected()) |s| if (s == k) break :blk true;
        for (e.partialEnds()) |x| if (x.obj == k) break :blk true;
        break :blk false;
    } else false;
    // xschem: Ctrl+drag stretches (swapped by `enable_stretch`), Ctrl+Shift+drag stretches
    // with kissing wires, Shift+drag copies.
    const carry: tool_mod.Carry = if (ctrl and shift) .kiss else if (ctrl)
        .stretchIf(!e.opts.stretch)
    else if (shift) .copy else .stretchIf(e.opts.stretch);
    e.g.tool = if (on_selected)
        .{ .move = .{ .from = p.world, .to = w, .lin = .identity, .carry = carry, .drag = true } }
    else
        .{ .box = .{ .from = worldAt(e, p.at), .to = raw, .flags = .{
            .additive = shift,
            .unselect = alt,
            .partial = !alt and ctrl != e.opts.stretch,
        } } };
    assert(e.g.tool == .move or e.g.tool == .box);
}

fn pointerDown(
    e: *Editor,
    reqs: *apply.Reqs,
    scene: *const Scene,
    at: [2]f32,
    button: Button,
    now: u64,
) Allocator.Error!bool {
    assert(std.math.isFinite(at[0]));
    assert(std.math.isFinite(at[1]));
    e.g.pointer = at;
    if (e.g.space_pan) {
        e.g.space_pan = false;
        e.g.pan = null;
        return true;
    }
    if (button != .left) {
        const key = if (button == .middle) keymap.Key.MOUSE_MIDDLE else keymap.Key.MOUSE_RIGHT;
        const unbound = if (button == .middle) "canvas.pan" else "canvas.zoom_box";
        const name = mouseChord(e, key, unbound);
        if (std.mem.eql(u8, name, "canvas.pan")) {
            e.g.pan = at;
        } else if (std.mem.eql(u8, name, "canvas.zoom_box")) {
            e.g.rzoom = at;
        } else {
            _ = try dispatch.dispatch(e, reqs, name, "", "", .user);
            return true;
        }
        return false;
    }
    const h, const view = e.active().?;
    const w = worldSnapped(e, at);
    if (e.g.start_pending) {
        e.g.start_pending = false;
        try startAt(e, w);
        if (e.g.tool == .wire or e.g.tool == .shape or e.g.tool == .move) return true;
    }
    switch (e.g.tool) {
        .move => |m| if (!m.drag) {
            e.g.tool = .idle;
            try finish.finishMove(e, reqs, m.from, m.to, m.lin, m.carry);
            return true;
        },
        // ponytail: Shift snaps the end to the nearest connection point (scene port)
        .wire => |wr| {
            e.g.tool = .idle;
            try finish.finishWire(e, reqs, wr.from, wr.to);
            return true;
        },
        .shape => |s| {
            e.g.tool = .idle;
            try finish.shapeClick(e, reqs, s.form, s.pts, s.to);
            return true;
        },
        .place => |p| {
            e.g.tool = .idle;
            try placing.finish(e, reqs, h, view, p);
            return true;
        },
        .zoom_armed => {
            const p = worldAt(e, at);
            e.g.tool = .{ .zoom = .{ .from = p, .to = p } };
            return true;
        },
        .unselect_armed => {
            const p = worldAt(e, at);
            e.g.tool = .{ .box = .{ .from = p, .to = p, .flags = .{ .unselect = true } } };
            return true;
        },
        else => {},
    }
    e.g.tool = .idle;
    try pressSelect(e, reqs, scene, at, w, now);
    return true;
}

/// A left press with no tool in progress: double click opens the hit's properties; a
/// press on an unselected connection point starts a wire; otherwise the selection follows
/// the modifiers and the press waits for a drag.
fn pressSelect(
    e: *Editor,
    reqs: *apply.Reqs,
    scene: *const Scene,
    at: [2]f32,
    w: Pt,
    now: u64,
) Allocator.Error!void {
    assert(e.g.tool == .idle);
    assert(scene.keys.len == scene.bbox.len);
    const shift = e.g.mods & Mods.SHIFT != 0;
    const alt = e.g.mods & Mods.ALT != 0;
    const ctrl = e.g.mods & Mods.CTRL != 0;
    const double = if (e.g.last_click) |l|
        now -| l.ms <= tool_mod.DOUBLE_CLICK_MS and @abs(l.x - at[0]) < 4 and @abs(l.y - at[1]) < 4
    else
        false;
    e.g.last_click = .{ .ms = now, .x = at[0], .y = at[1] };
    const hit = hitAt(e, scene, at);
    if (hit != null and double) {
        e.g.last_click = null;
        try e.setSelection(&.{scene.keys[hit.?]});
        _ = try props_cmd.open(e, reqs, e.active().?[0]);
        return;
    }
    if (!shift and !alt and !ctrl and try vertex_cmd.press(e, at)) return;
    if (!shift and !alt and !ctrl and e.active().?[1] == .schematic) {
        if (connAt(e, scene, at, w)) |p| {
            e.g.tool = .{ .wire = .{ .from = p, .to = p, .drag = true } };
            return;
        }
    }
    var sel: std.ArrayList(ObjKey) = .empty;
    defer sel.deinit(e.gpa);
    try sel.appendSlice(e.gpa, e.selected());
    const hit_key: ?ObjKey = if (hit) |o| scene.keys[o] else null;
    var partial = false;
    if (hit_key) |k| for (e.partialEnds()) |x| {
        partial = partial or x.obj == k;
    };
    var fresh = false;
    if (hit_key) |k| {
        if (alt) {
            removeKey(&sel, k);
        } else if (shift) {
            try sel.append(e.gpa, k);
        } else if (!contains(sel.items, k) and !partial) {
            sel.clearRetainingCapacity();
            try sel.append(e.gpa, k);
            fresh = true;
        }
    } else if (!shift) {
        sel.clearRetainingCapacity();
        fresh = true;
    }
    try e.setSelection(sel.items);
    if (fresh) try e.setPartial(&.{});
    e.g.tool = .{ .press = .{ .at = at, .world = w, .hit = hit } };
}

fn pointerUp(
    e: *Editor,
    reqs: *apply.Reqs,
    scene: *const Scene,
    at: [2]f32,
    button: Button,
) Allocator.Error!bool {
    assert(std.math.isFinite(at[0]));
    assert(std.math.isFinite(at[1]));
    e.g.pointer = at;
    switch (button) {
        .middle => {
            e.g.pan = null;
            return false;
        },
        .right => {
            const a = e.g.rzoom orelse return false;
            e.g.rzoom = null;
            const dx = at[0] - a[0];
            const dy = at[1] - a[1];
            if (dx * dx + dy * dy >= tool_mod.DRAG_PX * tool_mod.DRAG_PX) {
                finish.fitWorld(e, worldAt(e, a), worldAt(e, at));
            } else try rightClick(e, reqs, scene, at);
            return true;
        },
        .left => {},
    }
    const t = e.g.tool;
    e.g.tool = .idle;
    switch (t) {
        .move => |m| if (m.drag) try finish.finishMove(e, reqs, m.from, m.to, m.lin, m.carry) else {
            e.g.tool = t;
        },
        .wire => |wr| if (wr.drag) try finish.finishWire(e, reqs, wr.from, wr.to) else {
            e.g.tool = t;
        },
        .vertex => |v| try vertex_cmd.finish(e, reqs, v.key, v.index, v.to),
        .box => |b| try boxEnd(e, scene, b.from, b.to, b.flags),
        .zoom => |z| {
            if (z.from[0] != z.to[0] or z.from[1] != z.to[1]) finish.fitWorld(e, z.from, z.to);
        },
        .press, .idle => {},
        else => e.g.tool = t,
    }
    return true;
}

fn boxEnd(
    e: *Editor,
    scene: *const Scene,
    from: [2]f64,
    to: [2]f64,
    flags: tool_mod.BoxFlags,
) Allocator.Error!void {
    assert(std.math.isFinite(from[0]));
    assert(std.math.isFinite(to[0]));
    var hits: std.ArrayList(u32) = .empty;
    defer hits.deinit(e.gpa);
    try selectBox(e.gpa, scene, .{ from[0], from[1], to[0], to[1] }, to[0] < from[0], &hits);
    var sel: std.ArrayList(ObjKey) = .empty;
    defer sel.deinit(e.gpa);
    if (flags.unselect) {
        var scratch: std.heap.ArenaAllocator = .init(e.gpa);
        defer scratch.deinit();
        const view: selection.SceneView = .{ .obj_keys = scene.keys };
        try selection.unselected(&sel, e.gpa, scratch.allocator(), e.selected(), hits.items, view);
    } else {
        if (flags.additive) try sel.appendSlice(e.gpa, e.selected());
        for (hits.items) |o| try sel.append(e.gpa, scene.keys[o]);
    }
    try e.setSelection(sel.items);
    try finish.boxPartial(e, scene, from, to, flags);
}

/// A right click without a drag: an open polygon ends, another tool aborts; otherwise
/// Shift/Ctrl/Alt pick a wire command, and a plain click opens the context menu: of the selection,
/// which is what is under the pointer when that was not selected yet.
fn rightClick(
    e: *Editor,
    reqs: *apply.Reqs,
    scene: *const Scene,
    at: [2]f32,
) Allocator.Error!void {
    assert(std.math.isFinite(at[0]));
    assert(std.math.isFinite(at[1]));
    const t = e.g.tool;
    e.g.tool = .idle;
    switch (t) {
        .shape => |s| if (s.form == .poly and s.pts.len >= 2) {
            return finish.shapeClick(e, reqs, .poly, s.pts, s.pts[s.pts.len - 1]);
        } else return,
        .idle, .press => {},
        else => return, // abort the tool in progress
    }
    const m = e.g.mods;
    // (Shift, Ctrl, Alt): xschem B3 with modifiers.
    const bits: u3 = (@as(u3, @intFromBool(m & Mods.SHIFT != 0)) << 2) |
        (@as(u3, @intFromBool(m & Mods.CTRL != 0)) << 1) | @intFromBool(m & Mods.ALT != 0);
    const cmd: ?Cmd = switch (bits) {
        0b100 => .select_connected,
        0b010 => .select_connected_stop,
        0b001 => .break_at_mouse_align,
        0b101 => .break_at_mouse,
        else => null,
    };
    if (cmd) |c| {
        _ = try arms.run(e, reqs, c, .edit, "", "");
        return;
    }
    if (hitAt(e, scene, at)) |o| {
        const k = scene.keys[o];
        const ends = for (e.partialEnds()) |x| {
            if (x.obj == k) break true;
        } else false;
        if (!ends and !contains(e.selected(), k)) {
            try e.setSelection(&.{k});
            try e.setPartial(&.{});
        }
    }
    e.dialogs.showAt(.{ .ctx = .{ .selected = e.selected().len > 0 } }, "dialog.ctx", at);
    e.flags.ui_stale = true;
}

fn wheel(e: *Editor, reqs: *apply.Reqs, at: [2]f32, dy: f32) Allocator.Error!bool {
    assert(std.math.isFinite(dy));
    const shift = e.g.mods & Mods.SHIFT != 0;
    const ctrl = e.g.mods & Mods.CTRL != 0;
    const unbound = if (shift) "canvas.pan_x" else if (ctrl) "canvas.pan_y" else "canvas.zoom";
    const name = mouseChord(e, keymap.Key.WHEEL, unbound);
    var cam = e.camera();
    const d: f64 = dy;
    if (std.mem.eql(u8, name, "canvas.pan_x")) {
        cam.pan(d * 40, 0);
    } else if (std.mem.eql(u8, name, "canvas.pan_y")) {
        cam.pan(0, d * 40);
    } else if (std.mem.eql(u8, name, "canvas.zoom")) {
        const f = std.math.pow(f64, tool_mod.ZOOM_STEP, d);
        cam.zoomAt(e.canvas, @floatCast(at[0]), @floatCast(at[1]), f);
    } else {
        _ = try dispatch.dispatch(e, reqs, name, "", "", .user);
        return true;
    }
    e.setCamera(cam);
    return true;
}

/// The command the composed keymap binds to mouse chord `key` with the held modifiers,
/// else `unbound` (the core's gesture).
fn mouseChord(e: *const Editor, key: u32, unbound: []const u8) []const u8 {
    assert(key > keymap.Key.NAMED);
    assert(unbound.len > 0);
    const strings = e.ui_strings orelse return unbound;
    const focus: keymap.Focus = if (e.dialogs.shown != null) .dialog else .canvas;
    const active = keymap.activeContexts(focus, e.g.tool.context());
    const sym = e.keymap.lookupIn(.init(e.g.mods, key), active) orelse return unbound;
    return strings.get(@fromBackingInt(@intCast(sym)));
}

/// An unselected object's connection point at the snapped press `w`, within the pick
/// tolerance of the raw press (xschem's intuitive wire start).
fn connAt(e: *const Editor, scene: *const Scene, at: [2]f32, w: Pt) ?Pt {
    const raw = worldAt(e, at);
    const tol = tool_mod.HIT_PX / e.camera().scale;
    assert(tol > 0);
    for (scene.conns) |c| {
        assert(c.obj < scene.keys.len);
        if (c.p[0] != w[0] or c.p[1] != w[1]) continue;
        if (@abs(@as(f64, @floatFromInt(c.p[0])) - raw[0]) > tol) continue;
        if (@abs(@as(f64, @floatFromInt(c.p[1])) - raw[1]) > tol) continue;
        if (!contains(e.selected(), scene.keys[c.obj])) return c.p;
    }
    return null;
}

const Pointer = struct { phase: ed.Phase, button: ed.PointerButton, at: [2]f32 };

/// The pointer event a plugin tool takes: left presses and releases and every move.
fn pluginPointer(ev: InputEvent) ?Pointer {
    return switch (ev) {
        .move => |at| .{ .phase = .move, .button = .none, .at = at },
        .down => |d| if (d.button != .left) null else .{
            .phase = .down,
            .button = .left,
            .at = d.at,
        },
        .up => |u| if (u.button == .left) .{ .phase = .up, .button = .left, .at = u.at } else null,
        .wheel => null,
    };
}

fn worldAt(e: *const Editor, at: [2]f32) [2]f64 {
    return e.camera().toWorld(e.canvas, @floatCast(at[0]), @floatCast(at[1]));
}

fn worldSnapped(e: *const Editor, at: [2]f32) Pt {
    const w = worldAt(e, at);
    return .{ selection.snap(w[0], e.opts.snap), selection.snap(w[1], e.opts.snap) };
}

fn contains(keys: []const ObjKey, k: ObjKey) bool {
    for (keys) |x| if (x == k) return true;
    return false;
}

fn removeKey(list: *std.ArrayList(ObjKey), k: ObjKey) void {
    var i: usize = 0;
    while (i < list.items.len) {
        if (list.items[i] == k) _ = list.orderedRemove(i) else i += 1;
    }
    assert(!contains(list.items, k));
}
