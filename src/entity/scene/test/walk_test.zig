//! After every edit of a seeded random walk through `applyEdits` (inserts, deletes, moves,
//! attribute and value changes, shapes, turned texts, undo, redo), the incrementally updated scene
//! draws exactly what a full build draws: per object the same primitives, geometry and connection
//! points, and the same junction dots, compared as sorted sets. The selection's rows and marks
//! equal a scan.
// tidy: allow-file(missing-assertion) oracle test: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) per-step canonical sets
// tidy: allow-file(function-too-long) ports of the walk, branch for branch
// tidy: allow-file(print-in-loop) a failing step prints its difference once

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const canvas = @import("../../canvas/canvas.zig");
const doc = @import("../../doc/doc.zig");
const elab = @import("../../elab/elab.zig");
const format = @import("../../format/format.zig");
const scene = @import("../scene.zig");

const gpa = testing.allocator;
const Allocator = std.mem.Allocator;
const Project = doc.project.Project;
const DocHandle = doc.open.DocHandle;
const CellState = elab.state.CellState;

const RES =
    \\schemify 1 shprim
    \\
    \\pin A inout 0 -30
    \\pin B inout 0 30
    \\
    \\param R 1k
    \\
    \\impl spice spice
    \\  format spice "R{name} {A} {B} {R}"
    \\
    \\line 0 -30 0 -15
    \\line 0 15 0 30
    \\rect -5 -15 5 15
    \\  width 2
    \\arc 0 0 8 0 90
    \\circle 10 0 2
    \\  dash 2
    \\poly -5 -15 5 -15 0 -20 -5 -15
    \\  closed true
    \\
    \\stext 8 -10 R0 {name}
    \\  size 0.2
    \\stext 8 2 R0 R={R}
    \\  size 0.15
    \\
;

const walk_ops = @import("walk_ops.zig");
const Rng = walk_ops.Rng;
const id = walk_ops.id;
const randomOps = walk_ops.randomOps;

/// Everything drawn, as sorted sets: per object rows, and the junction dots.
fn canonical(a: Allocator, sc: *const scene.Scene) !struct { []const []const u8, []const [2]i32 } {
    var rows: std.ArrayList([]const u8) = .empty;
    var dots: std.ArrayList([2]i32) = .empty;
    const p = &sc.prims;
    const keys = sc.objs.keys();
    const K = struct {
        keys: []const scene.ObjKey,
        fn of(k: @This(), o: u32) u64 {
            return if (o == scene.NONE) std.math.maxInt(u64) else @backingInt(k.keys[o]);
        }
    };
    const kk: K = .{ .keys = keys };
    inline for (.{ "lines", "rects" }, 0..) |f, k| {
        const t = @field(p, f).slice();
        for (0..t.len) |i| {
            if (t.items(.layer)[i] == canvas.LAYER_DEAD) continue;
            try rows.append(a, try std.fmt.allocPrint(a, "{d} {s} {d} {d} {d} {d} {d} {d}", .{
                kk.of(sc.owner[k].items[i]),
                f,
                t.items(.x0)[i],
                t.items(.y0)[i],
                t.items(.x1)[i],
                t.items(.y1)[i],
                t.items(.layer)[i],
                @backingInt(t.items(.style)[i]),
            }));
        }
    }
    const ar = p.arcs.slice();
    for (0..ar.len) |i| {
        if (ar.items(.layer)[i] == canvas.LAYER_DEAD) continue;
        const o = sc.owner[2].items[i];
        if (o == scene.NONE) {
            try dots.append(a, .{ ar.items(.cx)[i], ar.items(.cy)[i] });
            continue;
        }
        try rows.append(a, try std.fmt.allocPrint(a, "{d} arc {d} {d} {d} {d} {d} {d} {d}", .{
            kk.of(o),
            ar.items(.cx)[i],
            ar.items(.cy)[i],
            ar.items(.r)[i],
            ar.items(.start)[i],
            ar.items(.sweep)[i],
            ar.items(.layer)[i],
            @backingInt(ar.items(.style)[i]),
        }));
    }
    inline for (.{ "polylines", "polygons" }, .{ 3, 4 }) |f, k| {
        const t = &@field(p, f);
        const ch = t.chains.slice();
        for (0..ch.len) |i| {
            if (ch.items(.layer)[i] == canvas.LAYER_DEAD) continue;
            var s: std.ArrayList(u8) = .empty;
            try s.print(a, "{d} {s} {d} {d}", .{
                kk.of(sc.owner[k].items[i]),
                f,
                ch.items(.layer)[i],
                @backingInt(ch.items(.style)[i]),
            });
            const c = canvas.chain(ch.items(.end), i);
            for (c.start..c.end) |j| try s.print(a, " {d},{d}", .{
                t.points.items(.x)[j],
                t.points.items(.y)[j],
            });
            try rows.append(a, s.items);
        }
    }
    const tx = p.texts.labels.slice();
    for (0..tx.len) |i| {
        if (tx.items(.layer)[i] == canvas.LAYER_DEAD) continue;
        const c = canvas.chain(tx.items(.end), i);
        try rows.append(a, try std.fmt.allocPrint(a, "{d} text {d} {d} {d} {d} {d} {s}", .{
            kk.of(sc.owner[5].items[i]),
            tx.items(.x)[i],
            tx.items(.y)[i],
            tx.items(.size)[i],
            tx.items(.layer)[i],
            tx.items(.rot)[i],
            p.texts.text.items[c.start..c.end],
        }));
    }
    for (0..sc.objs.len()) |o| {
        const g = sc.objs.geoms()[o];
        try rows.append(a, try std.fmt.allocPrint(a, "{d} obj {d} {d} {d} {d} {}", .{
            @backingInt(keys[o]),
            g[0],
            g[1],
            g[2],
            g[3],
            sc.objs.rows.items(.seg)[o],
        }));
        try testing.expectEqual(@as(?u32, @intCast(o)), sc.find(keys[o]));
    }
    const cn = sc.conn.slice();
    for (0..cn.len) |i| {
        const o = cn.items(.owner)[i];
        if (o == scene.NONE) continue;
        try rows.append(a, try std.fmt.allocPrint(a, "{d} conn {d} {d}", .{
            kk.of(o),
            cn.items(.p)[i][0],
            cn.items(.p)[i][1],
        }));
    }
    // Negative space: a dead row belongs to no object.
    for (p.lines.items(.layer), sc.owner[0].items) |l, o| {
        try testing.expect(l != canvas.LAYER_DEAD or o == scene.NONE);
    }
    std.mem.sort([]const u8, rows.items, {}, strLess);
    std.mem.sort([2]i32, dots.items, {}, ptLess);
    return .{ rows.items, dots.items };
}

fn strLess(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

fn ptLess(_: void, x: [2]i32, y: [2]i32) bool {
    return x[0] < y[0] or (x[0] == y[0] and x[1] < y[1]);
}

/// The selection's rows and marks equal a scan of every primitive for a selected owner.
fn selectionRowsMatchScans(sc: *const scene.Scene, r: *Rng) !void {
    const n = sc.objs.len();
    var picks: std.ArrayList(u32) = .empty;
    defer picks.deinit(gpa);
    for (0..n) |o| if (r.below(4) == 0) try picks.append(gpa, @intCast(o));
    var sel: scene.Selected = .{};
    defer sel.deinit(gpa);
    try sel.set(gpa, n, picks.items);
    var rows: std.ArrayList(scene.select.PrimRow) = .empty;
    defer rows.deinit(gpa);
    try scene.selectedPrims(sc, gpa, &sel, &rows);
    var marks: canvas.Marks = .{};
    defer marks.deinit(gpa);
    try scene.marks(gpa, rows.items, 7, &marks);
    var want: canvas.Marks = .{};
    defer want.deinit(gpa);
    for (sc.owner, 0..) |owner, k| for (owner.items, 0..) |o, i| {
        if (sel.contains(o)) try want.push(gpa, @fromBackingInt(@intCast(k)), @intCast(i), 7);
    };
    try testing.expect(marks.eql(&want));
}

/// The oracle walk: `steps` random edits of a schematic of 40 random wires plus `base`
/// grid wires; returns how many revalued instances had their texts rewritten in place.
fn walk(seed: u64, steps: usize, base: usize) !usize {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var top: std.ArrayList(u8) = .empty;
    try top.appendSlice(a, "schemify 1 shcomp\n\nimpl sch schematic\n\n");
    var r: Rng = .{ .s = seed };
    var next: u64 = 0;
    for (0..40) |_| {
        next += 1;
        const x = r.at();
        const y = r.at();
        try top.print(a, "wire {s} {d} {d} {d} {d}\n", .{ id(next), x, y, x + 40, y });
    }
    const side: usize = @intFromFloat(@ceil(@sqrt(@as(f64, @floatFromInt(base)))));
    for (0..base) |k| {
        next += 1;
        const x: i64 = 400 + @as(i64, @intCast(k % side)) * 30;
        const y: i64 = @as(i64, @intCast(k / side)) * 30;
        const y2 = y + 20 * @as(i64, @intFromBool(k % 3 == 0));
        try top.print(a, "wire {s} {d} {d} {d} {d}\n", .{ id(next), x, y, x + 20, y2 });
    }
    try top.appendSlice(a, "\nvar rv 2\nvar rw rv*3\n");
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try Project.init(gpa, null, null, seed, &diags);
    defer p.deinit(gpa);
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(gpa);
    _ = try p.indexLibrary(gpa, "", "", &.{
        .{ .path = "res.shprim", .bytes = RES },
        .{ .path = "top.shcomp", .bytes = top.items },
    }, &pd);
    const o1 = try p.open(gpa, "", "res.shprim", RES, null, &diags);
    gpa.free(o1.diags);
    const o2 = try p.open(gpa, "", "top.shcomp", top.items, null, &diags);
    gpa.free(o2.diags);
    const h = o2.handle;
    var syms: scene.Symbols = .{};
    defer syms.deinit(gpa);
    const row = try p.resolve(h, "./res");
    try syms.refresh(gpa, row, o1.handle, 0, p.doc(o1.handle).?);
    var passes: elab.state.Passes = .{};
    const src: elab.state.Src = .{
        .project = &p,
        .h = h,
        .funcs = elab.no_funcs,
        .passes = &passes,
    };
    var st = (try CellState.build(gpa, src)).?;
    defer st.deinit(gpa);
    var inc: scene.Scene = .{};
    defer inc.deinit(gpa);
    try scene.build(&inc, gpa, .{
        .project = &p,
        .h = h,
        .syms = &syms,
        .values = &st,
    }, .schematic);
    var updated: usize = 0;
    var epoch: u32 = 0;
    var revalued: usize = 0;
    var in_place: usize = 0;
    var outcomes: std.ArrayList(doc.requests.Outcome) = .empty;
    defer outcomes.deinit(gpa);
    for (0..steps) |step| {
        _ = arena.reset(.retain_capacity);
        const text = try randomOps(a, &r, &p, h, &next);
        if (text.len == 0) continue;
        const undo = std.mem.eql(u8, text, "undo");
        const redo = std.mem.eql(u8, text, "redo");
        const edit: doc.requests.Edit = if (undo) .undo else if (redo) .redo else blk: {
            const dec = try doc.optext.opsFromText(a, text, .shcomp);
            if (dec == .err) {
                std.debug.print("{s}: {any}\n", .{ text, dec.err });
                return error.BadOps;
            }
            break :blk .{ .tx = .{ .label = "edit", .ops = dec.ok } };
        };
        outcomes.clearRetainingCapacity();
        try doc.requests.applyEdits(&p, gpa, a, &.{.{ .doc = h, .edit = edit }}, &outcomes);
        const ops = p.applied(h, outcomes.items[0]) orelse &.{};
        epoch += 1;
        const done = try st.recompute(gpa, src, ops);
        const ids = p.doc(h).?.instances.items(.id);
        var keys: std.ArrayList(scene.ObjKey) = .empty;
        for (st.revalued.items) |ri| try keys.append(a, .init(.instances, @backingInt(ids[ri])));
        revalued += keys.items.len;
        if (done.graph) {
            try scene.build(&inc, gpa, at(&p, h, &syms, epoch, &st), .schematic);
        } else {
            var before: std.ArrayList(?u32) = .empty;
            for (keys.items) |k| try before.append(a, inc.find(k));
            const ok = try scene.update(&inc, gpa, at(&p, h, &syms, epoch, &st), keys.items);
            updated += @intFromBool(ok);
            const last = inc.objs.len() -% 1;
            for (keys.items, before.items) |k, o| {
                const kept = o != null and o.? != last and std.meta.eql(inc.find(k), o);
                in_place += @intFromBool(ok and kept);
            }
        }
        var fresh = (try CellState.build(gpa, src)).?;
        defer fresh.deinit(gpa);
        var full: scene.Scene = .{};
        defer full.deinit(gpa);
        try scene.build(&full, gpa, at(&p, h, &syms, epoch, &fresh), .schematic);
        if (step % 25 == 0) try selectionRowsMatchScans(&inc, &r);
        const x = try canonical(a, &inc);
        const y = try canonical(a, &full);
        try expectSameSets(step, text, x, y);
        try testing.expectEqual(full.extent, inc.extent); // what is gone leaves no room behind
    }
    try testing.expect(updated * 2 > steps);
    try testing.expect(revalued > 0);
    if (base > 0) return in_place;
    const d = p.doc(h).?;
    try testing.expect(d.shapes.len > 0);
    var weighted = false;
    var dashed = false;
    for (inc.prims.lines.items(.style)) |s| {
        weighted = weighted or s.weight() > 1;
        dashed = dashed or s.dash() > 0;
    }
    for (inc.prims.rects.items(.style)) |s| weighted = weighted or s.weight() > 1;
    for (inc.prims.arcs.items(.style)) |s| dashed = dashed or s.dash() > 0;
    try testing.expect(weighted and dashed);
    var turned = false;
    for (inc.prims.texts.labels.items(.rot)) |rot| turned = turned or rot != 0;
    try testing.expect(turned);
    return in_place;
}

fn at(
    p: *const Project,
    h: DocHandle,
    syms: *const scene.Symbols,
    epoch: u32,
    st: *const CellState,
) scene.Src {
    return .{ .project = p, .h = h, .syms = syms, .epoch = epoch, .values = st };
}

fn expectSameSets(step: usize, text: []const u8, x: anytype, y: anytype) !void {
    const same_rows = x[0].len == y[0].len and for (x[0], y[0]) |l, m| {
        if (!std.mem.eql(u8, l, m)) break false;
    } else true;
    const same_dots = std.mem.eql([2]i32, x[1], y[1]);
    if (same_rows and same_dots) return;
    std.debug.print("step {d} ({s}): incremental differs\n", .{ step, text });
    for (x[0]) |l| if (!contains(y[0], l)) std.debug.print("  only incremental: {s}\n", .{l});
    for (y[0]) |l| if (!contains(x[0], l)) std.debug.print("  only full: {s}\n", .{l});
    std.debug.print("  dots {any} vs {any}\n", .{ x[1], y[1] });
    return error.IncrementalDiffers;
}

fn contains(set: []const []const u8, l: []const u8) bool {
    for (set) |m| if (std.mem.eql(u8, l, m)) return true;
    return false;
}

test "incremental scene equals full build" {
    var in_place: usize = 0;
    const seeds = if (builtin.mode == .debug) 2 else 6;
    for (1..seeds + 1) |seed| in_place += try walk(seed, 300, 0);
    try testing.expect(in_place > 0);
}
