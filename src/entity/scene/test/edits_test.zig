//! Golden: each edit and wiring op list applied gives the document, over the scene fixtures
//! (tests/fixtures/scene/edits.txt, PROVENANCE). The cases mirror the oracle's one for one.
// tidy: allow-file(missing-assertion) a golden driver: the expectations are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) built once per case
// tidy: allow-file(print-in-loop) a failing golden prints its first difference once
// tidy: allow-file(function-too-long) the case table mirrors the oracle's match

const std = @import("std");
const doc = @import("../../doc/doc.zig");
const format = @import("../../format/format.zig");
const selection = @import("../../selection/selection.zig");
const scene = @import("../scene.zig");
const Xform = scene.xrecord.Xform;
const fixture = @import("fixture.zig");

const edit = scene.edit;
const wiring = scene.wiring;
const xrecord = scene.xrecord;
const ObjKey = selection.ObjKey;
const Op = doc.Op;
const Pt = [2]i32;
const Allocator = std.mem.Allocator;
const gpa = std.testing.allocator;

const DOCS = [_][2][]const u8{
    .{ "inv", "top.shcomp" },   .{ "inv", "inv.shcomp" },       .{ "ota5t", "ota.shcomp" },
    .{ "ota5t", "top.shcomp" }, .{ "ota5t", "tran.shbench" },   .{ "rc", "tb.shbench" },
    .{ "rc", "res.shprim" },    .{ "symbols", "sheet.shcomp" }, .{ "mix", "top.shcomp" },
};

const CASES = [_][]const u8{
    "delete_all",     "delete_half",          "rotate_half",       "flip_all",
    "vflip_half",     "rotate_in_place_half", "flip_in_place_all", "vflip_in_place_half",
    "move_all",       "duplicate_half",       "paste_all",         "toggle_ignore_all",
    "align_all",      "align_half",           "wires",             "place",
    "break_at_pins",  "break_mid",            "remove_through",    "join_trim",
    "stretch",        "kiss",                 "ends",              "connected_cross",
    "connected_stop",
};

const SNAP = 10_000;

fn allKeys(a: Allocator, d: *const doc.Document) ![]ObjKey {
    var k: std.ArrayList(ObjKey) = .empty;
    try k.appendSlice(a, try edit.schematicKeys(a, d));
    for (0..d.tableLen(.pins)) |r| try k.append(a, .init(.pins, @intCast(r)));
    for (0..d.tableLen(.graphics)) |r| try k.append(a, .init(.graphics, @intCast(r)));
    return k.items;
}

fn half(a: Allocator, k: []const ObjKey) ![]ObjKey {
    var out: std.ArrayList(ObjKey) = .empty;
    var i: usize = 0;
    while (i < k.len) : (i += 2) try out.append(a, k[i]);
    return out.items;
}

fn only(a: Allocator, k: []const ObjKey, t: doc.TableId) ![]ObjKey {
    var out: std.ArrayList(ObjKey) = .empty;
    for (k) |x| if (x.table() == t) try out.append(a, x);
    return out.items;
}

/// The `selection_pivot` with the pointer at the origin.
fn pivot(a: Allocator, d: *const doc.Document, sel: []const ObjKey) !Pt {
    const recs = try edit.selectedRecords(a, d, sel);
    var n: f64 = 0;
    for (recs) |r| n += @floatFromInt(@intFromBool(xrecord.anchor(&r.rec) != null));
    if (n == 0) return .{ 0, 0 };
    var c: [2]f64 = .{ 0, 0 };
    for (recs) |r| if (xrecord.anchor(&r.rec)) |p| {
        c[0] += @as(f64, @floatFromInt(p[0])) / n;
        c[1] += @as(f64, @floatFromInt(p[1])) / n;
    };
    return .{ xrecord.snap(c[0], SNAP), xrecord.snap(c[1], SNAP) };
}

fn rot(p: Pt) Xform {
    return about(.{ 0, -1, 1, 0 }, p);
}
fn flipX(p: Pt) Xform {
    return about(.{ -1, 0, 0, 1 }, p);
}
fn flipY(p: Pt) Xform {
    return about(.{ 1, 0, 0, -1 }, p);
}
fn about(m: [4]i8, c: Pt) Xform {
    const mc: [2]i64 = .{
        @as(i64, m[0]) * c[0] + @as(i64, m[1]) * c[1],
        @as(i64, m[2]) * c[0] + @as(i64, m[3]) * c[1],
    };
    return .{ .m = m, .t = .{ c[0] - mc[0], c[1] - mc[1] } };
}
fn shift(dx: i32, dy: i32) Xform {
    return .{ .m = .{ 1, 0, 0, 1 }, .t = .{ dx, dy } };
}

const Out = union(enum) { ops: []Op, keys: []ObjKey };

fn run(
    a: Allocator,
    p: *const doc.project.Project,
    h: doc.open.DocHandle,
    name: []const u8,
    rng: *format.IdRng,
) !Out {
    const d = p.doc(h).?;
    const all = try allKeys(a, d);
    const hf = try half(a, all);
    var ids: edit.Ids = .{ .rng = rng, .a = a };
    const insts = try only(a, all, .instances);
    const wires = try only(a, all, .wires);
    const eq = std.mem.eql;
    if (eq(u8, name, "delete_all")) return .{ .ops = try edit.delete(a, d, all) };
    if (eq(u8, name, "delete_half")) return .{ .ops = try edit.delete(a, d, hf) };
    if (eq(u8, name, "rotate_half")) return .{ .ops = try edit.transform(
        a,
        d,
        hf,
        rot(try pivot(a, d, hf)),
    ) };
    if (eq(u8, name, "flip_all")) return .{ .ops = try edit.transform(
        a,
        d,
        all,
        flipX(try pivot(a, d, all)),
    ) };
    if (eq(u8, name, "vflip_half")) return .{ .ops = try edit.transform(
        a,
        d,
        hf,
        flipY(try pivot(a, d, hf)),
    ) };
    if (eq(
        u8,
        name,
        "rotate_in_place_half",
    )) return .{ .ops = try edit.transformEach(a, d, hf, rot) };
    if (eq(
        u8,
        name,
        "flip_in_place_all",
    )) return .{ .ops = try edit.transformEach(a, d, all, flipX) };
    if (eq(
        u8,
        name,
        "vflip_in_place_half",
    )) return .{ .ops = try edit.transformEach(a, d, hf, flipY) };
    if (eq(u8, name, "move_all")) return .{ .ops = try edit.transform(
        a,
        d,
        all,
        shift(30_000, -20_000),
    ) };
    if (eq(u8, name, "duplicate_half")) return .{ .ops = (try edit.duplicate(
        a,
        d,
        hf,
        shift(20_000, 10_000),
        &ids,
    )).ops };
    if (eq(u8, name, "paste_all")) {
        const base = try pivot(a, d, all);
        var recs: std.ArrayList(doc.RecordBuf) = .empty;
        for (try edit.selectedRecords(a, d, all)) |s| {
            var r = s.rec;
            if (try xrecord.transform(a, &r, shift(-base[0], -base[1]))) try recs.append(a, r);
        }
        const at: Xform = .{ .m = .{ 0, -1, 1, 0 }, .t = .{ 50_000, 40_000 } };
        return .{ .ops = (try edit.insertCopies(a, d, recs.items, at, &ids)).ops };
    }
    if (eq(
        u8,
        name,
        "toggle_ignore_all",
    )) return .{ .ops = try scene.edit.toggleIgnore(a, d, all) };
    if (eq(u8, name, "align_all")) return .{ .ops = try wiring.alignGrid(a, d, &.{}, 50_000) };
    if (eq(u8, name, "align_half")) return .{ .ops = try wiring.alignGrid(a, d, hf, 30_000) };
    if (eq(u8, name, "wires")) {
        const pts = [_]Pt{
            .{ 0, 0 },
            .{ 0, 0 },
            .{ 40_000, 0 },
            .{ 40_000, 30_000 },
            .{ -10_000, 30_000 },
        };
        return .{ .ops = (try edit.wires(a, d, &pts, &ids)).ops };
    }
    if (eq(u8, name, "place")) {
        var v: std.ArrayList(Op) = .empty;
        const label = try edit.placed(a, .label, .{ 10_000, 20_000 }, .R90, "n9", edit.AUTO_ID);
        try v.append(a, .{ .insert = .{ .rec = label } });
        if (insts.len > 0) {
            const rec = (try edit.selectedRecords(a, d, insts[0..1]))[0].rec;
            var taken: std.StringHashMapUnmanaged(void) = .empty;
            const nm = try edit.uniqueName(a, d, "M", &taken);
            const id = try ids.draw(d);
            const inst = try edit.instance(
                a,
                rec.fields[1],
                .{ 70_000, -30_000 },
                .MR270,
                nm,
                id.text,
            );
            try v.append(a, .{ .insert = .{ .rec = inst } });
        }
        return .{ .ops = v.items };
    }
    if (eq(u8, name, "break_at_pins")) {
        var pts: std.ArrayList(Pt) = .empty;
        for (insts) |k| if (edit.locOf(d, k)) |l| try pts.appendSlice(
            a,
            try wiring.instPins(a, p, h, d, l.row),
        );
        return .{ .ops = try scene.cut.breakAt(a, d, pts.items, &ids) };
    }
    if (eq(u8, name, "break_mid")) {
        const w = d.wires.slice();
        const pts = try a.alloc(Pt, w.len);
        for (pts, 0..) |*q, r| {
            const e0 = wiring.end(w, r, 0);
            const e1 = wiring.end(w, r, 1);
            q.* = .{ @divTrunc(e0[0] + e1[0], 2), @divTrunc(e0[1] + e1[1], 2) };
        }
        return .{ .ops = try scene.cut.breakAt(a, d, pts, &ids) };
    }
    if (eq(
        u8,
        name,
        "remove_through",
    )) return .{ .ops = try scene.cut.removeThrough(a, p, h, insts, &ids) };
    if (eq(u8, name, "join_trim")) return .{ .ops = try scene.join.joinTrim(a, p, h, &ids) };
    if (eq(u8, name, "stretch") or eq(u8, name, "kiss") or eq(u8, name, "ends")) {
        const is_ends = eq(u8, name, "ends");
        var ends: std.ArrayList(selection.End) = .empty;
        if (is_ends) {
            const w = d.wires.slice();
            var r: usize = 0;
            while (r < w.len) : (r += 2) try ends.append(a, .{
                .obj = .init(.wires, @backingInt(w.items(.id)[r])),
                .at = wiring.end(w, r, 1),
            });
        }
        const m: scene.stretch.Moved = .{
            .sel = if (is_ends) &.{} else try half(a, insts),
            .ends = ends.items,
            .follow = !is_ends,
            .kiss = eq(u8, name, "kiss"),
            .manhattan = 1,
        };
        return .{ .ops = (try scene.stretch.stretch(
            a,
            p,
            h,
            m,
            shift(10_000, 20_000),
            &ids,
        )).ops };
    }
    const j: wiring.Junctions = if (eq(u8, name, "connected_cross")) .cross else .stop;
    const seed: []const ObjKey = if (wires.len > 0) wires[0..1] else if (insts.len > 0)
        insts[0..1]
    else
        &.{};
    return .{ .keys = try wiring.connected(a, p, h, seed, j) };
}

/// The `{:?}` of a table: `doc_blocks` → `DocBlocks`.
fn tableName(w: *std.Io.Writer, t: doc.TableId) !void {
    var up = true;
    for (@tagName(t)) |c| {
        if (c == '_') {
            up = true;
            continue;
        }
        try w.writeByte(if (up) std.ascii.toUpper(c) else c);
        up = false;
    }
}

test "each edit and wiring op list gives the recorded document" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const want = try fixture.read(arena.allocator(), "tests/fixtures/scene/edits.txt");
    var got: std.Io.Writer.Allocating = .init(gpa);
    defer got.deinit();
    const w = &got.writer;
    for (DOCS) |dd| {
        const fx = for (&fixture.FIXTURES) |*f| {
            if (std.mem.eql(u8, f.name, dd[0])) break f;
        } else unreachable;
        for (CASES) |name| {
            var l = try fixture.load(gpa, fx);
            defer l.deinit(gpa);
            const h = try l.open(gpa, fx, "", dd[1]);
            var scratch: std.heap.ArenaAllocator = .init(gpa);
            defer scratch.deinit();
            const a = scratch.allocator();
            var rng: format.IdRng = .init(7);
            try w.print("case {s} :{s} {s}\n", .{ dd[0], dd[1], name });
            switch (try run(a, &l.p, h, name, &rng)) {
                .keys => |keys| for (keys) |k| {
                    try w.writeAll("key ");
                    try tableName(w, k.table());
                    try w.print(" {d}\n", .{k.key()});
                },
                .ops => |ops| {
                    var outs: std.ArrayList(doc.requests.Outcome) = .empty;
                    defer outs.deinit(gpa);
                    try doc.requests.applyEdits(&l.p, gpa, a, &.{.{ .doc = h, .edit = .{
                        .tx = .{ .label = name, .ops = ops },
                    } }}, &outs);
                    const ok = outs.items[0] == .committed;
                    try w.print("ops {d} {s}\n", .{ ops.len, if (ok) "committed" else "rejected" });
                    const text = try l.p.doc(h).?.canonical(gpa);
                    defer gpa.free(text);
                    try w.writeAll(text);
                },
            }
            try w.writeAll("end\n");
        }
    }
    // `SCHEMIFY_BLESS=1`: the documents as they come out now become the golden.
    if (std.testing.environ.getPosix("SCHEMIFY_BLESS") != null) {
        return std.Io.Dir.cwd().writeFile(std.testing.io, .{
            .sub_path = "tests/fixtures/scene/edits.txt",
            .data = got.written(),
        });
    }
    try @import("golden_test.zig").expectSame(want, got.written());
}

test "joinTrim joins collinear wires through coincident labels without cutting there" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try doc.project.Project.init(gpa, null, null, 7, &diags);
    defer p.deinit(gpa);
    const o = try p.open(gpa, "", "cell.shcomp",
        \\schemify 1 shcomp
        \\
        \\impl sch schematic
        \\
        \\wire n6aaaa 0 0 10 0
        \\wire n6bbbb 10 0 20 0
        \\label n6cccc 10 0 R0 x
        \\label n6dddd 10 0 R0 y
        \\
    , null, &diags);
    gpa.free(o.diags);
    var rng: format.IdRng = .init(7);
    var ids: edit.Ids = .{ .rng = &rng, .a = a };
    const ops = try scene.join.joinTrim(a, &p, o.handle, &ids);
    var deletes: usize = 0;
    var inserts: usize = 0;
    for (ops) |op| switch (op) {
        .delete => deletes += 1,
        .insert => inserts += 1,
        else => return error.UnexpectedOp,
    };
    try std.testing.expectEqual(2, deletes);
    try std.testing.expectEqual(1, inserts);
}

const TAPPED =
    \\schemify 1 shcomp
    \\
    \\impl sch schematic
    \\
    \\wire n6aaaa 0 0 0 40
    \\wire n6bbbb 0 20 50 20
    \\wire n6cccc -50 60 50 60
    \\label n6dddd 0 0 R0 x
    \\label n6eeee 0 60 R0 y
    \\
;

/// The wires of `TAPPED` after its labels moved by `by` through a stretch in `mode`.
fn stretched(a: std.mem.Allocator, by: Pt, mode: u8) ![]const [4]i32 {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try doc.project.Project.init(gpa, null, null, 7, &diags);
    defer p.deinit(gpa);
    const o = try p.open(gpa, "", "cell.shcomp", TAPPED, null, &diags);
    gpa.free(o.diags);
    var rng: format.IdRng = .init(7);
    var ids: edit.Ids = .{ .rng = &rng, .a = a };
    var sel: std.ArrayList(ObjKey) = .empty;
    const labels = p.doc(o.handle).?.labels.items(.id);
    for (labels) |id| try sel.append(a, .init(.labels, @backingInt(id)));
    const m: scene.stretch.Moved = .{ .sel = sel.items, .follow = true, .manhattan = mode };
    const x = shift(by[0] * scene.UNIT, by[1] * scene.UNIT);
    const out = try scene.stretch.stretch(a, &p, o.handle, m, x, &ids);
    var wires: std.ArrayList([4]i32) = .empty;
    for (out.ops) |op| {
        const rec = switch (op) {
            .put => |y| y.rec,
            .insert => |y| y.rec,
            else => return error.UnexpectedOp,
        };
        if (rec.kind != .wire) continue;
        const q, const r = .{ wiring.recPt(&rec, 1), wiring.recPt(&rec, 3) };
        const u = scene.UNIT;
        try wires.append(a, .{
            @divExact(q[0], u), @divExact(q[1], u), @divExact(r[0], u), @divExact(r[1], u),
        });
    }
    return wires.items;
}

test "a stretched wire stays with what it is tapped at, and a point in a wire's middle is wired" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const right = scene.stretch.RIGHT_ANGLED;
    const cases = [_]struct { Pt, u8, []const [4]i32 }{
        // Aside: the tapped part stays, a leg runs on from the tap, and `y` is wired to its place.
        .{ .{ 30, 0 }, 0, &.{ .{ 0, 40, 0, 20 }, .{ 0, 20, 30, 0 }, .{ 0, 60, 30, 60 } } },
        // The same with right angles: along the wire first.
        .{ .{ 30, 0 }, right, &.{ .{ 0, 40, 0, 0 }, .{ 0, 0, 30, 0 }, .{ 0, 60, 30, 60 } } },
        // Along the wire: it only grows.
        .{ .{ 0, -10 }, 0, &.{ .{ 0, 40, 0, -10 }, .{ 0, 60, 0, 50 } } },
    };
    for (cases) |c| {
        const got = try stretched(a, c[0], c[1]);
        try std.testing.expectEqualSlices([4]i32, c[2], got);
    }
}
