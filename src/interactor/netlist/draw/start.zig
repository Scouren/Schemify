//! What one redraw hands cktImg about each device: its own cell's symbol (`symbols.instances`, so
//! the engine's guess of the kind never picks the geometry), and for every device the change does
//! not add, a `start` entry from the document's own `at`, so the person's placement is the truth.
//! The start uses the placement's public fields only: the origin and the orientation as `rotation`
//! and `mirror`, which are Schemify's own (orient.zig), in Schemify lengths (`symbols.UNIT`),
//! shifted into cktImg's page (`shift`): it keeps every body 40 px from the page's top and left and
//! draws afresh a start that is not, and a Schemify drawing sits about its origin.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const orient = @import("orient.zig");
const symbols = @import("symbols.zig");
const Out = std.ArrayList(u8);

/// One device of the deck.
pub const Stay = struct {
    /// The deck's device name.
    dev: []const u8,
    sym: *const symbols.Symbol,
    /// Its place and Schemify orientation, or null for a device the change adds.
    at: ?struct { p: orient.P, o: orient.Orient } = null,
};

/// Room left of and above the kept devices for the parts a change adds.
const MARGIN = 400;

/// What to add to the document's places so every kept body and pin lies `MARGIN` into the
/// page, on the 10 grid; and to take off the placement (`placement.read`). Zero with none kept.
pub fn shift(stays: []const Stay) orient.P {
    var low: orient.P = .{ std.math.maxInt(i32), std.math.maxInt(i32) };
    for (stays) |s| {
        const at = s.at orelse continue;
        const b = s.sym.box;
        for ([_]orient.P{ .{ b[0], b[1] }, .{ b[2], b[3] }, .{ b[0], b[3] }, .{ b[2], b[1] } }) |c| {
            const q = orient.xform(at.o, c);
            low = .{ @min(low[0], at.p[0] + q[0]), @min(low[1], at.p[1] + q[1]) };
        }
    }
    if (low[0] == std.math.maxInt(i32)) return .{ 0, 0 };
    return .{ MARGIN - 10 * @divFloor(low[0], 10), MARGIN - 10 * @divFloor(low[1], 10) };
}

/// Appends cktImg's `symbols`: every device of `stays` drawn with its own cell's symbol; and
/// `devices`, what each one whose cell has a class is (`symbols.classOf`), which the drawing
/// plugin takes out and hands cktImg as its `devices`.
pub fn writeSymbols(a: Allocator, stays: []const Stay, out: *Out) Allocator.Error!void {
    try out.print(a, "{{\"unit\":{d},\"instances\":{{", .{symbols.UNIT});
    for (stays, 0..) |s, i| {
        assert(s.dev.len > 0);
        if (i > 0) try out.append(a, ',');
        try json.writeStr(s.dev, a, out);
        try out.append(a, ':');
        try symbols.writeJson(a, s.sym, out);
    }
    // What each device is, for the drawing plugin to hand cktImg as `devices` (by deck name).
    try out.appendSlice(a, "},\"devices\":{");
    var n: usize = 0;
    for (stays) |s| {
        const c = s.sym.class orelse continue;
        if (n > 0) try out.append(a, ',');
        n += 1;
        try json.writeStr(s.dev, a, out);
        try out.append(a, ':');
        try symbols.writeClass(a, &c, s.sym.pins, out);
    }
    try out.appendSlice(a, "}}\n");
}

/// Appends cktImg's `start`: a device each kept one of `stays`, where the document has it,
/// moved by `by` (`shift`).
pub fn writeStart(a: Allocator, stays: []const Stay, by: orient.P, out: *Out) Allocator.Error!void {
    try out.appendSlice(a, "{\"devices\":[");
    var n: usize = 0;
    for (stays) |s| {
        const at = s.at orelse continue;
        if (n > 0) try out.append(a, ',');
        n += 1;
        try out.appendSlice(a, "{\"name\":");
        try json.writeStr(s.dev, a, out);
        const rotation = @as(u32, at.o % 4) * 90;
        const mirror = if (at.o >= 4) "x" else "none";
        try out.print(a, ",\"x\":{d},\"y\":{d},\"rotation\":{d},\"mirror\":\"{s}\"}}", .{
            at.p[0] + by[0], at.p[1] + by[1], rotation, mirror,
        });
    }
    try out.appendSlice(a, "]}\n");
    assert(n <= stays.len);
}

test "a symbol for every device, a start entry for every kept one" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pins = [_]symbols.Pin{ .{ .name = "p", .at = .{ 0, -30 } }, .{ .name = "n", .at = .{ 0, 30 } } };
    const sym: symbols.Symbol = .{ .cellref = "core:res", .pins = &pins, .box = .{ -5, -30, 5, 30 } };
    const stays = [_]Stay{
        .{ .dev = "R1", .sym = &sym, .at = .{ .p = .{ 60, 290 }, .o = 3 } },
        .{ .dev = "R2", .sym = &sym },
        .{ .dev = "V1", .sym = &sym, .at = .{ .p = .{ 0, -40 }, .o = 5 } },
    };
    // R1 at R270 spans x 30..90, V1 at MR90 x -30..30 and y -45..-35: the lowest corner, (-30, -45)
    // floored to the grid, goes 400 into the page.
    try t.expectEqual(orient.P{ 430, 450 }, shift(&stays));
    var out: Out = .empty;
    try writeStart(a, &stays, .{ 0, 0 }, &out);
    try t.expectEqualStrings("{\"devices\":[" ++
        "{\"name\":\"R1\",\"x\":60,\"y\":290,\"rotation\":270,\"mirror\":\"none\"}," ++
        "{\"name\":\"V1\",\"x\":0,\"y\":-40,\"rotation\":90,\"mirror\":\"x\"}]}\n", out.items);
    try t.expectEqual(orient.P{ 0, 0 }, shift(stays[1..2]));
    out.clearRetainingCapacity();
    try writeSymbols(a, stays[0..2], &out);
    const one = "{\"pins\":[{\"name\":\"p\",\"x\":0,\"y\":-30},{\"name\":\"n\",\"x\":0,\"y\":30}]," ++
        "\"box\":[-5,-30,5,30]}";
    try t.expectEqualStrings("{\"unit\":40,\"instances\":{\"R1\":" ++ one ++ ",\"R2\":" ++ one ++
        "},\"devices\":{}}\n", out.items);
}
