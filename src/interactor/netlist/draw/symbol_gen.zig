//! A cell's symbol rebuilt from its port list: the `cell.symbol_from_ports` as op text. Inputs on
//! the left, outputs and inouts on the right, each side top to bottom in port order, a box `width`
//! wide, a lead and a name a pin, the `{name}` text; the pins are written in port order. Every old
//! pin and symbol graphic is deleted first.
// tidy: allow-file(allocation-in-loop) op text appended to one arena-backed list

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../../entity/doc/doc.zig");
const lines = @import("lines.zig");
const diff = @import("diff.zig");
const Out = std.ArrayList(u8);

/// Pin spacing, units.
pub const PITCH = 20;
/// The box width of a symbol the agent's tools generate, units. 140, not the option default 150
/// (`symbol_width`): 150 puts the pins at x = ±75, off cktImg's 10 px grid, and a redraw that draws
/// the cell as an instance (a sibling of `netlist.import`) then falls back to cktImg's own symbol
/// and is refused.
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

/// Appends the ops replacing `d`'s pins and symbol graphics by the symbol of `ports`
/// (checked by `check`), the box `width` units wide.
pub fn ops(
    a: Allocator,
    d: *const doc.Document,
    ports: []const lines.Pair,
    width: i32,
    out: *Out,
) Allocator.Error!void {
    assert(ports.len > 0);
    assert(width > 0);
    for (0..d.tableLen(.pins)) |r| {
        const f = (try d.record(a, .at(.pins, @intCast(r)))).fields;
        try out.appendSlice(a, "delete pin ");
        try diff.field(a, out, f[0]);
        try out.append(a, '\n');
    }
    // Row 0 each time: the rows of the graphics still to delete shift up.
    for (0..d.tableLen(.graphics)) |r| {
        const kind = (try d.record(a, .at(.graphics, @intCast(r)))).kind;
        try out.print(a, "delete {t} 0\n", .{kind});
    }
    var n_left: i32 = 0;
    var n_right: i32 = 0;
    for (ports) |p| {
        if (eql(p[1], "in")) n_left += 1 else n_right += 1;
    }
    const n = @max(n_left, n_right);
    const half_w: i32 = @max(@divTrunc(width, 2), 2 * PITCH);
    const top = -@divTrunc(n * PITCH, 2) - PITCH / 2;
    const bottom = top + (n + 1) * PITCH;
    // Pins in port order, each at its side's next row.
    var k_left: i32 = 0;
    var k_right: i32 = 0;
    for (ports) |p| {
        const left = eql(p[1], "in");
        const k = if (left) &k_left else &k_right;
        k.* += 1;
        try out.appendSlice(a, "insert pin ");
        try diff.field(a, out, p[0]);
        const x = if (left) -half_w else half_w;
        try out.print(a, " {s} {d} {d}\n", .{ p[1], x, top + k.* * PITCH });
    }
    const box = .{ -half_w + PITCH, top, half_w - PITCH, bottom };
    try out.print(a, "insert rect {d} {d} {d} {d}\n", box);
    try out.print(a, "insert stext 0 {d} R0 {{name}}\n  hcenter\n", .{top - 15});
    k_left = 0;
    k_right = 0;
    for (ports) |p| {
        const left = eql(p[1], "in");
        const k = if (left) &k_left else &k_right;
        k.* += 1;
        const y = top + k.* * PITCH;
        const x0 = if (left) -half_w else half_w - PITCH;
        try out.print(a, "insert line {d} {d} {d} {d}\n", .{ x0, y, x0 + PITCH, y });
        const w: i32 = @intCast(std.unicode.utf8CountCodepoints(p[0]) catch p[0].len);
        const tx = if (left) -half_w + PITCH + 2 else half_w - PITCH - 2 - 6 * w;
        try out.print(a, "insert stext {d} {d} R0 ", .{ tx, y - 5 });
        try diff.field(a, out, p[0]);
        try out.appendSlice(a, "\n  size 0.2\n");
    }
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
