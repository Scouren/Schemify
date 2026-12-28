//! Oracle 2 (tests/fixtures/scene/PROVENANCE): `build` of every fixture scene equals the tables row
//! for row (primitives, owners, objects, connection points, extent).
// tidy: allow-file(missing-assertion) golden comparison: expect* are the checks
// tidy: allow-file(print-in-loop) a failing scene prints its first difference once

const std = @import("std");
const testing = std.testing;
const scene = @import("../scene.zig");
const fixture = @import("fixture.zig");

test "build equals the golden scene tables for every fixture" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const golden = try fixture.read(arena.allocator(), "tests/fixtures/scene/scenes.txt");
    var sections = std.mem.splitSequence(u8, golden, "scene ");
    _ = sections.next();
    var n: usize = 0;
    // `SCHEMIFY_BLESS=1`: every scene as it is built now becomes the golden.
    const bless = testing.environ.getPosix("SCHEMIFY_BLESS") != null;
    var all: std.Io.Writer.Allocating = .init(gpa);
    defer all.deinit();
    for (&fixture.FIXTURES) |*fx| {
        var l = try fixture.load(gpa, fx);
        defer l.deinit(gpa);
        for (fx.scenes) |s| {
            const want = sections.next() orelse return error.MissingGolden;
            const h = try l.open(gpa, fx, s[0], s[1]);
            var syms: scene.Symbols = .{};
            defer syms.deinit(gpa);
            if (!s[2]) try fixture.refreshSymbols(gpa, &l.p, h, &syms);
            var sc: scene.Scene = .{};
            defer sc.deinit(gpa);
            const view: scene.View = if (s[2]) .symbol else .schematic;
            try scene.build(&sc, gpa, .{ .project = &l.p, .h = h, .syms = &syms }, view);
            var out: std.Io.Writer.Allocating = .init(gpa);
            defer out.deinit();
            try out.writer.print("{s} {s}:{s} {s}\n", .{
                fx.name,
                s[0],
                s[1],
                if (s[2]) "symbol" else "schematic",
            });
            try fixture.dump(&sc, &out.writer);
            if (bless) try all.writer.print("scene {s}", .{out.written()}) else {
                try expectSame(want, out.written());
            }
            n += 1;
        }
    }
    try testing.expectEqual(@as(?[]const u8, null), sections.next());
    try testing.expectEqual(@as(usize, 18), n);
    if (bless) try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = "tests/fixtures/scene/scenes.txt",
        .data = all.written(),
    });
}

pub fn expectSame(want: []const u8, got: []const u8) !void {
    if (std.mem.eql(u8, want, got)) return;
    var a = std.mem.splitScalar(u8, want, '\n');
    var b = std.mem.splitScalar(u8, got, '\n');
    var line: usize = 1;
    // Bounded: both splits end, and the first difference returns.
    while (true) : (line += 1) {
        const x = a.next();
        const y = b.next();
        if (x == null and y == null) break;
        if (x == null or y == null or !std.mem.eql(u8, x.?, y.?)) {
            std.debug.print("scene differs at line {d}:\n  main: {?s}\n  zig:  {?s}\n", .{
                line,
                x,
                y,
            });
            return error.GoldenDiffers;
        }
    }
}
