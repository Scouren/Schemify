//! A param edit with 1k dependents; ReleaseFast only.
// tidy: allow-file(global-allocator-in-library) timing uses the fast general allocator
// tidy: allow-file(allocation-in-loop) test data generation

const std = @import("std");
const testing = std.testing;
const doc = @import("../../doc/doc.zig");
const common = @import("common.zig");
const inc = @import("incremental.zig");
const perf = @import("perf.zig");
const state = @import("../state.zig");
const gpa = std.heap.smp_allocator;
const c = common.c;

test "perf: a param edit with 1k dependents recomputes within 8 ms" {
    try perf.skip();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const dev = "schemify 1 shprim\n\npin D inout 0 0\n\nparam W 1\n  min 0.1\n" ++
        "  grid 0.01\nparam L W*2\nparam ad 0\n  computed W*L\n\nimpl spice spice\n";
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, "schemify 1 shcomp\n\npin P inout 0 0\n\nimpl sch schematic\n\n");
    for (0..10_000) |i| {
        const w = if (i % 10 == 0) "a*2" else try std.fmt.allocPrint(a, "{d}", .{i % 5 + 1});
        try s.print(
            a,
            "inst {s} ./dev\n  at {s} 0 R0\n  name M{d}\n  W {s}\n",
            .{ &common.id(i + 1), try c(a, @as(i64, @intCast(i)) * 10_000), i, w },
        );
    }
    try s.print(a, "\nport {s} 0 0 R0 P\n\nvar a 1\n", .{&common.id(99_999)});
    var ss = try inc.Session.init(&.{ .{ "dev.shprim", dev }, .{ "cell.shcomp", s.items } });
    defer ss.deinit();
    const t0 = perf.now();
    var st = (try state.CellState.build(gpa, ss.src())).?;
    defer st.deinit(gpa);
    const build = perf.ms(t0);
    var best: f64 = std.math.inf(f64);
    for (0..10) |k| {
        const op: doc.Op = .{
            .set_field = .{
                .target = .{ .kind = .@"var", .key = "a" },
                .index = 1,
                .value = try std.fmt.allocPrint(a, "{d}", .{k + 2}),
            },
        };
        const applied = (try ss.commit(&.{op})).?;
        const t = perf.now();
        const done = try st.recompute(gpa, ss.src(), applied);
        best = @min(best, perf.ms(t));
        try testing.expectEqual(@as(usize, 1 + 1000 * 3), done.evaluated);
    }
    std.debug.print(
        "PERF elab.recompute_1k_dependents_ms {d:.3} (build {d:.1} ms)\n",
        .{ best, build },
    );
    try testing.expect(best < 8);
}
