//! A simulation the window does not wait for (`sim_keep.zig`), through the frame spine: quit in the
//! middle of a run asks nothing and hands its jobs over; the next window says what went on without
//! it, lists it, and picking it reads the numbers; Stop ends one from the list. A Python testbench
//! the same. The keeper is driven here (`Rig.keeper` is a program that does nothing). Skips without
//! ngspice and SPRack.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const run = @import("../../run/run.zig");
const State = @import("../../../entity/run/run.zig").State;
const frame = @import("../frame.zig");
const props_op = @import("../props_op.zig");
const kit = @import("sim_test.zig");
const Bed = kit.Bed;

/// The bed on the rc bench, its runs kept; null without the tools.
fn open(b: *Bed) !?void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const files = &.{ "res.shprim", "cap.shprim", "tb.shbench" };
    try b.init(try kit.fixtures(arena.allocator(), "rc", files), "tb.shbench");
    errdefer b.deinit();
    if (try kit.haveNgspice(b) == null) {
        b.deinit();
        return null;
    }
    b.e.sim.rig.keeper = "true";
}

/// A window that knows nothing of the one before it.
fn again(b: *Bed) void {
    const rig = b.e.sim.rig;
    b.e.sim.deinit();
    b.e.sim = .{ .ctx = &b.ctx, .rig = rig };
}

fn node(b: *Bed, id: []const u8) !void {
    _ = try frame.step(&b.e, .{ .routed = &.{.{ .command = "results.history", .node = id }} }, 1);
}

/// The keeper of the run in `dir`, to its end.
fn keep(b: *Bed, dir: []const u8) !void {
    const k = (try run.keeper.Keeper.create(&b.ctx, dir)).ok;
    defer k.destroy();
    while (try k.step()) try t.io.sleep(.fromMilliseconds(5), .awake);
}

test "quit leaves the run going; the next window lists it and reads its numbers" {
    var b: Bed = undefined;
    try open(&b) orelse return;
    defer b.deinit();
    const a = b.arena.allocator();
    try b.command("sim.simulate", "corner=ff sweep=rsw");
    try t.expect(std.mem.endsWith(u8, b.e.status(), "closing the window leaves them running"));
    const dir = try a.dupe(u8, b.e.sim.run.?.runner.cfg.dir);
    try b.command("file.quit", "");
    try t.expect(b.e.flags.quit); // no question
    try t.expect(!b.e.sim.running);
    again(&b);
    try keep(&b, dir);

    _ = try frame.step(&b.e, .{}, 1);
    try t.expectEqualStrings("simulations of this project went on without the window: " ++
        "1 finished, 0 still running (Results lists them)", b.e.status());
    try t.expectEqual(1, b.e.sim.rv.runs.items.len);
    try t.expect(std.mem.endsWith(u8, b.e.sim.rv.runs.items[0].label, " tb: finished, 3/3 jobs"));
    try node(&b, "results.hist.kept.0");
    _ = try frame.step(&b.e, .{}, 2);
    try t.expectEqual(0, b.e.sim.rv.runs.items.len); // shown, so no longer in the background
    try b.drive();
    const r = &b.e.sim.run.?;
    for (r.jobs.state.items) |st| try t.expectEqual(State.done, st);
    try t.expectApproxEqRel(@as(f64, 5e-4), r.results.valueOf(0, 0).?, 1e-3);
    // The run holds how it was started: what reads its files later finds the simulator's names.
    try t.expectEqualStrings("ngspice", r.runner.cfg.sim.name);
    try t.expect(try props_op.jobOf(&b.e) != null);
    // Read, it is an earlier run like any other.
    try t.expectEqual(0, b.e.sim.rv.runs.items.len);
    again(&b);
    _ = try frame.step(&b.e, .{}, 1);
    try t.expectEqual(0, b.e.sim.rv.runs.items.len);
}

test "Stop in the list ends a run of an earlier window" {
    var b: Bed = undefined;
    try open(&b) orelse return;
    defer b.deinit();
    try b.command("sim.simulate", "corner=ff sweep=rsw");
    const dir = try b.arena.allocator().dupe(u8, b.e.sim.run.?.runner.cfg.dir);
    try b.command("file.quit", "");
    again(&b);
    const k = (try run.keeper.Keeper.create(&b.ctx, dir)).ok;
    _ = try frame.step(&b.e, .{}, 1);
    try t.expect(b.e.sim.rv.runs.items[0].alive);
    try node(&b, "results.hist.stop.0");
    while (try k.step()) try t.io.sleep(.fromMilliseconds(5), .awake);
    k.destroy();
    var pos: u64 = 0;
    const kept = run.kept;
    const said = try kept.hear(kept.Said, t.io, b.arena.allocator(), dir, kept.JOURNAL, &pos);
    var n: usize = 0;
    for (said) |w| n += @intFromBool(w == .cancelled);
    try t.expectEqual(3, n);
    // Nothing of it to read: it leaves the list, and Simulate starts anew.
    try b.command("results.history", "");
    try t.expectEqual(0, b.e.sim.rv.runs.items.len);
    try b.command("sim.simulate", "corner=ff sweep=rsw");
    try t.expect(!try kept.alive(t.io, b.arena.allocator(), dir));
    try keep(&b, dir);
    try b.drive();
    for (b.e.sim.run.?.jobs.state.items) |st| try t.expectEqual(State.done, st);
}

/// Starts `text` as a project script; the directory it is kept in.
fn script(b: *Bed, text: []const u8) ![]const u8 {
    try b.tmp.dir.writeFile(t.io, .{ .sub_path = "sweep.py", .data = text });
    b.e.sim.rig.sprack = &.{b.env.get("SCHEMIFY_SPRACK").?};
    try b.command("script.run", "sweep.py");
    try t.expect(std.mem.startsWith(u8, b.e.status(), "script.run: sweep.py is running"));
    return b.arena.allocator().dupe(u8, b.e.sim.rv.watched.items[0].dir);
}

test "a Python testbench goes on without the window, and the next window shows its log" {
    var b: Bed = undefined;
    try open(&b) orelse return;
    defer b.deinit();
    const dir = try script(&b, "import os, sprack\nopen('out.txt', 'w').write('x')\n" ++
        "print('ran in', os.environ['SCHEMIFY_SIMULATOR'])\n");
    try b.command("file.quit", "");
    try t.expect(b.e.flags.quit);
    again(&b);
    try t.expectEqual(0, (try run.kept_script.keep(&b.ctx, dir)).?);

    _ = try frame.step(&b.e, .{}, 1);
    try t.expectEqual(1, b.e.sim.rv.runs.items.len);
    try t.expect(std.mem.endsWith(u8, b.e.sim.rv.runs.items[0].label, " sweep.py: finished"));
    try node(&b, "results.hist.kept.0");
    try t.expectEqualStrings("ran in ngspice\n", b.e.session.tabs.textView().?.body);
    try t.expectEqualStrings("script.run sweep.py: done, 1 file(s) written", b.e.status());
    try t.expectEqual(0, b.e.sim.rv.runs.items.len); // shown once
}

test "a watched testbench shows its end by itself; Stop ends it" {
    var b: Bed = undefined;
    try open(&b) orelse return;
    defer b.deinit();
    const dir = try script(&b, "import time\nprint('on', flush=True)\ntime.sleep(600)\n");
    _ = try frame.step(&b.e, .{}, 2);
    try t.expectEqual(1, b.e.sim.rv.watched.items.len);
    try node(&b, "results.hist.stop.0");
    try t.expectEqual(0, (try run.kept_script.keep(&b.ctx, dir)).?);
    _ = try frame.step(&b.e, .{}, 3);
    try t.expectEqualStrings("script.run sweep.py failed: stopped", b.e.status());
    try t.expectEqual(0, b.e.sim.rv.watched.items.len);
    try t.expectEqual(0, b.e.sim.rv.runs.items.len);
}
