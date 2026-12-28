//! The kit facts the agent reads before it edits: `pdk.devices` gives each pin its position, taken
//! here from the `pin` lines of the core library's own file.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const platform = @import("../../platform/platform.zig");
const call = @import("call.zig");

const CORE_NMOS4 = "src/entity/doc/devices/nmos4.shprim";

test "pdk.devices gives each pin its position, as the core library's own file has it" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const head = "schemify 1 project\n";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "schemify.project", .data = head });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env = try t.environ.createMap(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &env };
    var h = call.Harness.init(t.allocator, .{ .root = root, .ctx = &ctx }, .{});
    defer h.deinit();
    const r = try h.call(a, "pdk.devices", "{\"lib\":\"core\"}");
    try t.expect(r == .done);
    const file = try std.Io.Dir.cwd().readFileAlloc(t.io, CORE_NMOS4, a, .limited(1 << 16));
    var pins: usize = 0;
    var lines = std.mem.splitScalar(u8, file, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "pin ")) continue;
        var w = std.mem.tokenizeScalar(u8, line["pin ".len..], ' ');
        const name = w.next().?;
        const dir = w.next().?;
        const x = w.next().?;
        const y = w.next().?;
        const want = try std.fmt.allocPrint(
            a,
            "{{\"name\":\"{s}\",\"dir\":\"{s}\",\"x\":{s},\"y\":{s}}}",
            .{ name, dir, x, y },
        );
        if (std.mem.indexOf(u8, r.done, want) == null) {
            std.debug.print("`{s}` not in {s}\n", .{ want, r.done });
            return error.TestExpectedEqual;
        }
        pins += 1;
    }
    try t.expectEqual(@as(usize, 4), pins); // d g s b
}
