//! The operating point written on the schematic (`waves.op_annotate`): beside each MOS device of
//! the shown cell its current, its gm/Id and, out of saturation, its region; beside each source its
//! current and beside each net label the node's voltage, at any level below the bench (a cell's
//! first place in it). From the job `props_op` holds, so it goes and comes with the run and the job
//! picked in the Results pane. A value stands clear of the texts of the drawing.
//!
//! The texts are rows of the scene no object owns, written after a whole build
//! (`canvas_ops.refresh`). Allocation failure is the only error; a run without an operating point
//! writes nothing.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const canvas = @import("../../entity/canvas/canvas.zig");
const scene = @import("../../entity/scene/scene.zig");
const router = @import("../../router/dialog.zig");
const ed = @import("editor.zig");
const eval_text = @import("eval_text.zig");
const props_op = @import("props_op.zig");
const Editor = ed.Editor;
const Key = router.form.OpKey;
const op_point = @import("../run/run.zig").op_point;

const UNIT = scene.UNIT;
/// Text height, and the step from one line to the next.
const TEXT = 7 * UNIT;
const STEP = 9 * UNIT;
/// Where a MOS symbol leaves room over its gate, from its origin: up, and past the channel.
const OVER = 30 * UNIT;
const PAST = 12 * UNIT;

/// The job to write; not done: none.
pub fn wanted(e: *const Editor) Key {
    const none: Key = .{};
    const level = e.active() orelse return none;
    const reviewed = e.visual.key != null and !e.visual.quiet();
    if (!e.flags.op_on or level[1] != .schematic or reviewed) return none;
    const key = props_op.keyOf(e);
    return if (key.done) key else none;
}

/// Writes the operating point into the scene, just built whole for the active document.
pub fn draw(e: *Editor) Allocator.Error!void {
    const h, _ = e.active() orelse return;
    const d = e.project.doc(h) orelse return;
    const job = try props_op.jobOf(e) orelse return;
    const a = e.frame.allocator();
    const at = try props_op.places(e, a);
    if (at.len == 0) return;
    var b: scene.build_mod.Build = .{ .sc = &e.scene, .gpa = e.gpa };
    var w: Writer = .{ .b = &b, .a = a, .taken = try written(a, &e.scene.prims) };
    const rows = d.instances.slice();
    for (rows.items(.name), rows.items(.x), rows.items(.y), rows.items(.orient)) |name, x, y, o| {
        const n = d.strings.get(name);
        if (n.len == 0) continue;
        const row = props_op.rowAt(job, at[0], n) orelse {
            const i = currentOf(job, at[0], n) orelse continue;
            const s = try eval_text.shown(a, .{ .num = i }, "A");
            try w.beside(.{ x, y }, SOURCE, s);
            continue;
        };
        // Over the gate, which a mirrored device has at its right.
        const right = scene.geometry.place(o, .{ 0, 0 }, .{ -1, 0 })[0] > 0;
        for (try said(a, &row.p), 0..) |line, i| {
            const down = y -| OVER +| @as(i32, @intCast(i)) * STEP;
            try w.text(.{ if (right) x -| PAST else x +| PAST -| wide(line), down }, line);
        }
    }
    const labels = d.labels.slice();
    for (labels.items(.x), labels.items(.y), labels.items(.text)) |x, y, net| {
        const name = d.strings.get(net);
        // Below the bench the raw file has another name for it.
        const net_name = if (at[0].len == 0) name else try props_op.netOf(e, a, name);
        const v = nodeOf(job, net_name orelse continue) orelse continue;
        try w.beside(.{ x, y }, LABEL, try eval_text.shown(a, .{ .num = v }, "V"));
    }
}

/// How far a value stands from the point it is of: across, below and above it (over a label's own
/// name).
const Gap = struct { x: i32, down: i32, up: i32 };
const LABEL: Gap = .{ .x = 3 * UNIT, .down = 2 * UNIT, .up = 14 * UNIT };
const SOURCE: Gap = .{ .x = 13 * UNIT, .down = 4 * UNIT, .up = 4 * UNIT };

/// Writes texts where none is yet.
const Writer = struct {
    b: *scene.build_mod.Build,
    a: Allocator,
    /// The boxes of the texts there are.
    taken: std.ArrayList([4]i32),

    fn text(w: *Writer, at: [2]i32, s: []const u8) Allocator.Error!void {
        assert(s.len > 0);
        const x, const y = at;
        const row: canvas.Text = .{ .x = x, .y = y, .size = TEXT, .layer = canvas.layer.ANNOT };
        try w.b.sc.prims.text(w.b.gpa, row, s);
        try w.b.owned(.texts, scene.NONE);
        try w.taken.append(w.a, .{ at[0], at[1], at[0] +| wide(s), at[1] +| TEXT });
    }

    /// `s` at the first free place around `p`: under it, right then left, then over it; the first
    /// one when none is.
    fn beside(w: *Writer, p: [2]i32, gap: Gap, s: []const u8) Allocator.Error!void {
        const right = p[0] +| gap.x;
        const left = p[0] -| gap.x -| wide(s);
        const under = p[1] +| gap.down;
        const over = p[1] -| gap.up -| TEXT;
        const level = p[1] -| gap.down -| TEXT; // over the point, not over its name
        const places = [_][2]i32{
            .{ right, under }, .{ left, under }, .{ left, level }, .{ right, over },
        };
        for (places) |at| if (w.free(at, s)) return w.text(at, s);
        return w.text(places[0], s);
    }

    fn free(w: *const Writer, at: [2]i32, s: []const u8) bool {
        const box = [4]i32{ at[0], at[1], at[0] +| wide(s), at[1] +| TEXT };
        for (w.taken.items) |t| {
            if (t[0] < box[2] and box[0] < t[2] and t[1] < box[3] and box[1] < t[3]) return false;
        }
        return true;
    }
};

/// The width of `s` in a value's size, about: a character is 0.6 em.
fn wide(s: []const u8) i32 {
    return @as(i32, @intCast(s.len)) * @divTrunc(TEXT * 6, 10);
}

/// Texts of a drawing past which none is looked at: a value may then lie on another.
// ponytail: every value against every text; a grid of them when a drawing this full is one level.
const TEXTS_MAX = 4096;

/// The boxes of the texts of `p`, in `a`.
fn written(a: Allocator, p: *const canvas.CanvasPrims) Allocator.Error!std.ArrayList([4]i32) {
    const l = p.texts.labels.slice();
    if (l.len > TEXTS_MAX) return .empty;
    var out: std.ArrayList([4]i32) = try .initCapacity(a, l.len);
    var from: u32 = 0;
    for (l.items(.x), l.items(.y), l.items(.size), l.items(.end), 0..) |x, y, em, end, i| {
        const w = @divTrunc(@as(i32, @intCast(end - from)) *| em *| 6, 10);
        from = end;
        const r = l.items(.rot)[i];
        out.appendAssumeCapacity(if (r % 2 == 0) // a turned one runs along y, from its anchor
            .{ x, y, x +| w, y +| em }
        else
            .{ x -| em, y -| w, x +| em, y +| w });
    }
    return out;
}

/// `16uA`, `gm/Id 5`, and the region when it is not saturation.
fn said(a: Allocator, p: *const op_point.Point) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (p.get(.id)) |id| try out.append(a, try eval_text.shown(a, .{ .num = id }, "A"));
    if (p.gmId()) |x| {
        const n = try eval_text.shown(a, .{ .num = x }, "");
        try out.append(a, try std.mem.concat(a, u8, &.{ "gm/Id ", n }));
    }
    if (p.region()) |r| if (r != .sat) try out.append(a, @tagName(r));
    return out.items;
}

/// The voltage of net `name` (`out`, `v(out)` in the raw file); ground has none.
fn nodeOf(job: *const op_point.Job, name: []const u8) ?f64 {
    for (job.nodes) |n| {
        const call = std.ascii.startsWithIgnoreCase(n.name, "v(");
        const node = if (call) std.mem.trimEnd(u8, n.name[2..], ")") else n.name;
        if (std.ascii.eqlIgnoreCase(node, name)) return n.v;
    }
    return null;
}

/// The current of source `name` of the cell at `place`: `i(vdd)`, below the bench
/// `i(v.x1.vdd)`.
fn currentOf(job: *const op_point.Job, place: []const u8, name: []const u8) ?f64 {
    assert(name.len > 0);
    for (job.nodes) |n| {
        if (!std.ascii.startsWithIgnoreCase(n.name, "i(") or n.name.len < 4) continue;
        const dev = n.name[2 .. n.name.len - 1];
        if (place.len == 0) {
            if (std.ascii.eqlIgnoreCase(dev, name)) return n.v;
            continue;
        }
        if (dev.len != place.len + name.len + 3) continue;
        const same = for (dev[2..][0..place.len], place) |x, y| {
            const c = if (y == '/') '.' else std.ascii.toLower(y);
            if (std.ascii.toLower(x) != c) break false;
        } else true;
        if (same and std.ascii.eqlIgnoreCase(dev[place.len + 3 ..], name)) return n.v;
    }
    return null;
}

test "a device out of saturation says its region, one in it does not" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const P = op_point.P;
    var v: op_point.Values = @splat(null);
    v[@backingInt(P.id)] = 16e-6;
    v[@backingInt(P.gm)] = 80e-6;
    v[@backingInt(P.vds)] = 1.8;
    v[@backingInt(P.vdsat)] = 0.4;
    const sat = try said(arena.allocator(), &.of(v));
    try std.testing.expectEqual(@as(usize, 2), sat.len);
    try std.testing.expectEqualStrings("16uA", sat[0]);
    try std.testing.expectEqualStrings("gm/Id 5", sat[1]);
    v[@backingInt(P.vds)] = 0.1;
    const low = try said(arena.allocator(), &.of(v));
    try std.testing.expectEqualStrings("triode", low[2]);
}

test "a value stands where no text is; a source's current is found below the bench too" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var sc: scene.Scene = .{};
    defer sc.deinit(t.allocator);
    var b: scene.build_mod.Build = .{ .sc = &sc, .gpa = t.allocator };
    var w: Writer = .{ .b = &b, .a = arena.allocator(), .taken = .empty };
    try w.beside(.{ 0, 0 }, LABEL, "700mV");
    try w.beside(.{ 0, 0 }, LABEL, "700mV"); // the first place is taken now
    const x = sc.prims.texts.labels.items(.x);
    try t.expect(x[0] > 0 and x[1] < 0);
    const nodes = [_]op_point.Node{
        .{ .name = "v(out)", .v = 0.5 },
        .{ .name = "i(vdd)", .v = -1e-3 },
        .{ .name = "i(v.x1.x2.vb)", .v = 2e-6 },
    };
    const job: op_point.Job = .{ .job = 0, .nodes = &nodes };
    try t.expectEqual(-1e-3, currentOf(&job, "", "VDD").?);
    try t.expectEqual(2e-6, currentOf(&job, "X1/X2", "VB").?);
    try t.expectEqual(null, currentOf(&job, "X1", "VB"));
    try t.expectEqual(0.5, nodeOf(&job, "OUT").?);
}
