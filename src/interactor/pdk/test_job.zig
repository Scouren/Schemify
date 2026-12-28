//! The PDKs tab's worker (`job.zig`) over the fake `ciel`: a listing carries the versions, an
//! install leaves a step in the mailbox and a row in the installs, `use` marks it active,
//! a refused argument runs nothing, and the rows read the project again after each.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const testing = std.testing;
const pdk = @import("pdk.zig");
const job = @import("job.zig");
const view = @import("../../entity/store/store.zig").view;
const World = @import("test_world.zig").World;

const V1 = "1111111111111111111111111111111111111111";

fn runJob(w: *World, name: []const u8, args: []const u8) !*job.Job {
    const j = try job.create(testing.allocator, .{
        .pctx = &w.pctx,
        .root = w.dir,
        .state = w.ctx.state,
        .env = w.ctx.env,
        .jobs = w.ctx.jobs,
        .name = name,
        .args = args,
    });
    job.run(j);
    try testing.expect(j.done.load(.acquire));
    return j;
}

test "job: list, install, use, remove; the rows follow" {
    var w: World = undefined;
    try w.init("job");
    defer w.deinit();
    var j = try runJob(&w, "pdk.list_remote", "sky130");
    try testing.expectEqualStrings("sky130", j.out.family);
    try testing.expectEqual(2, j.out.versions.len);
    try testing.expectEqual(0, j.out.installs.len);
    j.destroy();

    j = try runJob(&w, "pdk.install", "sky130 " ++ V1);
    try testing.expect(!j.out.failed);
    try testing.expectEqual(1, j.out.installs.len);
    try testing.expect(j.out.installs[0].flags.complete and !j.out.installs[0].flags.active);
    var buf: [job.STEP_MAX]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, j.step(&buf), "sky130 " ++ V1 ++ ": "));
    j.destroy();

    j = try runJob(&w, "pdk.use", "sky130 " ++ V1);
    try testing.expect(j.out.reload and j.out.installs[0].flags.active);
    j.destroy();

    j = try runJob(&w, "pdk.remove", "sky130 " ++ V1);
    try testing.expect(j.out.failed); // the project uses it
    j.destroy();

    j = try runJob(&w, "pdk.install", "sky130 latest");
    try testing.expect(j.out.failed);
    try testing.expectEqual(1, j.out.installs.len);
    j.destroy();

    j = try runJob(&w, "", "");
    try testing.expectEqual(1, j.out.installs.len);
    try testing.expectEqual(0, j.out.message.len);
    const known: view.PdkFamily = .{ .family = "sky130", .source = "", .versions = &.{V1} };
    const fams = try job.families(w.a(), &.{known});
    try testing.expectEqual(pdk.recipe.RECIPES.len, fams.len);
    try testing.expectEqualStrings(V1, fams[0].versions[0]);
    try testing.expectEqualStrings("ciel", fams[0].source);
    j.destroy();
}
