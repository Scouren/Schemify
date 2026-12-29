//! The Results pane's own commands (`results_cmd.zig`) through the frame spine: sort and
//! filter state; the bench in front brings its newest saved run (`sim_follow.zig`), found in
//! `.schemify/runs/*/` by its `bench` sidecar, and another one loads; the selected job's log per
//! tab; and its waves (`waves_cmd.zig`): signals, axes, cursors, what stays from job to job. No
//! simulator runs: the run directories are written by the test.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const t = std.testing;
const frame = @import("../frame.zig");
const sim = @import("sim_test.zig");
const opening = @import("../opening.zig");
const rs = @import("../results_state.zig");
const waves = @import("../waves.zig");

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

test "the bench in front brings its saved runs; one loads into the pane, its logs read" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try b.init(try sim.fixtures(arena.allocator(), "rc", &RC), "tb.shbench");
    defer b.deinit();
    try saveRun(&b, "aa11bb22cc33dd44", "tb");
    try saveRun(&b, "ee55ff6677889900", "cells:tb"); // saved once the index knew the library
    try saveRun(&b, "1122334455667788", "another");
    try saveRun(&b, "aa11bb22cc33dd44-staged", "tb");
    const s = &b.e.sim;
    _ = try frame.step(&b.e, .{}, 1);
    try t.expectEqualStrings("tb", s.front_name.items);
    try t.expectEqual(@as(usize, 3), s.rv.history.items.len); // not the other bench's
    var marked: u32 = 0;
    for (s.rv.history.items) |h| {
        const staged = std.mem.endsWith(u8, h.dir, "-staged");
        try t.expectEqual(staged, std.mem.endsWith(u8, h.label, " (staged edits)"));
        marked += @intFromBool(staged);
    }
    try t.expectEqual(@as(u32, 1), marked); // what nobody accepted says so
    const v = s.view().?; // the newest, with nobody asking
    try t.expect(!v.live);
    try t.expectEqual(@as(u32, 2), v.jobs.len());
    try go(&b, "results.history", "results.history", "");
    try t.expectEqualStrings("3 earlier runs of tb", b.e.status());
    const runs = s.runs;
    try go(&b, "results.history", "results.hist.1", "");
    try t.expectEqualStrings(s.rv.history.items[1].dir, s.view().?.dir);
    try t.expect(s.runs != runs); // what is written on the schematic is read again
    try t.expect(s.rv.log_job != null);
    try t.expect(std.mem.indexOf(u8, s.rv.log.items, "$ ngspice -b -r out.raw n.cir\n") != null);
    try t.expect(std.mem.indexOf(u8, s.rv.log.items, "line one\n\nline two\n") != null);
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
}

const RAW = "Title: t\nDate: d\nPlotname: DC transfer characteristic\nFlags: real\n" ++
    "No. Variables: 3\nNo. Points: 3\nVariables:\n\t0\tv-sweep\tvoltage\n" ++
    "\t1\tv(in)\tvoltage\n\t2\ti(v1)\tcurrent\nValues:\n 0\t0.0\n\t0.0\n\t-1.0\n" ++
    " 1\t1.0\n\t0.5\n\t-2.0\n 2\t2.0\n\t1.0\n\t-3.0\n" ++
    "Title: t\nDate: d\nPlotname: Operating Point\nFlags: real\n" ++
    "No. Variables: 1\nNo. Points: 1\nVariables:\n\t0\tv(in)\tvoltage\nValues:\n 0\t0.5\n";

/// A saved run directory `name` of bench `bench`, both jobs with waves.
fn saveWaves(b: *sim.Bed, name: []const u8, bench: []const u8) !void {
    try saveRun(b, name, bench);
    for ([_][]const u8{ "0", "1" }) |j| {
        var buf: [64]u8 = undefined;
        const dir = try std.fmt.bufPrint(&buf, ".schemify/runs/{s}/{s}", .{ name, j });
        try b.tmp.dir.createDirPath(t.io, dir);
        var raw: [80]u8 = undefined;
        const path = try std.fmt.bufPrint(&raw, "{s}/out.raw", .{dir});
        try b.tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = RAW });
    }
}

test "a bench that comes back shows the run, the job and the cursors it had" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rc = try sim.fixtures(a, "rc", &RC);
    const all = try std.mem.concat(a, [2][]const u8, &.{ rc, &.{.{ "other.shbench", rc[2][1] }} });
    try b.init(all, "tb.shbench");
    defer b.deinit();
    try saveWaves(&b, "aa11bb22cc33dd44", "tb");
    try saveWaves(&b, "bb11bb22cc33dd44", "tb");
    try saveWaves(&b, "cc11bb22cc33dd44", "other");
    const s = &b.e.sim;
    _ = try frame.step(&b.e, .{}, 1);
    try go(&b, "results.history", "results.hist.1", "");
    const dir = try a.dupe(u8, s.view().?.dir);
    try go(&b, "results.pick", "results.row.1", "");
    try go(&b, "results.waves", "", "");
    try go(&b, "waves.signal", "waves.sig.1", "");
    try go(&b, "waves.view", "", "a 1");
    const path = try std.fs.path.join(a, &.{ b.root, "other.shbench" });
    const other = (try opening.openQuiet(&b.e, t.io, path)).?;
    try b.e.session.tabs.openTab(t.allocator, &b.e.sel, other, .schematic, false);
    _ = try frame.step(&b.e, .{}, 2);
    try t.expectEqualStrings("other", s.front_name.items);
    try t.expect(s.selected == 0 and s.wv.at[0] == null);
    try go(&b, "waves.signal", "waves.sig.1", ""); // its own: the other bench's stay
    b.e.session.tabs.switchTab(0);
    _ = try frame.step(&b.e, .{}, 3);
    try t.expectEqualStrings("tb", s.front_name.items);
    try t.expectEqualStrings(dir, s.view().?.dir);
    try t.expectEqual(1, s.selected);
    try t.expectEqual(1, s.waves_job.?);
    try t.expectEqual(1, s.wv.at[0].?);
    try t.expectEqualSlices(u32, &.{2}, s.shown.items);
}

test "a job's own waves come back over a file opened by hand; one point has no curve" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try b.init(try sim.fixtures(arena.allocator(), "rc", &RC), "tb.shbench");
    defer b.deinit();
    try saveWaves(&b, "aa11bb22cc33dd44", "tb");
    const s = &b.e.sim;
    _ = try frame.step(&b.e, .{}, 1);
    try waves.show(&b.e, "mine.raw", RAW);
    try t.expectEqualStrings("mine.raw", s.wv.file.items);
    try go(&b, "results.log", "results.log.waves", "");
    try t.expectEqualStrings("waves of job 0", b.e.status());
    try t.expectEqual(0, s.wv.file.items.len);
    // With the operating point in view, a signal is no curve and takes none away.
    try go(&b, "waves.signal", "waves.sig.1", "");
    try go(&b, "waves.load.op", "", "");
    try go(&b, "waves.signal", "", "v(in)");
    try t.expect(std.mem.startsWith(u8, b.e.status(), "an operating point is one value"));
    try go(&b, "waves.load", "waves.plot.0", "");
    try t.expectEqualSlices(u32, &.{2}, s.shown.items);
}

test "the waves follow the job picked and keep what was picked to see" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try b.init(try sim.fixtures(arena.allocator(), "rc", &RC), "tb.shbench");
    defer b.deinit();
    try saveWaves(&b, "aa11bb22cc33dd44", "tb");
    const s = &b.e.sim;
    _ = try frame.step(&b.e, .{}, 1);
    try go(&b, "results.waves", "", "");
    try t.expectEqualStrings("waves of job 0", b.e.status());
    try t.expectEqual(0, s.plot); // the sweep, not the one point after it
    try t.expectEqual(2, s.shown.items.len);
    try go(&b, "waves.signal", "waves.sig.1", "");
    try t.expectEqualSlices(u32, &.{2}, s.shown.items);
    try go(&b, "waves.view", "", "x 0.5 1.5");
    try go(&b, "waves.view", "", "a 1");
    try go(&b, "waves.view.ylog", "", "");
    try go(&b, "results.pick", "results.row.1", "");
    try t.expectEqual(1, s.waves_job.?);
    try t.expectEqualSlices(u32, &.{2}, s.shown.items);
    try t.expectEqual([2]f64{ 0.5, 1.5 }, s.wv.x.?);
    try t.expect(s.wv.at[0].? == 1 and s.wv.is.y_log);
    try go(&b, "waves.view", "", "x -5 9"); // more than there is: all of it
    try t.expectEqual(null, s.wv.x);
    try go(&b, "waves.load.op", "", "");
    try t.expect(s.plot == 1 and s.wv.at[0] == null);
    try go(&b, "waves.load.ac", "", "");
    try t.expect(std.mem.startsWith(u8, b.e.status(), "no AC analysis in these waves"));
    try go(&b, "waves.load", "waves.plot.0", "");
    try go(&b, "waves.save.csv", "", "");
    const f = b.e.saves.pending.exports.files.items[0];
    try t.expect(std.mem.endsWith(u8, f.path, "/tb-job1-dc-transfer-characteristic.csv"));
    try t.expect(std.mem.startsWith(u8, f.bytes, "v-sweep,i(v1)\n0e0,-1e0\n"));
    try go(&b, "waves.signal", "waves.sig.2", "");
    try t.expectEqual(0, s.shown.items.len); // none is none, not the first few again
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
    b.e.sim.rv.tab = .waves;
    try b.e.sim.shown.append(t.allocator, 1);
    try go(&b, "waves.clear", "", "");
    try t.expect(b.e.sim.waves_job == null);
    try t.expectEqual(@as(usize, 0), b.e.sim.shown.items.len);
    try t.expectEqual(rs.Tab.output, b.e.sim.rv.tab);
    try t.expectEqualStrings("waves closed", b.e.status());
}
