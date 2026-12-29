//! A cell's symbol made from its port list: inputs on the left, outputs and inouts on the right,
//! each side top to bottom in port order, a box at least `width` wide and wide enough for the
//! names, a lead and a name a pin, the `{name}` text above; the pins are written in port order.
//! Every pin lies on the 10-unit grid wires are drawn on, whatever the width.
// tidy: allow-file(allocation-in-loop) records appended to one arena-backed list

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../../entity/doc/doc.zig");
const scene = @import("../../../entity/scene/scene.zig");
const lines = @import("lines.zig");
const Out = std.ArrayList(u8);
const RecordBuf = doc.RecordBuf;
const UNIT = scene.UNIT;
const Pt = scene.Pt;

/// The grid pins lie on, and the pin spacing.
const GRID = 10 * UNIT;
pub const PITCH = 20 * UNIT;
/// A pin name's `size`, its height, and the room between it and the box or the name across.
const NAME_SIZE = "0.2";
const NAME_H = 10 * UNIT;
const GAP = 2 * UNIT;
/// The box width of a symbol the agent's tools generate, units.
pub const WIDTH = 140;

/// Why a port list is refused, or null.
pub fn check(a: Allocator, ports: []const lines.Pair) Allocator.Error!?[]const u8 {
    if (ports.len == 0) return "a cell needs one port at least";
    for (ports, 0..) |p, k| {
        const dir_ok = eql(p[1], "in") or eql(p[1], "out") or eql(p[1], "inout");
        if (!dir_ok) return try std.fmt.allocPrint(a, "port {s}: dir is in, out or inout", .{p[0]});
        for (ports[0..k]) |q| if (eql(q[0], p[0])) {
            return try std.fmt.allocPrint(a, "port {s} is given twice", .{p[0]});
        };
    }
    return null;
}

/// `replace` as op text, the box `width` units wide.
pub fn ops(
    a: Allocator,
    d: *const doc.Document,
    ports: []const lines.Pair,
    width: i32,
    out: *Out,
) Allocator.Error!void {
    try doc.optext.opsToText(a, try replace(a, d, ports, width * UNIT), out);
}

/// The ops replacing `d`'s pins and symbol graphics by the symbol of `ports` (checked by
/// `check`). A pin that stays keeps its attributes.
pub fn replace(
    a: Allocator,
    d: *const doc.Document,
    ports: []const lines.Pair,
    width: i32,
) Allocator.Error![]doc.Op {
    var out: std.ArrayList(doc.Op) = .empty;
    const recs = try records(a, ports, width);
    for (0..d.tableLen(.pins)) |r| {
        const old = try d.record(a, .at(.pins, @intCast(r)));
        try out.append(a, .{ .delete = .{ .kind = .pin, .key = old.fields[0] } });
        for (recs[0..ports.len]) |*new| {
            if (eql(new.fields[0], old.fields[0])) new.attrs = old.attrs;
        }
    }
    // Row 0 each time: the rows of the graphics still to delete shift up.
    for (0..d.tableLen(.graphics)) |r| {
        const kind = (try d.record(a, .at(.graphics, @intCast(r)))).kind;
        try out.append(a, .{ .delete = .{ .kind = kind, .key = "0" } });
    }
    for (recs) |r| try out.append(a, .{ .insert = .{ .rec = r } });
    return out.items;
}

/// The symbol of `ports`: a pin record each, in their order, then the graphics.
pub fn records(a: Allocator, ports: []const lines.Pair, width: i32) Allocator.Error![]RecordBuf {
    assert(ports.len > 0);
    assert(width > 0);
    var n = [2]i32{ 0, 0 }; // left, right
    var widest = [2]i32{ 0, 0 };
    for (ports) |p| {
        const side = sideOf(p);
        n[side] += 1;
        widest[side] = @max(widest[side], scene.symbols.textSize(NAME_H, p[0])[0]);
    }
    const room = @divTrunc(widest[0] + widest[1] + 5 * GAP, 2);
    const half_w = onGrid(@max(@divTrunc(width, 2), room + PITCH, 2 * PITCH));
    const rows = @max(n[0], n[1]);
    const top = @divTrunc(-rows * PITCH - PITCH, 2);
    const bottom = top + (rows + 1) * PITCH;
    var out: std.ArrayList(RecordBuf) = try .initCapacity(a, 2 + 3 * ports.len);
    // Pins in port order, each at its side's next row.
    var k = [2]i32{ 0, 0 };
    for (ports) |p| {
        const at = pinAt(p, &k, top, half_w);
        out.appendAssumeCapacity(try record(a, .pin, p[0..2], &at, &.{}));
    }
    const half_box = half_w - PITCH;
    const box = try scene.edit.shape(a, .rect, .{ -half_box, top }, .{ half_box, bottom });
    out.appendAssumeCapacity(box);
    const name = try record(a, .stext, &.{}, &.{ 0, top - PITCH }, &.{ "R0", "{name}" });
    out.appendAssumeCapacity(try name.attr(a, "hcenter", &.{}));
    k = .{ 0, 0 };
    for (ports) |p| {
        const at = pinAt(p, &k, top, half_w);
        const left = sideOf(p) == 0;
        const edge: Pt = .{ if (left) -half_box else half_box, at[1] };
        out.appendAssumeCapacity(if (left)
            try scene.edit.shape(a, .line, at, edge)
        else
            try scene.edit.shape(a, .line, edge, at));
        const w = scene.symbols.textSize(NAME_H, p[0])[0];
        const x = if (left) edge[0] + GAP else edge[0] - GAP - w;
        const text = try record(a, .stext, &.{}, &.{ x, at[1] - NAME_H / 2 }, &.{ "R0", p[0] });
        out.appendAssumeCapacity(try text.attr(a, "size", &.{NAME_SIZE}));
    }
    return out.items;
}

/// Port `p`'s side of the box: 0 the left, for inputs, 1 the right.
fn sideOf(p: lines.Pair) usize {
    return @intFromBool(!eql(p[1], "in"));
}

/// Where the pin of `p` goes: the next row of its side, counted in `k`.
fn pinAt(p: lines.Pair, k: *[2]i32, top: i32, half_w: i32) Pt {
    const side = sideOf(p);
    k[side] += 1;
    return .{ if (side == 0) -half_w else half_w, top + k[side] * PITCH };
}

/// A record of `kind`: the words `before`, the coordinates `xy`, then the words `after`.
fn record(
    a: Allocator,
    kind: @FieldType(RecordBuf, "kind"),
    before: []const []const u8,
    xy: *const Pt,
    after: []const []const u8,
) Allocator.Error!RecordBuf {
    var r: RecordBuf = .init(kind);
    for (before) |f| r = try r.field(a, f);
    for (xy) |v| r = try r.field(a, try scene.xrecord.coord(a, v));
    for (after) |f| r = try r.field(a, f);
    return r;
}

fn onGrid(v: i32) i32 {
    return @divTrunc(v + GRID - 1, GRID) * GRID;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

test "a symbol from ports: inputs left, the rest right, in port order, applied" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cell =
        \\schemify 1 shcomp
        \\
        \\pin A in -40 0
        \\pin Y out 40 0
        \\
        \\impl sch schematic
        \\
        \\rect -20 -20 20 20
        \\line -40 0 -20 0
        \\
    ;
    var why: Out = .empty;
    var d = try doc.Document.fromText(t.allocator, cell, 1, &why);
    defer d.deinit(t.allocator);
    const ports = [_]lines.Pair{ .{ "A", "in" }, .{ "Y", "out" }, .{ "EN", "in" } };
    try t.expectEqual(@as(?[]const u8, null), try check(a, &ports));
    try t.expect((try check(a, &.{.{ "A", "up" }})) != null);
    var out: Out = .empty;
    try ops(a, &d, &ports, WIDTH, &out);
    const decoded = (try doc.optext.opsFromText(a, out.items, .shcomp)).ok;
    var rng: @import("../../../entity/format/format.zig").IdRng = .init(3);
    const r = try doc.edit.apply(&d, t.allocator, a, decoded, .{}, &rng);
    try t.expect(r == .ok);
    const text = try d.canonical(a);
    const pins = "pin A in -70 -10\npin Y out 70 -10\npin EN in -70 10";
    try t.expect(std.mem.indexOf(u8, text, pins) != null);
    try t.expect(std.mem.indexOf(u8, text, "rect -50 -30 50 30") != null);
    try t.expectEqual(@as(usize, 3), d.tableLen(.pins));
}

test "a generated symbol has its pins on the grid and room for its names" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long = "a_rather_long_name_of_a_pin";
    const cases = [_]struct { i32, []const lines.Pair }{
        .{ 150, &.{ .{ "vin", "in" }, .{ "vout", "out" } } },
        .{ 33, &.{.{ "a", "inout" }} },
        .{ 150, &.{ .{ long, "in" }, .{ long ++ "2", "out" }, .{ "b", "out" } } },
    };
    for (cases) |c| {
        const recs = try records(a, c[1], c[0] * UNIT);
        for (recs) |*r| if (r.kind == .pin) {
            for (scene.wiring.recPt(r, 2)) |v| try t.expectEqual(0, @mod(v, GRID));
        };
        if (c[1].len < 2) continue;
        // After the pins, the box and the name: a lead and a name a port.
        const left = scene.wiring.recPt(&recs[c[1].len + 3], 0)[0];
        const right = scene.wiring.recPt(&recs[c[1].len + 5], 0)[0];
        try t.expect(left + scene.symbols.textSize(NAME_H, c[1][0][0])[0] < right);
    }
}
