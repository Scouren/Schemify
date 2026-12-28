//! A cell's drawing hints: the `*@` lines of its `code` blocks, which the netlister carries into
//! the deck as `c.hint(…)` (`spice_read.zig`). `netlist.stage`'s `hints` replace them all: every
//! code block loses its `*@` lines, and the new ones go into one block, `code hints spice`.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, arena-backed, a few lines

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../../entity/doc/doc.zig");
const diff = @import("diff.zig");
const Out = std.ArrayList(u8);

/// The code block new hints go to.
const BLOCK = "hints";

/// Whether `line` is a hint line.
fn isHint(line: []const u8) bool {
    return std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "*@");
}

/// The cell's hint lines, in code-block order.
pub fn read(a: Allocator, d: *const doc.Document) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (0..d.tableLen(.codes)) |r| {
        const rec = try d.record(a, .at(.codes, @intCast(r)));
        for (rec.verbatim) |l| if (isHint(l)) try out.append(a, std.mem.trim(u8, l, " \t"));
    }
    for (out.items) |l| assert(std.mem.startsWith(u8, l, "*@"));
    return out.items;
}

/// Why `lines` cannot be hints, or null.
pub fn check(a: Allocator, lines: []const []const u8) Allocator.Error!?[]const u8 {
    for (lines) |l| {
        if (!isHint(l) or std.mem.trim(u8, l, " \t*@").len == 0) {
            return try std.fmt.allocPrint(a, "hint `{s}`: write `*@ <verb> <arg>…`", .{l});
        }
        if (std.mem.indexOfScalar(u8, l, '\n') != null) {
            return try std.fmt.allocPrint(a, "hint `{s}`: one line a hint", .{l});
        }
    }
    return null;
}

/// Appends the ops making `new` the cell's hints: a code block with hint lines is deleted
/// and inserted again without them (or dropped when nothing else is left), then the new
/// lines go into `code hints spice`.
pub fn ops(
    a: Allocator,
    d: *const doc.Document,
    new: []const []const u8,
    out: *Out,
) Allocator.Error!void {
    for (0..d.tableLen(.codes)) |r| {
        const rec = try d.record(a, .at(.codes, @intCast(r)));
        assert(rec.fields.len >= 1);
        var hints: usize = 0;
        for (rec.verbatim) |l| hints += @intFromBool(isHint(l));
        if (hints == 0) continue;
        try out.appendSlice(a, "delete code ");
        try diff.field(a, out, rec.fields[0]);
        try out.append(a, '\n');
        if (hints == rec.verbatim.len or std.mem.eql(u8, rec.fields[0], BLOCK)) continue;
        try out.appendSlice(a, "insert code");
        for (rec.fields) |f| {
            try out.append(a, ' ');
            try diff.field(a, out, f);
        }
        try out.append(a, '\n');
        for (rec.verbatim) |l| if (!isHint(l)) try out.print(a, "  | {s}\n", .{l});
    }
    if (new.len == 0) return;
    try out.print(a, "insert code {s} spice\n", .{BLOCK});
    for (new) |l| try out.print(a, "  | {s}\n", .{l});
}

test "hints: read from code blocks, replaced in one block" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cell =
        \\schemify 1 shcomp
        \\
        \\pin A in -40 0
        \\
        \\impl sch schematic
        \\
        \\code extra spice
        \\  | * a comment
        \\  | *@ at M1 1 2 R0
        \\
    ;
    var why: Out = .empty;
    var d = try doc.Document.fromText(t.allocator, cell, 1, &why);
    defer d.deinit(t.allocator);
    const old = try read(a, &d);
    try t.expectEqual(@as(usize, 1), old.len);
    try t.expectEqualStrings("*@ at M1 1 2 R0", old[0]);
    try t.expect((try check(a, &.{"at M1"})) != null);
    var out: Out = .empty;
    try ops(a, &d, &.{ "*@ order M1 M2", "*@ weak at M2 3 4 R90" }, &out);
    const decoded = (try doc.optext.opsFromText(a, out.items, .shcomp)).ok;
    var rng: @import("../../../entity/format/format.zig").IdRng = .init(5);
    const r = try doc.edit.apply(&d, t.allocator, a, decoded, .{}, &rng);
    try t.expect(r == .ok);
    const now = try read(a, &d);
    try t.expectEqual(@as(usize, 2), now.len);
    try t.expectEqualStrings("*@ weak at M2 3 4 R90", now[1]);
    try t.expect(std.mem.indexOf(u8, try d.canonical(a), "* a comment") != null);
}
