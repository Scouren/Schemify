//! `jobs.run` (the PDK store's way to a plugin's long tool): the tool is found by the rows a
//! plugin declares, not by its name, and the answer is waited for on the calling thread. Uses
//! the example process plugin (`tests/fixtures/plugins/py-example`); skips without `python3`.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks

const std = @import("std");
const process = @import("../process/process.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const jobs = @import("jobs.zig");

const t = std.testing;
const gpa = t.allocator;
const EXAMPLE = "tests/fixtures/plugins/py-example";

test "jobs: a long tool is found by its row and waited for; an unknown one is refused" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", gpa);
    defer gpa.free(root);
    var env = try t.environ.createMap(gpa);
    defer env.deinit();
    const host = try process.Host.create(gpa, t.io, root, &env);
    defer host.destroy();
    const rows = try std.Io.Dir.cwd().readFileAlloc(t.io, EXAMPLE ++ "/tools.records", gpa, .limited(1 << 16));
    defer gpa.free(rows);
    const why = try host.add(.{
        .name = "mysize",
        .prefix = "mysize",
        .argv = &.{ "python3", "plugin.py" },
        .dir = EXAMPLE,
        .tools = rows,
        .consented = true,
    });
    if (why) |w| {
        if (std.mem.indexOf(u8, w, "cannot start") != null) return error.SkipZigTest;
        return error.Refused;
    }
    var dyn: toolcenter.Dynamic = .empty;
    defer dyn.deinit(gpa);
    _ = (try dyn.add(gpa, 0, rows, .read)).ok;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqual(@as(?u32, 0), jobs.providerOf(&dyn, "mysize.count"));
    const done = try jobs.run(host, &dyn, a, "mysize.count", "{\"n\":3}", .{});
    try t.expectEqualStrings("{\"counted\":3}", done.ok);
    const none = try jobs.run(host, &dyn, a, "pdk.fetch", "{}", .{});
    try t.expect(std.mem.indexOf(u8, none.err, "no plugin provides `pdk.fetch`") != null);
}
