//! The operating point written on the schematic (`waves.op_annotate`): beside each MOS device of
//! the shown cell its current, its gm/Id and, out of saturation, its region; beside each net label
//! of the run's own bench the node's voltage. From the job `props_op` holds, so it goes and comes
//! with the run and the job picked in the Results pane.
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
    if (!e.flags.op_on or level[1] != .schematic or e.visual.key != null) return none;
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
    const rows = d.instances.slice();
    for (rows.items(.name), rows.items(.x), rows.items(.y), rows.items(.orient)) |name, x, y, o| {
        const n = d.strings.get(name);
        if (n.len == 0) continue;
        const row = props_op.rowAt(job, at[0], n) orelse continue;
        // Over the gate, which a mirrored device has at its right.
        const right = scene.geometry.place(o, .{ 0, 0 }, .{ -1, 0 })[0] > 0;
        for (try said(a, &row.p), 0..) |line, i| {
            const w = @as(i32, @intCast(line.len)) * @divTrunc(TEXT * 6, 10);
            const down = y -| OVER +| @as(i32, @intCast(i)) * STEP;
            try text(&b, .{ if (right) x -| PAST else x +| PAST -| w, down }, line);
        }
    }
    if (at[0].len > 0) return; // a net below the bench has another name in the raw file
    const labels = d.labels.slice();
    for (labels.items(.x), labels.items(.y), labels.items(.text)) |x, y, net| {
        const v = nodeOf(job, d.strings.get(net)) orelse continue;
        try text(&b, .{ x +| 3 * UNIT, y +| 2 * UNIT }, try eval_text.shown(a, .{ .num = v }, "V"));
    }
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

/// The voltage of net `name` of the bench (`out`, `v(out)` in the raw file); ground has none.
fn nodeOf(job: *const op_point.Job, name: []const u8) ?f64 {
    for (job.nodes) |n| {
        const call = std.ascii.startsWithIgnoreCase(n.name, "v(");
        const node = if (call) std.mem.trimEnd(u8, n.name[2..], ")") else n.name;
        if (std.ascii.eqlIgnoreCase(node, name)) return n.v;
    }
    return null;
}

fn text(b: *scene.build_mod.Build, at: [2]i32, s: []const u8) Allocator.Error!void {
    assert(s.len > 0);
    const row: canvas.Text = .{ .x = at[0], .y = at[1], .size = TEXT, .layer = canvas.layer.ANNOT };
    try b.sc.prims.text(b.gpa, row, s);
    try b.owned(.texts, scene.NONE);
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
