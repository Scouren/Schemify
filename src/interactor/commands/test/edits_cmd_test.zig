//! Golden: each editor command over the selection gives the document, run through `dispatch` and
//! `apply` on the scene fixtures and compared with the op-level goldens the edit/wiring code gave
//! (tests/fixtures/scene/edits.txt). The cases whose ids depend on selection order (duplicate,
//! paste) are pinned op-level only.
// tidy: allow-file(missing-assertion) a golden driver: the expectations are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) built once per case
// tidy: allow-file(print-in-loop) a failing case prints its name once

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const scene = @import("../../../entity/scene/scene.zig");
const session_mod = @import("../../../entity/session/session.zig");
const ed = @import("../editor.zig");
const dispatch = @import("../dispatch.zig");
const apply = @import("../apply.zig");
const ObjKey = scene.ObjKey;
const gpa = t.allocator;

const DOCS = [_][2][]const u8{
    .{ "inv", "top.shcomp" },   .{ "inv", "inv.shcomp" },       .{ "ota5t", "ota.shcomp" },
    .{ "ota5t", "top.shcomp" }, .{ "ota5t", "tran.shbench" },   .{ "rc", "tb.shbench" },
    .{ "rc", "res.shprim" },    .{ "symbols", "sheet.shcomp" }, .{ "mix", "top.shcomp" },
};

const Sel = enum { all, half, none, insts, first };
const CASES = [_]struct { []const u8, []const u8, Sel, i32 }{
    .{ "delete_all", "edit.delete", .all, 10_000 },
    .{ "delete_half", "edit.delete", .half, 10_000 },
    .{ "rotate_half", "edit.rotate_selected_objects", .half, 10_000 },
    .{ "flip_all", "edit.horizontal_flip_selected_objects", .all, 10_000 },
    .{ "vflip_half", "edit.vertical_flip_selected_objects", .half, 10_000 },
    .{ "rotate_in_place_half", "edit.rotate_in_place_selected_objects", .half, 10_000 },
    .{ "flip_in_place_all", "edit.horizontal_flip_in_place_selected_object", .all, 10_000 },
    .{ "vflip_in_place_half", "edit.vertical_flip_in_place_selected_objects", .half, 10_000 },
    .{ "toggle_ignore_all", "properties.toggle_ignore_attribute_on_selected_inst", .all, 10_000 },
    .{ "align_all", "tools.align_to_grid", .none, 50_000 },
    .{ "align_half", "tools.align_to_grid", .half, 30_000 },
    .{ "break_at_pins", "tools.break_wires_at_selected_instance_pins", .insts, 10_000 },
    .{ "remove_through", "tools.remove_wires_running_through_selected_in", .insts, 10_000 },
    .{ "join_trim", "tools.join_trim_wires", .none, 10_000 },
    .{ "connected_cross", "tools.select_all_connected_wires_labels_pins", .first, 10_000 },
    .{ "connected_stop", "tools.select_conn_wires_stop_at_junctions", .first, 10_000 },
};

fn selection(a: std.mem.Allocator, d: *const doc.Document, s: Sel) ![]ObjKey {
    var all: std.ArrayList(ObjKey) = .empty;
    try all.appendSlice(a, try scene.edit.schematicKeys(a, d));
    for (0..d.tableLen(.pins)) |r| try all.append(a, .init(.pins, @intCast(r)));
    for (0..d.tableLen(.graphics)) |r| try all.append(a, .init(.graphics, @intCast(r)));
    var out: std.ArrayList(ObjKey) = .empty;
    switch (s) {
        .all => return all.items,
        .none => return &.{},
        .half => for (all.items, 0..) |k, i| if (i % 2 == 0) try out.append(a, k),
        .insts => for (all.items) |k| if (k.table() == .instances) try out.append(a, k),
        .first => {
            for (all.items) |k| if (k.table() == .wires) return a.dupe(ObjKey, &.{k});
            for (all.items) |k| if (k.table() == .instances) return a.dupe(ObjKey, &.{k});
        },
    }
    return out.items;
}

/// The golden section of `case <fx> :<path> <name>`, up to its `end`.
fn section(golden: []const u8, head: []const u8) ![]const u8 {
    const at = std.mem.indexOf(u8, golden, head) orelse return error.NoGoldenCase;
    const body = golden[at + head.len ..];
    const stop = std.mem.indexOf(u8, body, "end\n") orelse return error.NoGoldenCase;
    return body[0..stop];
}

fn tableName(w: *std.Io.Writer, tb: doc.TableId) !void {
    var up = true;
    for (@tagName(tb)) |c| {
        if (c == '_') {
            up = true;
            continue;
        }
        try w.writeByte(if (up) std.ascii.toUpper(c) else c);
        up = false;
    }
}

fn runCase(golden: []const u8, dd: [2][]const u8, c: anytype) !void {
    const fx = for (&scene.fixture.FIXTURES) |*f| {
        if (std.mem.eql(u8, f.name, dd[0])) break f;
    } else unreachable;
    var l = try scene.fixture.load(gpa, fx);
    defer l.arena.deinit();
    defer l.opened.deinit(gpa);
    const h = try l.open(gpa, fx, "", dd[1]);
    var s = try session_mod.Session.init(gpa, "/p", &.{"/p"});
    errdefer s.deinit(gpa);
    var e: ed.Editor = .init(gpa, l.p, s);
    defer e.deinit();
    try e.session.docs.add(gpa, h, "/p/x", "/p/.schemify/journal/x.journal");
    const view: session_mod.View = if (std.mem.endsWith(
        u8,
        dd[1],
        ".shprim",
    )) .symbol else .schematic;
    try e.session.tabs.openTab(gpa, &e.sel, h, view, false);
    e.canvas = .{ .x0 = 0, .y0 = 0, .x1 = 800, .y1 = 600 };
    e.setCamera(.{ .cx = 0, .cy = 0, .scale = 0.01 });
    e.g.pointer = .{ 400, 300 }; // world (0, 0), the oracle's pointer
    e.opts.snap = c[3];
    e.rng = .init(7);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try e.setSelection(try selection(a, e.project.doc(h).?, c[2]));
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    _ = try dispatch.dispatch(&e, &reqs, c[1], "", "", .user);
    const n = if (reqs.items.len > 0) reqs.items[0].edit.tx.ops.len else 0;
    _ = try apply.applyReqs(&e, &reqs);
    var got: std.Io.Writer.Allocating = .init(gpa);
    defer got.deinit();
    const w = &got.writer;
    if (std.mem.startsWith(u8, c[0], "connected")) {
        for (e.selected()) |k| {
            try w.writeAll("key ");
            try tableName(w, k.table());
            try w.print(" {d}\n", .{k.key()});
        }
    } else {
        const rejected = std.mem.startsWith(u8, e.status(), "edit rejected");
        try w.print("ops {d} {s}\n", .{ n, if (rejected) "rejected" else "committed" });
        const text = try e.project.doc(h).?.canonical(gpa);
        defer gpa.free(text);
        try w.writeAll(text);
    }
    const head = try std.fmt.allocPrint(a, "case {s} :{s} {s}\n", .{ dd[0], dd[1], c[0] });
    const want = try section(golden, head);
    if (!std.mem.eql(u8, want, got.written())) {
        std.debug.print("command {s} differs from main on {s}:{s}\n", .{ c[1], dd[0], dd[1] });
        return error.GoldenDiffers;
    }
}

test "each editor command gives the recorded result" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const golden = try scene.fixture.read(arena.allocator(), "tests/fixtures/scene/edits.txt");
    for (DOCS) |dd| for (CASES) |c| try runCase(golden, dd, c);
}
