//! pyshim.wasm, the module every Python plugin names (`../pyshim.zig`), in the bridge: a package
//! that ships none gets the app's (the fixtures ship none); at `load` it attaches to its warm child
//! through the keep-alive `spawn` (the child's hello comes back, no fault), and the child's
//! function answers through the registry; without a spawn grant the keep-alive is denied (a
//! fault); with no child it logs an error. Skips the child cases without `python3`.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks

const std = @import("std");
const t = std.testing;
const packages = @import("../../packages/packages.zig");
const platform = @import("../../platform/platform.zig");
const hosts = @import("test_host.zig");
const hot = @import("hot.zig");
const bridge = @import("bridge.zig");

const World = hosts.World;
const gpa = t.allocator;
const SHIM = @embedFile("pyshim.wasm");

test "without a spawn grant the keep-alive spawn is denied" {
    var w: World = undefined;
    try w.initWith(.{ .wasm = SHIM, .name = "lone" });
    defer w.deinit();
    try w.frame(1);
    const last = w.b.plugins.health().last().?;
    try t.expect(std.mem.indexOf(u8, last.detail, "keep-alive") != null);
}

test "a package with no running child is told so" {
    var w: World = undefined;
    try w.initWith(.{ .wasm = SHIM, .name = "lone", .grants = &.{"spawn:python3"} });
    defer w.deinit();
    try w.frame(1);
    try w.frame(2);
    try t.expect(w.b.failed); // the shim logged the refusal as an error
}

test "the shim attaches to its warm child at load, and the child answers functions" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env = try t.environ.createMap(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    var w: World = undefined;
    try w.initWith(.{ .load = false });
    defer w.deinit();
    w.b.io.ctx = &ctx;
    const spec: packages.PackSpec = .{
        .name = "mysize",
        .source = .{ .path = "tests/fixtures/plugins/py-example" },
        .grant = &.{"spawn:python3"},
    };
    const paths: packages.Paths = .{ .pack = "/nonexistent", .lock = "/nonexistent", .git = "git" };
    var notes: std.ArrayList([]const u8) = .empty;
    const src: bridge.Bridge.Sources = .{ .specs = &.{spec}, .paths = &paths, .notes = &notes };
    if (try w.b.enableProcesses(&ctx, a, root, src) == 0) {
        for (notes.items) |n| std.debug.print("{s}\n", .{n});
        if (notes.items.len > 0 and std.mem.indexOf(u8, notes.items[0], "cannot start") != null) {
            return error.SkipZigTest;
        }
        return error.NotStarted;
    }
    // The fixture ships no pyshim.wasm: the app's own loaded beside the child.
    try t.expect(hot.idOf(w.b, "mysize") != null);
    try w.frame(1);
    try w.frame(2);
    try t.expectEqual(@as(u64, 0), w.b.plugins.health().recorded());
    try t.expect(!w.b.failed);
    const six = w.b.registry().call("mysize.scale", &.{ .{ .num = 2 }, .{ .num = 3 } }).?;
    try t.expectEqual(@as(f64, 6), six.value.num);
    const listed = w.b.packageList();
    try t.expectEqual(@as(usize, 1), listed.len);
    try t.expectEqualStrings("mysize", listed[0].name);
    try t.expectEqual(@as(?u32, 0), listed[0].tools);
    // Stopped, its module goes too and it leaves the list.
    try t.expect(try w.b.stopProcess("mysize"));
    try t.expect(hot.idOf(w.b, "mysize") == null);
    try t.expectEqual(@as(usize, 0), w.b.packageList().len);
}
