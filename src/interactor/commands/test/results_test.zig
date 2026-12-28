//! The Results pane's own commands (`results_cmd.zig`) through the frame spine: sort and
//! filter state, the earlier runs listed from `.schemify/runs/*/` by their `bench` sidecar
//! and loaded into the pane, and the selected job's log tail per tab. No simulator runs: the
//! run directories are written by the test.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const t = std.testing;
const frame = @import("../frame.zig");
const sim = @import("sim_test.zig");
const rs = @import("../results_state.zig");

const RC = [_][]const u8{ "res.shprim", "cap.shprim", "tb.shbench" };

const RESULTS = "schemify 1 results\n" ++
    "  design 5d831cdb18bf264157494273abea3b87b7c81c49bd20d5068478ea49c03d6920\n\n" ++
    "output tau\noutput v1m\n\nspec v1m\n\nvar R\n\n" ++
    "job 0 done\n  corner ff\n  value tau 5e-4\n  value v1m 0.9\n  pass v1m pass\n\n" ++
    "job 1 failed\n  corner ff\n  pass v1m fail\n";

/// A saved run directory `name` of bench `bench` with job 0's logs.
fn saveRun(b: *sim.Bed, name: []const u8, bench: []const u8) !void {
    const dir = try std.fmt.allocPrint(t.allocator, ".schemify/runs/{s}", .{name});
    defer t.allocator.free(dir);
    const d = try b.tmp.dir.createDirPathOpen(t.io, dir, .{});
    defer d.close(t.io);
    try d.writeFile(t.io, .{ .sub_path = "results", .data = RESULTS });
    const side = try std.fmt.allocPrint(t.allocator, "{s}\n", .{bench});
    defer t.allocator.free(side);
    try d.writeFile(t.io, .{ .sub_path = "bench", .data = side });
    try d.createDirPath(t.io, "0");
    const command = "ngspice -b -r out.raw n.cir\n";
    try d.writeFile(t.io, .{ .sub_path = "0/command.log", .data = command });
    try d.writeFile(t.io, .{ .sub_path = "0/stdout.log", .data = "line one\n\nline two\n" });
    try d.writeFile(t.io, .{ .sub_path = "0/stderr.log", .data = "Error: boom\n" ++
        "Warning: unrecognized variable - @m1[vth]\n" });
}

fn go(b: *sim.Bed, cmd: []const u8, node: []const u8, arg: []const u8) !void {
    _ = try frame.step(&b.e, .{ .routed = &.{.{ .command = cmd, .node = node, .arg = arg }} }, 1);
}

test "sort again reverses, another column starts ascending; filter text and failed-only" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try b.init(try sim.fixtures(arena.allocator(), "rc", &RC), "tb.shbench");
    defer b.deinit();
    const rv = &b.e.sim.rv;
    try go(&b, "results.sort", "results.head.state", "");
    try t.expectEqual(rs.Column.state, rv.sort);
    try t.expect(!rv.desc);
    try go(&b, "results.sort", "results.head.state", "");
    try t.expect(rv.desc);
    try go(&b, "results.sort", "results.head.o1", "");
    try t.expectEqual(@as(u16, 1), rv.sort.output);
    try t.expect(!rv.desc);
    try go(&b, "results.sort", "results.head.zz", "");
    try t.expectEqual(@as(u16, 1), rv.sort.output); // refused, unchanged
    try go(&b, "results.filter", "results.filter", "  tt PASS ");
    try t.expectEqualStrings("tt PASS", rv.filter.items);
    try go(&b, "results.filter", "results.filter.failed", "");
    try t.expect(rv.failed_only);
    try go(&b, "results.filter", "results.filter.failed", "");
    try t.expect(!rv.failed_only);
}

test "earlier runs of the bench are listed, one loads into the pane, its log tails read" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try b.init(try sim.fixtures(arena.allocator(), "rc", &RC), "tb.shbench");
    defer b.deinit();
    try saveRun(&b, "aa11bb22cc33dd44", "rc");
    try saveRun(&b, "ee55ff6677889900", "rc");
    try saveRun(&b, "1122334455667788", "another");
    try saveRun(&b, "aa11bb22cc33dd44-staged", "rc");
    const s = &b.e.sim;
    s.name = "rc";
    try go(&b, "results.history", "results.history", "");
    try t.expectEqual(@as(usize, 3), s.rv.history.items.len); // not the other bench's
    var marked: u32 = 0;
    for (s.rv.history.items) |h| {
        const staged = std.mem.endsWith(u8, h.dir, "-staged");
        try t.expectEqual(staged, std.mem.endsWith(u8, h.label, " (staged edits)"));
        marked += @intFromBool(staged);
    }
    try t.expectEqual(@as(u32, 1), marked); // what nobody accepted says so
    try t.expect(s.view() == null);
    try go(&b, "results.history", "results.hist.0", "");
    const v = s.view().?;
    try t.expect(!v.live);
    try t.expectEqual(@as(u32, 2), v.jobs.len());
    try t.expect(s.rv.log_job != null);
    try t.expect(std.mem.indexOf(u8, s.rv.log.items, "$ ngspice -b -r out.raw n.cir\n") != null);
    try t.expect(std.mem.indexOf(u8, s.rv.log.items, "line one\nline two\n") != null);
    const err_at = std.mem.indexOf(u8, s.rv.log.items, "Error: boom").?;
    try t.expect(err_at >= s.rv.log_fail and s.rv.log_fail > 0);
    // What the app itself asked the simulator for is not the person's to read about.
    try t.expect(std.mem.indexOf(u8, s.rv.log.items, "unrecognized") == null);
    try go(&b, "results.log", "results.log.deck", "");
    try t.expectEqualStrings("(no such file in this job)\n", s.rv.log.items);
    try go(&b, "results.log", "results.log.nonsense", "");
    try t.expectEqual(rs.Tab.deck, s.rv.tab);
    try go(&b, "results.history", "results.hist.9", "");
    try t.expect(s.view() != null); // no such run: the loaded one stays
    try go(&b, "results.history", "results.hist.now", "");
    try t.expect(s.view() == null);
}

test "waves.clear unloads the opened raw file and says so when none is open" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try b.init(try sim.fixtures(arena.allocator(), "rc", &RC), "tb.shbench");
    defer b.deinit();
    try go(&b, "waves.clear", "", "");
    try t.expectEqualStrings("waves.clear: no waves are open", b.e.status());
    b.e.sim.waves_job = 0;
    try b.e.sim.shown.append(t.allocator, 1);
    try go(&b, "waves.clear", "", "");
    try t.expect(b.e.sim.waves_job == null);
    try t.expectEqual(@as(usize, 0), b.e.sim.shown.items.len);
    try t.expectEqualStrings("waves closed", b.e.status());
}
