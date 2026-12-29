//! The operating point in the properties form, over the `op` fixture (a bench with a device and an
//! amplifier) and a raw file written by hand: the run is started and never driven, so no simulator
//! is needed. One live test is `sim_test.zig`'s kind: it skips without ngspice.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const t = std.testing;
const run_mod = @import("../../run/run.zig");
const run_entity = @import("../../../entity/run/run.zig");
const doc = @import("../../../entity/doc/doc.zig");
const frame = @import("../frame.zig");
const opening = @import("../opening.zig");
const props_op = @import("../props_op.zig");
const sim = @import("sim_test.zig");
const gpa = t.allocator;

const FILES = [_][]const u8{ "nmos.shprim", "xfet.shprim", "amp.shcomp", "tb.shbench" };

const RAW =
    \\Title: op
    \\Date: now
    \\Plotname: Operating Point
    \\Flags: real
    \\No. Variables: 13
    \\No. Points: 1
    \\Variables:
    \\ 0 out voltage
    \\ 1 i(@mm1[id]) current
    \\ 2 @mm1[gm] admittance
    \\ 3 v(@mm1[vgs]) voltage
    \\ 4 v(@mm1[vds]) voltage
    \\ 5 v(@mm1[vth]) voltage
    \\ 6 v(@mm1[vdsat]) voltage
    \\ 7 i(@m.x1.mm2[id]) current
    \\ 8 @m.x1.mm2[gm] admittance
    \\ 9 v(@m.x1.mm2[vgs]) voltage
    \\ 10 v(@m.x1.mm2[vds]) voltage
    \\ 11 v(@m.x1.mm2[vth]) voltage
    \\ 12 v(@m.x1.mm2[vdsat]) voltage
    \\Values:
    \\ 0 0.9
    \\ 2e-05
    \\ 0.0004
    \\ 0.9
    \\ 1.8
    \\ 0.5
    \\ 0.4
    \\ 1e-05
    \\ 0.0001
    \\ 0.6
    \\ 0.1
    \\ 0.5
    \\ 0.2
    \\
;

const Bed = struct {
    b: sim.Bed,
    arena: std.heap.ArenaAllocator,

    /// The bench open with a run of one job, done, whose raw file is `RAW`. `twice`: the bench has
    /// the amplifier a second time.
    fn init(x: *Bed, twice: bool) !void {
        x.arena = .init(gpa);
        const a = x.arena.allocator();
        const files = try sim.fixtures(a, "op", &FILES);
        if (twice) files[3][1] = try std.mem.replaceOwned(u8, a, files[3][1], "\nlabel 0b0001",
            \\
            \\inst 0aaaad ./amp
            \\  at 800 0 R0
            \\  name X2
            \\
            \\label 0b000b 760 0 R0 out
            \\label 0b000c 760 20 R0 in
            \\label 0b0001
        );
        try x.b.init(files, "tb.shbench");
        _ = try frame.step(&x.b.e, .{}, 1);
        try x.start();
    }

    fn deinit(x: *Bed) void {
        x.b.deinit();
        x.arena.deinit();
    }

    fn start(x: *Bed) !void {
        const e = &x.b.e;
        const a = x.arena.allocator();
        for (FILES[0..3]) |f| { // what Simulate opens first
            const text = try x.b.tmp.dir.readFileAlloc(t.io, f, a, .limited(1 << 20));
            const path = try std.fs.path.join(a, &.{ x.b.root, f });
            try t.expect(try opening.openBytes(e, 0, path, f, text, null) != null);
        }
        const got = try run_mod.Run.start(&x.b.ctx, a, .{
            .design = .{ .project = &e.project, .top = x.b.top },
            .select = .{},
            .cfg = .{ .sim = run_mod.tools.builtin("ngspice").?, .python_path = &.{}, .dir = "" },
            .root = x.b.root,
        });
        e.sim.run = got.ok;
        e.sim.bench = x.b.top;
        e.sim.runs += 1;
        e.sim.generation = e.generation;
        const r = &e.sim.run.?;
        try t.expectEqual(@as(usize, 1), r.jobs.len());
        const dir = try std.fmt.allocPrint(a, "{s}/0", .{r.runner.cfg.dir});
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(t.io, dir);
        for ([_][2][]const u8{ .{ "out.raw", RAW }, .{ run_entity.limits.STDERR, "" } }) |f| {
            const path = try std.fs.path.join(a, &.{ dir, f[0] });
            try cwd.writeFile(t.io, .{ .sub_path = path, .data = f[1] });
        }
        r.jobs.state.items[0] = .done;
    }

    /// Selects instance `row` of the active document and opens the form on it.
    fn openOn(x: *Bed, row: usize) !void {
        const e = &x.b.e;
        const d = e.project.doc(e.active().?[0]).?;
        const id = d.instances.items(.id)[row];
        try e.setSelection(&.{.init(.instances, @backingInt(id))});
        try x.b.command("properties.edit", "");
    }

    fn value(x: *Bed, name: []const u8) []const u8 {
        for (x.b.e.form.op) |l| if (std.mem.eql(u8, l.name, name)) return l.value;
        return "";
    }

    /// The amplifier's schematic in a tab of its own, not descended into.
    fn amp(x: *Bed) !void {
        const e = &x.b.e;
        for (e.session.docs.handle.items) |h| {
            if (!std.mem.eql(u8, e.session.docs.name(h), "amp.shcomp")) continue;
            try e.session.tabs.openTab(gpa, &e.sel, h, .schematic, false);
        }
        _ = try frame.step(e, .{}, 2);
    }
};

test "M1's point by its path under the bench" {
    var x: Bed = undefined;
    try x.init(false);
    defer x.deinit();
    const f = &x.b.e.form;
    try x.openOn(0);
    try t.expectEqualStrings("M1, job 0", f.op_head);
    try t.expectEqualStrings("", f.op_note);
    try t.expectEqualStrings("20uA", x.value("id"));
    try t.expectEqualStrings("20", x.value("gm/id"));
    try t.expectEqualStrings("400mV", x.value("vov"));
    try t.expectEqualStrings("1.4V", x.value("margin"));
    try t.expectEqualStrings("saturation", x.value("region"));
    try x.amp();
    try x.openOn(0);
    try t.expectEqualStrings("X1/M2, job 0", f.op_head);
    try t.expectEqualStrings("triode", x.value("region"));
    try t.expectEqual(.warn, f.op[8].tone.?); // its margin
}

test "a refused start keeps the results; inside a cell its nets have the bench's values" {
    var x: Bed = undefined;
    try x.init(false);
    defer x.deinit();
    const e = &x.b.e;
    try x.b.command("sim.optimize", "");
    try t.expect(std.mem.startsWith(u8, e.status(), "optimize: this bench has no optimizer"));
    try t.expect(std.mem.endsWith(u8, e.status(), e.sim.note) and e.sim.note.len > 0);
    try t.expectEqual(1, e.sim.view().?.jobs.len());
    const amp = e.project.openHandle(try e.project.resolve(x.b.top, "./amp")).?;
    try e.session.tabs.pushLevel(gpa, &e.sel, amp, .schematic, "X1");
    _ = try frame.step(e, .{}, 5);
    const a = x.arena.allocator();
    try t.expectEqualStrings("out", (try props_op.netOf(e, a, "d")).?);
    try t.expectEqual(e.sim.runs, e.op.drawn.run); // drawn there too
    const texts = e.scene.prims.texts.text.items;
    try t.expect(std.mem.indexOf(u8, texts, "900mV") != null);
    // Simulate is the bench's from here too: it gets as far as the simulator.
    try x.b.command("sim.simulate", "corner=");
    try t.expect(std.mem.indexOf(u8, e.status(), "needs a .shbench") == null);
}

test "two placements: the first, and said" {
    var x: Bed = undefined;
    try x.init(true);
    defer x.deinit();
    try x.amp();
    try x.openOn(0);
    // The raw file has X1's device alone: one of the two places has a point.
    try t.expectEqualStrings("X1/M2, job 0", x.b.e.form.op_head);
    try t.expectEqualStrings("", x.b.e.form.op_note);
    const rows = @constCast(x.b.e.op.job.?.rows);
    const second = try x.arena.allocator().dupe(@TypeOf(rows[0]), &.{ rows[0], rows[1], rows[1] });
    second[2].raw.path = "X2/M2";
    x.b.e.op.job.?.rows = second;
    try x.openOn(0);
    x.b.e.form.generation -%= 1; // read again
    _ = try frame.step(&x.b.e, .{}, 3);
    try t.expectEqualStrings("The first of 2 places", x.b.e.form.op_note);
}

test "a run before the last edit says so" {
    var x: Bed = undefined;
    try x.init(false);
    defer x.deinit();
    try x.openOn(0);
    const f = &x.b.e.form;
    try x.b.command("edit.horizontal_flip_in_place_selected_object", "");
    _ = try frame.step(&x.b.e, .{}, 3);
    try t.expectEqualStrings("M1, job 0", f.op_head);
    try t.expectEqualStrings("Before the last edit", f.op_note);
}

test "no run, no .op, no MOS: no section" {
    var x: Bed = undefined;
    try x.init(false);
    defer x.deinit();
    const e = &x.b.e;
    try x.openOn(2); // the amplifier: it is no MOS device
    try t.expectEqual(@as(usize, 0), e.form.op.len);
    e.sim.run.?.jobs.state.items[0] = .failed;
    try x.openOn(0);
    try t.expectEqual(@as(usize, 0), e.form.op.len);
    e.sim.run.?.jobs.state.items[0] = .done; // it ends while the form is open
    _ = try frame.step(e, .{}, 3);
    try t.expectEqual(@as(usize, 10), e.form.op.len);
    const path = try std.fmt.allocPrint(x.arena.allocator(), "{s}/0/out.raw", .{
        e.sim.run.?.runner.cfg.dir,
    });
    const a = x.arena.allocator();
    const tran = try std.mem.replaceOwned(u8, a, RAW, "Operating Point", "Transient");
    try std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = path, .data = tran });
    e.sim.runs += 1; // another run, without an operating point
    _ = try frame.step(e, .{}, 4);
    try t.expectEqual(@as(usize, 0), e.form.op.len);
}

test "ngspice: a simulated device's point is in the form" {
    var x: Bed = undefined;
    x.arena = .init(gpa);
    defer x.arena.deinit();
    const files = try sim.fixtures(x.arena.allocator(), "op", &FILES);
    try x.b.init(files, "tb.shbench");
    defer x.b.deinit();
    if (try sim.haveNgspice(&x.b) == null) return error.SkipZigTest;
    try x.b.command("sim.simulate", "");
    try x.b.drive();
    try x.openOn(0);
    const f = &x.b.e.form;
    try t.expectEqualStrings("M1, job 0", f.op_head);
    try t.expectEqualStrings("saturation", x.value("region"));
    try t.expectEqualStrings("900mV", x.value("vgs"));
}
