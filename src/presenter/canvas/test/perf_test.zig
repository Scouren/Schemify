//! Budgets at 10^5 objects. Runs in ReleaseFast only
//! (`zig build test -- presenter.canvas. -Doptimize=ReleaseFast`) and prints its timings: open
//! (parse, elab, symbols, scene build, whole pack) ≤ 200 ms; an edit frame (apply, elab recompute,
//! scene update, pack) < 1 ms; an idle frame writes nothing.
// tidy: allow-file(missing-assertion) a benchmark: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) the fixture text, built once
// tidy: allow-file(print-in-loop) the timings are the output
// tidy: allow-file(function-too-long) one measured session, step by step

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const canvas = @import("../../../entity/canvas/canvas.zig");
const doc = @import("../../../entity/doc/doc.zig");
const elab = @import("../../../entity/elab/elab.zig");
const format = @import("../../../entity/format/format.zig");
const scene = @import("../../../entity/scene/scene.zig");
const presenter = @import("../canvas.zig");

const gpa = std.heap.smp_allocator;
const N = 100_000;

fn id(n: u64) [6]u8 {
    const A = "0123456789abcdefghjkmnpqrstvwxyz";
    const v = (n *% 0x9e37_79b1) & ((1 << 30) - 1);
    var out: [6]u8 = undefined;
    for (0..6) |i| out[i] = A[@intCast((v >> @intCast(5 * (5 - i))) & 31)];
    return out;
}

/// The perf schematic of `n` objects.
fn schematic(a: std.mem.Allocator, n: u32) ![]const u8 {
    const tiles = n / 10;
    const root = @ceil(@sqrt(@as(f64, @floatFromInt(tiles))));
    const side: u32 = @max(1, @as(u32, @intFromFloat(root)));
    var t: std.ArrayList(u8) = .empty;
    try t.appendSlice(a, "schemify 1 shcomp\n\nimpl sch schematic\n\n");
    for (0..tiles) |i| {
        const x = (i % side) * 200;
        const y = (i / side) * 200;
        try t.print(a, "inst {s} dev:nmos\n  at {d} {d} R0\n  name M{d}\n", .{
            id(1 + i),
            x,
            y,
            i,
        });
    }
    for (0..tiles * 6) |i| {
        const x: i64 = @intCast(((i / 6) % side) * 200);
        const k: i64 = @intCast(i % 6);
        const y: i64 = @as(i64, @intCast((i / 6 / side) * 200)) - 30 - k * 10;
        try t.print(a, "wire {s} {d} {d} {d} {d}\n", .{ id(1_000_000 + i), x + 20, y, x + 120, y });
    }
    for (0..tiles * 2) |i| {
        const x: i64 = @intCast(((i / 2) % side) * 200);
        const k: i64 = @intCast(i % 2);
        const y: i64 = @as(i64, @intCast((i / 2 / side) * 200)) - 30 - k * 10;
        try t.print(a, "label {s} {d} {d} R0 n{d}\n", .{ id(2_000_000 + i), x + 120, y, i });
    }
    for (0..tiles) |i| {
        const x: i64 = @intCast((i % side) * 200);
        const y: i64 = @intCast((i / side) * 200);
        try t.print(a, "text {s} {d} {d} R0 t{d}\n", .{ id(3_000_000 + i), x - 60, y + 60, i });
    }
    return t.items;
}

fn ms(t0: std.Io.Timestamp) f64 {
    const ns = t0.durationTo(std.Io.Timestamp.now(testing.io, .awake)).toNanoseconds();
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

test "open 100k objects, edit frames, idle frames" {
    if (builtin.mode != .fast) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const top = try schematic(a, N);
    const nmos = try scene.fixture.read(a, "tests/fixtures/scene/inv/dev/nmos.shprim");
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    const manifest = "schemify 1 project\n\nlib dev path dev\n";
    var p = try doc.project.Project.init(gpa, manifest, null, 1, &diags);
    defer p.deinit(gpa);
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(gpa);
    _ = try p.indexLibrary(gpa, "dev", "dev", &.{.{ .path = "nmos.shprim", .bytes = nmos }}, &pd);
    _ = try p.indexLibrary(gpa, "", "", &.{.{ .path = "top.shcomp", .bytes = top }}, &pd);

    const t_open = std.Io.Timestamp.now(testing.io, .awake);
    const o = try p.open(gpa, "", "top.shcomp", top, null, &diags);
    gpa.free(o.diags);
    const h = o.handle;
    const parse_ms = ms(t_open);
    var t = std.Io.Timestamp.now(testing.io, .awake);
    var passes: elab.state.Passes = .{};
    const esrc: elab.state.Src = .{
        .project = &p,
        .h = h,
        .funcs = elab.no_funcs,
        .passes = &passes,
    };
    var st = (try elab.state.CellState.build(gpa, esrc)).?;
    defer st.deinit(gpa);
    const elab_ms = ms(t);
    t = std.Io.Timestamp.now(testing.io, .awake);
    var syms: scene.Symbols = .{};
    defer syms.deinit(gpa);
    try scene.fixture.refreshSymbols(gpa, &p, h, &syms);
    var sc: scene.Scene = .{};
    defer sc.deinit(gpa);
    var epoch: u32 = 0;
    try scene.build(&sc, gpa, .{ .project = &p, .h = h, .syms = &syms, .values = &st }, .schematic);
    var epochs: u64 = 0;
    sc.prims.stamp(&epochs);
    const scene_ms = ms(t);
    t = std.Io.Timestamp.now(testing.io, .awake);
    const pal = canvas.Palette.xschemDark();
    const view: canvas.camera.Rect = .{ .x0 = 0, .y0 = 0, .x1 = 1920, .y1 = 1080 };
    var cam = canvas.camera.Camera.default;
    cam.fit(view, sc.extent);
    var m: presenter.Model = .{};
    defer m.deinit(gpa);
    try presenter.present(&m, gpa, .{
        .prims = &sc.prims,
        .palette = &pal,
        .cam = cam,
        .view = view,
    });
    const pack_ms = ms(t);
    const open_ms = ms(t_open);
    const fmt = "\nD39 open {d} objects: {d:.1} ms (parse {d:.1}, elab {d:.1}, " ++
        "scene {d:.1}, pack {d:.1}); {d} instances\n";
    std.debug.print(fmt, .{
        sc.objs.len(),
        open_ms,
        parse_ms,
        elab_ms,
        scene_ms,
        pack_ms,
        m.scene.shapes.len,
    });
    try testing.expect(sc.objs.len() >= N);

    // Edit frames: move one wire end each, as a drag's release does.
    var worst: f64 = 0;
    var total: f64 = 0;
    var outcomes: std.ArrayList(doc.requests.Outcome) = .empty;
    defer outcomes.deinit(gpa);
    const edits = 50;
    var patched: u32 = 0;
    var phase = [4]f64{ 0, 0, 0, 0 };
    for (0..edits) |k| {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const s = scratch.allocator();
        // A local stretch of the wire's x1 (field 3) off its label, as a drag's drop: the
        // schematic's wire i sits in tile i/6 at x = (tile % side) * 200 (side 100 at 100k).
        const w = k * 977;
        const x1 = ((w / 6) % 100) * 200 + 125 + k % 7;
        const text = try std.fmt.allocPrint(
            s,
            "set_field wire {s} 3 {d}\n",
            .{ id(1_000_000 + w), x1 },
        );
        const dec = try doc.optext.opsFromText(s, text, .shcomp);
        const t_edit = std.Io.Timestamp.now(testing.io, .awake);
        outcomes.clearRetainingCapacity();
        try doc.requests.applyEdits(&p, gpa, s, &.{.{ .doc = h, .edit = .{
            .tx = .{ .label = "move", .ops = dec.ok },
        } }}, &outcomes);
        const ops = p.applied(h, outcomes.items[0]) orelse &.{};
        phase[0] += ms(t_edit);
        var tp = std.Io.Timestamp.now(testing.io, .awake);
        const done = try st.recompute(gpa, esrc, ops);
        phase[1] += ms(tp);
        patched += @intFromBool(done.nets == .patched);
        epoch += 1;
        tp = std.Io.Timestamp.now(testing.io, .awake);
        const ok = try scene.update(&sc, gpa, .{
            .project = &p,
            .h = h,
            .syms = &syms,
            .epoch = epoch,
            .values = &st,
        }, &.{});
        sc.prims.stamp(&epochs);
        phase[2] += ms(tp);
        tp = std.Io.Timestamp.now(testing.io, .awake);
        try presenter.present(&m, gpa, .{
            .prims = &sc.prims,
            .palette = &pal,
            .cam = cam,
            .view = view,
        });
        phase[3] += ms(tp);
        const e = ms(t_edit);
        try testing.expect(ok);
        worst = @max(worst, e);
        total += e;
    }
    std.debug.print("D39 edit frame at 100k: mean {d:.3} ms, worst {d:.3} ms over {d} edits " ++
        "({d} nets patched)\n", .{ total / edits, worst, edits, patched });
    // A local edit stays on elab's incremental path (a nets rebuild is ~60 ms at 100k).
    try testing.expectEqual(edits, patched);
    try testing.expect(total / edits < 1.0);
    std.debug.print("  mean apply {d:.3}, elab {d:.3}, scene {d:.3}, pack {d:.3} ms\n", .{
        phase[0] / edits,
        phase[1] / edits,
        phase[2] / edits,
        phase[3] / edits,
    });

    // Idle: nothing changed, nothing is written.
    m.scene.shapes.clearDirty();
    const rev = m.scene.shapes.revision;
    const t_idle = std.Io.Timestamp.now(testing.io, .awake);
    try presenter.present(&m, gpa, .{
        .prims = &sc.prims,
        .palette = &pal,
        .cam = cam,
        .view = view,
    });
    const idle_ms = ms(t_idle);
    std.debug.print("D39 idle frame: {d:.4} ms, instance writes {d}\n", .{
        idle_ms,
        m.scene.shapes.revision -% rev,
    });
    try testing.expectEqual(rev, m.scene.shapes.revision);

    // Zoom and pan frames (wheel notches in and out at the pointer, then drags): the camera alone
    // changes, so no instance is written and no range is dirty, each well under 1 ms.
    var cam_worst: f64 = 0;
    for (0..240) |k| {
        if (k < 120) {
            const f: f64 = if (k % 40 < 20) 1.2 else 1.0 / 1.2;
            cam.zoomAt(view, 700 + @as(f64, @floatFromInt(k)), 400, f);
        } else cam.pan(7, 3);
        const t_cam = std.Io.Timestamp.now(testing.io, .awake);
        try presenter.present(&m, gpa, .{
            .prims = &sc.prims,
            .palette = &pal,
            .cam = cam,
            .view = view,
        });
        cam_worst = @max(cam_worst, ms(t_cam));
        try testing.expectEqual(rev, m.scene.shapes.revision);
        try testing.expectEqual(@as(u32, 0), m.scene.shapes.dirty_len);
        try testing.expect(!m.scene.shapes.dirty_all);
    }
    std.debug.print("D39 zoom/pan frame: worst {d:.4} ms, instance writes 0\n", .{cam_worst});
    try testing.expect(cam_worst < 1.0);
}
