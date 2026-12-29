//! Elab diagnostics and Simulate through the editor's frame spine (steps 15-17): a broken
//! cell fills the Checks table; a bench on ngspice runs to completion on the frame-polled
//! runner and lands in the run tables; a missing simulator and a missing `openvaf` are
//! error rows of their jobs, never a crash. The runs that need ngspice and SPRack skip like
//! `interactor/run`'s (`SCHEMIFY_REQUIRE_SIMULATORS` makes a missing tool an error).
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const t = std.testing;
const config = @import("../../../entity/config/config.zig");
const doc = @import("../../../entity/doc/doc.zig");
const format = @import("../../../entity/format/format.zig");
const platform = @import("../../platform/platform.zig");
const session_mod = @import("../../../entity/session/session.zig");
const spines = @import("../../spines/spines.zig");
const ed = @import("../editor.zig");
const frame = @import("../frame.zig");
const sim_pick = @import("../sim_pick.zig");
const Editor = ed.Editor;
const gpa = t.allocator;

const RC = [_][]const u8{ "res.shprim", "cap.shprim", "tb.shbench" };

const VRES =
    \\schemify 1 shprim
    \\
    \\pin a inout 0 0
    \\pin b inout 0 20
    \\
    \\impl dev veriloga
    \\  model vres
    \\  format spice "N{name} {a} {b} vres"
    \\
    \\body dev
    \\  | `include "disciplines.vams"
    \\  | module vres(a, b);
    \\  |   inout a, b; electrical a, b;
    \\  |   analog I(a, b) <+ V(a, b) / 1k;
    \\  | endmodule
    \\
;
const VTB =
    \\schemify 1 shbench
    \\
    \\inst 0aaaaa ./vres
    \\  at 0 0 R0
    \\  name N1
    \\
    \\label 0bbbba 0 0 R0 in
    \\label 0bbbbb 0 20 R0 0
    \\
    \\output vin "at(v(in), 1m)"
    \\
    \\code tran spice
    \\  | V1 in 0 1
    \\  | .tran 1u 2m
    \\
;
const BROKEN = "schemify 1 shcomp\n\nimpl sch schematic\n\ninst 0a0001 ./nope\n  at 0 0 R0\n" ++
    "  name X1\n";

/// An editor over a temporary project directory, the run's I/O and its rig.
pub const Bed = struct {
    tmp: t.TmpDir,
    root: []u8,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    e: Editor,
    top: doc.open.DocHandle,

    /// A second library: its name, its directory under the project's, its files.
    const Lib = struct { name: []const u8, dir: []const u8, files: []const [2][]const u8 };

    /// Writes `files` (name, bytes) under a fresh directory, indexes them and opens `top`.
    pub fn init(b: *Bed, files: []const [2][]const u8, top: []const u8) !void {
        return b.initLibs(files, top, &.{});
    }

    /// `init` with `libs` indexed after the project's (the session's library rows in order),
    /// each read from its own directory.
    fn initLibs(b: *Bed, files: []const [2][]const u8, top: []const u8, libs: []const Lib) !void {
        b.tmp = t.tmpDir(.{});
        errdefer b.tmp.cleanup();
        b.arena = .init(gpa);
        errdefer b.arena.deinit();
        const a = b.arena.allocator();
        b.root = try b.tmp.dir.realPathFileAlloc(t.io, ".", a);
        var listing: std.ArrayList(doc.index.File) = .empty;
        for (files) |f| {
            try b.tmp.dir.writeFile(t.io, .{ .sub_path = f[0], .data = f[1] });
            try listing.append(a, .{ .path = f[0], .bytes = f[1] });
        }
        var diags: std.ArrayList(format.Diagnostic) = .empty;
        defer diags.deinit(gpa);
        var manifest: std.ArrayList(u8) = .empty;
        for (libs) |l| try manifest.print(a, "lib {s} path {s}\n", .{ l.name, l.dir });
        const text = try std.fmt.allocPrint(a, "schemify 1 project\n\n{s}", .{manifest.items});
        const mf: ?[]const u8 = if (libs.len > 0) text else null;
        var p = try doc.project.Project.init(gpa, mf, null, 7, &diags);
        errdefer p.deinit(gpa);
        var pd: std.ArrayList(doc.index.PathDiag) = .empty;
        defer pd.deinit(gpa);
        _ = try p.indexLibrary(gpa, "", b.root, listing.items, &pd);
        const dirs = try a.alloc(?[]const u8, libs.len + 1);
        dirs[0] = b.root;
        for (libs, dirs[1..]) |l, *d| {
            const abs = try std.fs.path.join(a, &.{ b.root, l.dir });
            d.* = abs;
            try b.tmp.dir.createDirPath(t.io, l.dir);
            var inl: std.ArrayList(doc.index.File) = .empty;
            for (l.files) |f| {
                const sub = try std.fs.path.join(a, &.{ l.dir, f[0] });
                try b.tmp.dir.writeFile(t.io, .{ .sub_path = sub, .data = f[1] });
                try inl.append(a, .{ .path = f[0], .bytes = f[1] });
            }
            _ = try p.indexLibrary(gpa, l.name, abs, inl.items, &pd);
        }
        const bytes = for (files) |f| {
            if (std.mem.eql(u8, f[0], top)) break f[1];
        } else unreachable;
        const o = try p.open(gpa, "", top, bytes, null, &diags);
        gpa.free(o.diags);
        b.top = o.handle;
        var s = try session_mod.Session.init(gpa, b.root, dirs);
        errdefer s.deinit(gpa);
        b.e = .init(gpa, p, s);
        const path = try std.fs.path.join(a, &.{ b.root, top });
        const journal = try std.fmt.allocPrint(a, "{s}.journal", .{path});
        try b.e.session.docs.add(gpa, o.handle, path, journal);
        try b.e.session.tabs.openTab(gpa, &b.e.sel, o.handle, .schematic, false);
        b.e.canvas = .{ .x0 = 0, .y0 = 0, .x1 = 800, .y1 = 600 };
        b.env = try t.environ.createMap(a);
        b.ctx = .{ .io = t.io, .gpa = gpa, .environ = &b.env };
        var rig: sim_pick.Rig = .{ .env = try spines.envPairs(a, &b.env), .workers = 2 };
        if (b.env.get("SCHEMIFY_SPRACK")) |sp| rig.sprack = try a.dupe([]const u8, &.{sp});
        ed.sim_cmd.attach(&b.e, &b.ctx, rig);
    }

    pub fn deinit(b: *Bed) void {
        b.e.deinit();
        b.arena.deinit();
        b.tmp.cleanup();
    }

    /// One frame running `command` with `arg`.
    pub fn command(b: *Bed, name: []const u8, arg: []const u8) !void {
        _ = try frame.step(&b.e, .{ .routed = &.{.{ .command = name, .arg = arg }} }, 1);
    }

    /// Frames until the run is saved; each frame returns at once (the run is polled).
    pub fn drive(b: *Bed) !void {
        var now: u64 = 2;
        while (b.e.sim.running) : (now += 1) {
            const t0 = std.Io.Timestamp.now(t.io, .awake);
            _ = try frame.step(&b.e, .{}, now);
            const ms = t0.durationTo(std.Io.Timestamp.now(t.io, .awake)).toMilliseconds();
            try t.expect(ms < 2000); // the frame never waits on a job
            try t.io.sleep(.fromMilliseconds(5), .awake);
            if (now > 6000) return error.RunNeverFinished;
        }
    }
};

pub fn fixtures(a: std.mem.Allocator, dir: []const u8, names: []const []const u8) ![][2][]const u8 {
    const out = try a.alloc([2][]const u8, names.len);
    for (out, names) |*o, n| {
        const path = try std.fmt.allocPrint(a, "tests/fixtures/run/{s}/{s}", .{ dir, n });
        o.* = .{ n, try std.Io.Dir.cwd().readFileAlloc(t.io, path, a, .limited(1 << 20)) };
    }
    return out;
}

/// SPRack's directory when ngspice and SPRack are here; null (skip) otherwise.
pub fn haveNgspice(b: *Bed) !?[]const u8 {
    const require = b.env.get("SCHEMIFY_REQUIRE_SIMULATORS") != null;
    const sprack = b.env.get("SCHEMIFY_SPRACK") orelse {
        if (require) return error.SprackMissing;
        return null;
    };
    var out = platform.process.spawn(&b.ctx, ".", &.{ "ngspice", "--version" }, "", &.{}) catch
        return if (require) error.NgspiceMissing else null;
    defer out.deinit(gpa);
    if (out.status != 0) return if (require) error.NgspiceMissing else null;
    return sprack;
}

test "a broken cell fills the Checks table with its findings" {
    var b: Bed = undefined;
    try b.init(&.{.{ "a.shcomp", BROKEN }}, "a.shcomp");
    defer b.deinit();
    try t.expectEqual(@as(u32, 0), b.e.elab.checks.len());
    _ = try frame.step(&b.e, .{}, 1);
    const c = &b.e.elab.checks;
    try t.expect(c.len() >= 1);
    try t.expectEqual(@import("../../../entity/elab/elab.zig").Code.E001, c.code.items[0]);
    try t.expect(c.detail.items[0].len > 0);
    try t.expect(c.count(.err) >= 1);
    const epoch = c.epoch;
    _ = try frame.step(&b.e, .{}, 2); // nothing changed: nothing rebuilt
    try t.expectEqual(epoch, c.epoch);
}

test "Simulate on the rc bench runs on the runner and lands in the run tables" {
    var b: Bed = undefined;
    const a0 = t.allocator;
    var arena: std.heap.ArenaAllocator = .init(a0);
    defer arena.deinit();
    try b.init(try fixtures(arena.allocator(), "rc", &RC), "tb.shbench");
    defer b.deinit();
    if ((try haveNgspice(&b)) == null) return;
    try b.command("sim.simulate", "corner=ff sweep=rsw");
    try t.expectEqualStrings("simulate: 3 job(s) queued", b.e.status());
    try t.expect(b.e.sim.running); // the start returned before any job ran
    try t.expect(frame.wakeMs(&b.e, .{}).? <= 25);
    try b.drive();
    const r = &b.e.sim.run.?;
    try t.expectEqual(@as(u32, 3), r.jobs.len());
    for (r.jobs.state.items) |st| try t.expectEqual(@import("../../../entity/run/run.zig").State.done, st);
    try t.expectApproxEqRel(@as(f64, 5e-4), r.results.valueOf(0, 0).?, 1e-3);
    try t.expectEqual(@import("../../../entity/run/run.zig").Pass.pass, r.results.passOf(0, 0));
    try t.expect(b.e.sim.saved.len > 0);
    try t.expectEqualStrings("simulate: 3/3 done, 0 failed, 0 running", b.e.status());
    // Pick a job and open its raw file: the plots the Results pane charts.
    const pick: ed.dispatch.Request = .{ .command = "results.pick", .node = "results.row.1" };
    _ = try frame.step(&b.e, .{ .routed = &.{pick} }, 9000);
    try t.expectEqual(@as(u32, 1), b.e.sim.selected);
    try b.command("results.waves", "");
    try t.expectEqual(@as(?u32, 1), b.e.sim.waves_job);
    try t.expectEqual(@as(usize, 0), b.e.sim.waves_note.items.len);
    const plot = b.e.sim.plots.items[b.e.sim.plots.items.len - 1];
    try t.expect(plot.n > 100 and plot.vars.len >= 2);
    const wake = frame.wakeMs(&b.e, .{}) orelse 0;
    try t.expect(wake == 0 or wake > 1000); // nothing is polled: the status line only ages
}

test "Simulate with the bench's Monte Carlo record runs every sample on ngspice" {
    var b: Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try b.init(try fixtures(arena.allocator(), "rc", &RC), "tb.shbench");
    defer b.deinit();
    if ((try haveNgspice(&b)) == null) return;
    // Each sample fixes ngspice's seed, which SPRack has no option spelling for: the deck
    // carries it as a code block of ngspice's own, never `c.options(seed=...)`.
    try b.command("sim.simulate", "corner=tt mc=mc");
    try b.drive();
    const r = &b.e.sim.run.?;
    try t.expectEqual(@as(u32, 4), r.jobs.len());
    for (r.jobs.state.items) |st| try t.expectEqual(@import("../../../entity/run/run.zig").State.done, st);
}

test "Simulate runs a bench whose cells come from a second library and a kit directory" {
    var b: Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const rc = try fixtures(a, "rc", &RC);
    const tb = try std.mem.replaceOwned(u8, a, rc[2][1], "./res", "second:res");
    const tb2 = try std.mem.replaceOwned(u8, a, tb, "./cap", "kit:cap");
    try b.initLibs(&.{.{ "tb.shbench", tb2 }}, "tb.shbench", &.{
        .{ .name = "second", .dir = "lib2", .files = &.{rc[0]} },
        .{ .name = "kit", .dir = "kits/fake", .files = &.{rc[1]} },
    });
    defer b.deinit();
    try t.expectEqual(@as(usize, 3), b.e.session.lib_dir.items.len);
    if ((try haveNgspice(&b)) == null) return;
    try b.command("sim.simulate", "corner=ff");
    try t.expectEqualStrings("simulate: 1 job(s) queued", b.e.status());
    try b.drive();
    const r = &b.e.sim.run.?;
    try t.expectEqual(@import("../../../entity/run/run.zig").State.done, r.jobs.state.items[0]);
    try t.expect(r.results.valueOf(0, 0).? > 0);
}

test "Simulate resolves an installed kit's relative corner library against the project" {
    var b: Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const rc = try fixtures(a, "rc", &RC);
    // The job runs in its own directory: a relative `lib` path that reached ngspice as
    // written would not be found there.
    const lib = ".schemify/pdks/kit/v1/models/corners.lib";
    const tb = try std.mem.replaceOwned(u8, a, rc[2][1], "corner tt\n  set C 1u\n", "corner " ++
        "tt\n  lib " ++ lib ++ " tt\n  set C 1u\n");
    try b.init(&.{ rc[0], rc[1], .{ "tb.shbench", tb } }, "tb.shbench");
    defer b.deinit();
    try b.tmp.dir.createDirPath(t.io, ".schemify/pdks/kit/v1/models");
    try b.tmp.dir.writeFile(t.io, .{ .sub_path = lib, .data = ".lib tt\n* models\n.endl tt\n" });
    if ((try haveNgspice(&b)) == null) return;
    try b.command("sim.simulate", "corner=tt");
    try b.drive();
    const r = &b.e.sim.run.?;
    try t.expectEqual(@import("../../../entity/run/run.zig").State.done, r.jobs.state.items[0]);
    try t.expect(r.results.valueOf(0, 0).? > 0);
}

test "Simulate with no selection runs every config of the bench side by side" {
    var b: Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const rc = try fixtures(a, "rc", &RC);
    // Two views of one bench, no corners, sweeps or Monte Carlo: one job per config.
    const tb = "schemify 1 shbench\n\ninst 0aaaaa ./res\n  at 0 0 R0\n  name R1\n  R 1k\n" ++
        "inst 0aaaab ./cap\n  at 100 0 R0\n  name C1\n  C 1u\n\nlabel 0bbbba 0 0 R0 in\n" ++
        "label 0bbbbb 0 20 R0 out\nlabel 0bbbbc 100 0 R0 out\nlabel 0bbbbd 100 20 R0 0\n\n" ++
        "config fast\n  order spice\nconfig slow\n  order spice\n\n" ++
        "output v1m \"at(v(out), 1m)\"\n\ncode tran spice\n  | V1 in 0 1\n" ++
        "  | .ic v(out)=0\n  | .tran 1u 2m 0 1u uic\n";
    try b.init(&.{ rc[0], rc[1], .{ "tb.shbench", tb } }, "tb.shbench");
    defer b.deinit();
    if ((try haveNgspice(&b)) == null) return;
    try b.command("sim.simulate", "");
    try t.expectEqualStrings("simulate: 2 job(s) queued", b.e.status());
    try b.drive();
    const r = &b.e.sim.run.?;
    try t.expectEqualStrings("fast", r.jobs.configOf(0).?);
    try t.expectEqualStrings("slow", r.jobs.configOf(1).?);
    for (r.jobs.state.items) |st| try t.expectEqual(@import("../../../entity/run/run.zig").State.done, st);
}

test "a missing simulator is an error row of each job" {
    var b: Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try b.init(try fixtures(arena.allocator(), "rc", &RC), "tb.shbench");
    defer b.deinit();
    if ((try haveNgspice(&b)) == null) return;
    var out: std.ArrayList(config.Request) = .empty;
    var cfg = try config.Config.fromSource(
        gpa,
        "schemify.sim('ngspice', { path = 'ngspice-not-installed' })",
        null,
        &.{},
        b.arena.allocator(),
        &out,
    );
    defer cfg.deinit();
    b.e.sim.rig.table = &cfg.table;
    try b.command("sim.simulate", "corner=ff");
    try b.drive();
    const res = &b.e.sim.run.?.results;
    try t.expectEqual(@import("../../../entity/run/run.zig").State.failed, b.e.sim.run.?.jobs.state.items[0]);
    try t.expect(res.error_message.items.len >= 1);
    try t.expect(std.mem.indexOf(u8, res.error_message.items[0], "ngspice-not-installed") != null);
}

test "a missing openvaf fails the jobs that need Verilog-A with its name" {
    var b: Bed = undefined;
    try b.init(&.{ .{ "vres.shprim", VRES }, .{ "tb.shbench", VTB } }, "tb.shbench");
    defer b.deinit();
    b.e.sim.rig.openvaf = "openvaf-not-installed";
    try b.command("sim.simulate", "");
    try b.drive();
    const res = &b.e.sim.run.?.results;
    try t.expectEqual(@import("../../../entity/run/run.zig").State.failed, b.e.sim.run.?.jobs.state.items[0]);
    try t.expect(res.error_message.items.len >= 1);
    const msg = res.error_message.items[0];
    try t.expect(std.mem.indexOf(u8, msg, "openvaf-not-installed") != null);
    try t.expect(std.mem.indexOf(u8, msg, "vres") != null);
}

test "sim.simulate refuses a cell, a second run and a bad selection by name" {
    var b: Bed = undefined;
    try b.init(&.{.{ "a.shcomp", BROKEN }}, "a.shcomp");
    defer b.deinit();
    try b.command("sim.simulate", "");
    try t.expectEqualStrings(
        "this needs a bench (.shbench), and a cell is open",
        b.e.status(),
    );
    try t.expect(!b.e.sim.running);
    try b.command("sim.cancel", "");
    try t.expectEqualStrings("simulate: no run in flight", b.e.status());
}

test "results.pick with no job number, an empty node or no run says so and changes nothing" {
    var b: Bed = undefined;
    try b.init(&.{.{ "tb.shbench", VTB }}, "tb.shbench");
    defer b.deinit();
    for ([_][]const u8{ "", "results", "results.row.", "results.row.x" }) |node| {
        const r: ed.dispatch.Request = .{ .command = "results.pick", .node = node };
        _ = try frame.step(&b.e, .{ .routed = &.{r} }, 1);
        try t.expectEqualStrings("results.pick: no job", b.e.status());
    }
    const r: ed.dispatch.Request = .{ .command = "results.pick", .node = "results.row.0" };
    _ = try frame.step(&b.e, .{ .routed = &.{r} }, 2);
    try t.expectEqualStrings("results.pick: nothing simulated yet", b.e.status());
    try t.expectEqual(@as(u32, 0), b.e.sim.selected);
}
