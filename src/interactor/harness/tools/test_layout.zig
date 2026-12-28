//! The layout tools end to end with a fake provider of the capabilities `layout.check` and
//! `layout.view` behind the plugin door, over a fixture GDS placed where the recomputes read it:
//! `layout.drc`, `layout.lvs` and `layout.pex` run as tasks on the provider with an installed
//! program, their answers are kept as evidence and the recompute's verdict over it is the result;
//! the gates follow. `layout.open` asks its provider; with none installed each row says so.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const config = @import("../../../entity/config/config.zig");
const layout = @import("../../layout/layout.zig");
const call = @import("call.zig");
const ports = @import("ports.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");

const DP = "schemify 1 shcomp\n\npin da inout -40 0\npin db inout -40 20\n" ++
    "pin ga inout -40 40\npin gb inout -40 60\npin s inout -40 80\n" ++
    "pin b inout -40 100\n\nimpl sch schematic\n\nport p00001 0 0 R0 da\n" ++
    "port p00002 0 20 R0 db\nport p00003 0 40 R0 ga\nport p00004 0 60 R0 gb\n" ++
    "port p00005 0 80 R0 s\nport p00006 0 100 R0 b\n";

const PROVIDERS =
    \\schemify 1 tools
    \\tool fake.check
    \\  effect spawn
    \\  runs plugin
    \\  long
    \\  provides layout.check
    \\  doc "d"
    \\  example "{}"
    \\tool fake.view
    \\  effect spawn
    \\  runs plugin
    \\  provides layout.view
    \\  doc "d"
    \\  example "{}"
    \\
;

const CLEAN_LVS = "{\"clean\":true,\"mismatches\":[],\"opens\":[],\"property_errors\":false}";

/// A provider behind the plugin door: answers what the test sets, remembers what it was asked.
const Fake = struct {
    /// The next `layout.check` answer, by stage.
    drc: []const u8 = "{\"clean\":true,\"by_rule\":{}}",
    lvs: []const u8 = CLEAN_LVS,
    pex: []const u8 = "",
    view: []const u8 = "{\"opened\":\"x\"}",
    asked: [2][]const u8 = .{ "", "" },
    pending: []const u8 = "",

    fn call(ctx: *anyopaque, a: Allocator, _: u32, _: u32, name: []const u8, args: []const u8) Allocator.Error!platform.Res([]const u8) {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        std.debug.assert(std.mem.eql(u8, name, "fake.view"));
        f.asked[1] = try a.dupe(u8, args);
        return .{ .ok = f.view };
    }

    fn start(ctx: *anyopaque, a: Allocator, _: u32, _: []const u8, args: []const u8) Allocator.Error!platform.Res(u32) {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.asked[0] = try a.dupe(u8, args);
        f.pending = if (std.mem.indexOf(u8, args, "\"stage\":\"lvs\"") != null)
            f.lvs
        else if (std.mem.indexOf(u8, args, "\"stage\":\"pex\"") != null) f.pex else f.drc;
        return .{ .ok = 1 };
    }

    fn poll(ctx: *anyopaque, _: Allocator, _: u32, _: u32) Allocator.Error!?platform.Res([]const u8) {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        return .{ .ok = f.pending };
    }
};

pub const Fx = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    root: []const u8,
    cfg: config.Config,
    dyn: toolcenter.Dynamic,
    fake: Fake,
    h: call.Harness,

    pub fn init(fx: *Fx) !void {
        fx.arena = .init(t.allocator);
        const a = fx.arena.allocator();
        fx.tmp = t.tmpDir(.{});
        fx.root = try fx.tmp.dir.realPathFileAlloc(t.io, ".", a);
        for ([_][]const u8{ ".schemify/tools/flow", "kit/sky130A/libs.tech/magic", "bin" }) |d|
            try fx.tmp.dir.createDirPath(t.io, d);
        // The installed programs: only these may run a check.
        for ([_][]const u8{ "bin/magic", "bin/netgen", "bin/klayout" }) |exe| {
            const f = try fx.tmp.dir.createFile(t.io, exe, .{ .permissions = .fromMode(0o755) });
            f.close(t.io);
        }
        const files = [_][2][]const u8{
            .{ "schemify.project", "schemify 1 project\nset PDK_ROOT kit\nset PDK sky130A\n" },
            .{ "dp.shcomp", DP },
            .{ ".schemify/tools/flow/gates.records", "gates 1\nblock dp dp.shcomp\n" },
            .{ "kit/sky130A/libs.tech/magic/sky130A.magicrc", "SECRETDECK tech\n" },
        };
        for (files) |f| try fx.tmp.dir.writeFile(t.io, .{ .sub_path = f[0], .data = f[1] });
        fx.env = try t.environ.createMap(a);
        try fx.env.put("PATH", try std.fs.path.join(a, &.{ fx.root, "bin" }));
        fx.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &fx.env };
        var reqs: std.ArrayList(config.Request) = .empty;
        fx.cfg = try .fromSource(t.allocator, "", null, &.{}, a, &reqs);
        fx.dyn = .empty;
        _ = (try fx.dyn.add(t.allocator, 7, PROVIDERS, .read)).ok;
        fx.fake = .{};
        fx.h = call.Harness.init(t.allocator, .{
            .root = fx.root,
            .ctx = &fx.ctx,
            .config = &fx.cfg,
            .dyn = &fx.dyn,
            .plugin = .{ .ctx = &fx.fake, .call = Fake.call, .start = Fake.start, .poll = Fake.poll },
        }, .{});
    }

    pub fn deinit(fx: *Fx) void {
        fx.h.deinit();
        fx.cfg.deinit();
        fx.dyn.deinit(t.allocator);
        fx.tmp.cleanup();
        fx.arena.deinit();
    }

    pub fn go(fx: *Fx, tool: []const u8, args: []const u8) !call.Reply {
        const r = try fx.h.call(fx.arena.allocator(), tool, args);
        const text = try r.content(fx.arena.allocator());
        try t.expect(std.mem.indexOf(u8, text, "SECRETDECK") == null);
        return r;
    }

    /// Runs long tool `tool` and ticks until its task settles: the status text.
    pub fn task(fx: *Fx, tool: []const u8, args: []const u8) ![]const u8 {
        const d = (try fx.go(tool, args)).done;
        const at = std.mem.indexOf(u8, d, "\"task\":\"").? + 8;
        const id = d[at .. at + std.mem.indexOfScalar(u8, d[at..], '"').?];
        const q = try std.fmt.allocPrint(fx.arena.allocator(), "{{\"task\":\"{s}\"}}", .{id});
        for (0..2000) |_| {
            try fx.h.tick();
            const s = (try fx.go("task.status", q)).done;
            if (std.mem.indexOf(u8, s, "\"state\":\"running\"") == null) return s;
            t.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
        return error.NeverEnded;
    }

    /// The block's GDS at the path the checks read, as a layout package would draw it.
    pub fn gds(fx: *Fx) !void {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, "tests/fixtures/layout/dp_synth.gds", fx.arena.allocator(), .limited(1 << 20));
        try fx.tmp.dir.createDirPath(t.io, ".schemify/tools/layout/dp");
        try fx.tmp.dir.writeFile(t.io, .{ .sub_path = ".schemify/tools/layout/dp/dp.gds", .data = bytes });
    }
};

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

fn exists(fx: *Fx, rel: []const u8) bool {
    fx.tmp.dir.access(t.io, rel, .{}) catch return false;
    return true;
}

fn gate(fx: *Fx, g: []const u8) ![]const u8 {
    const args = try std.fmt.allocPrint(fx.arena.allocator(), "{{\"block\":\"dp\",\"gate\":\"{s}\"}}", .{g});
    return (try fx.go("gate.check", args)).done;
}

test "a check before the block's GDS exists says so; recompute.labels reads the GDS" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const none = (try fx.go("layout.drc", "{\"block\":\"dp\",\"tool\":null}")).err;
    try t.expect(has(none, "no layout of dp yet: draw its GDS at .schemify/tools/layout/dp/"));
    try fx.gds();
    const labels = (try fx.go("recompute.labels", "{\"block\":\"dp\",\"gate\":\"G4\"}")).done;
    try t.expect(has(labels, "\"verdict\":\"pass\""));
    try t.expect(has((try fx.go("gate.status", "{}")).done, "\"burn_down\":0,"));
    // No core row draws a layout: generation is no capability.
    try t.expect(fx.h.ports.dyn.?.provider("layout.generate") == null);
}

test "a check runs only on an installed program, never a default" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.gds();
    const named = (try fx.go("layout.drc", "{\"block\":\"dp\",\"tool\":\"calibre\"}")).err;
    try t.expect(has(named, "layout.drc: calibre is not installed: install a drc program"));
    try fx.env.put("PATH", "/nonexistent");
    const bare = (try fx.go("layout.drc", "{\"block\":\"dp\",\"tool\":null}")).err;
    try t.expect(has(bare, "a program for it is not installed"));
    try t.expectEqualStrings("", fx.fake.asked[0]); // the provider was never asked
}

test "a layout row with no provider installed says what to turn on" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.gds();
    fx.h.ports.dyn = null;
    try t.expect(has((try fx.go("layout.drc", "{\"block\":\"dp\",\"tool\":null}")).err, "no package provides layout.check"));
    try t.expect(has((try fx.go("layout.open", "{\"block\":\"dp\",\"net\":null}")).err, "no package provides layout.view"));
}

test "a provider's DRC answer is kept as evidence; clean passes the gate, violations fail it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.gds();
    fx.fake.drc = "{\"clean\":true,\"by_rule\":{}}";
    const clean = try fx.task("layout.drc", "{\"block\":\"dp\",\"tool\":\"magic\"}");
    try t.expect(has(clean, "\"verdict\":\"pass\""));
    try t.expect(has(fx.fake.asked[0], "\"tool\":\"magic\",\"stage\":\"drc\",\"layout\":\".schemify/tools/layout/dp/dp.gds\""));
    try t.expect(has(fx.fake.asked[0], "\"top\":\"dp\"") and has(fx.fake.asked[0], "\"pdk\":\"sky130A\""));
    try t.expect(has(fx.fake.asked[0], "\"kit_dir\":\"") and has(fx.fake.asked[0], "kit/sky130A\""));
    try t.expect(exists(&fx, ".schemify/tools/drc/dp/result.json"));
    try t.expect(has(try gate(&fx, "G3"), "\"verdict\":\"green\""));
    fx.fake.drc = "{\"clean\":false,\"by_rule\":{\"met1.2\":2,\"met1.1\":1},\"markers_total\":3}";
    const dirty = try fx.task("layout.drc", "{\"block\":\"dp\",\"tool\":null}");
    try t.expect(has(dirty, "\"verdict\":\"fail\"") and has(dirty, "met1.2: 2 violations"));
    try t.expect(has(try gate(&fx, "G3"), "\"verdict\":\"red\""));
    fx.fake.drc = "{\"clean\":null,\"why\":\"magic is not on PATH\"}";
    const none = try fx.task("layout.drc", "{\"block\":\"dp\",\"tool\":null}");
    try t.expect(has(none, "no verdict: magic is not on PATH"));
    const rep = (try fx.go("layout.report", "{\"block\":\"dp\",\"check\":\"drc\",\"limit\":null}")).done;
    try t.expect(has(rep, "\"verdict\":\"open\""));
}

test "the person's program rows reach the provider: a path of their own, an ssh host" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.gds();
    const a = fx.arena.allocator();
    try fx.cfg.table.hosts.append(a, .{
        .kind = .magic,
        .host = "eda-box",
        .sim = .{ .path = "/opt/magic/bin/magic" },
    });
    fx.fake.drc = "{\"clean\":true,\"by_rule\":{}}";
    _ = try fx.task("layout.drc", "{\"block\":\"dp\",\"tool\":null}");
    try t.expect(has(fx.fake.asked[0], "\"magic\":{\"path\":\"/opt/magic/bin/magic\",\"host\":\"eda-box\",\"args\":{}}"));
}

test "LVS writes the cell's netlist; a match is green, mismatches turn the gate red" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.gds();
    const ok = try fx.task("layout.lvs", "{\"block\":\"dp\"}");
    try t.expect(has(ok, "\"verdict\":\"pass\""));
    try t.expect(has(fx.fake.asked[0], "\"stage\":\"lvs\"") and has(fx.fake.asked[0], "\"tool\":\"klayout\""));
    try t.expect(has(fx.fake.asked[0], "\"netlist\":\".schemify/tools/lvs/dp/work/dp.schematic.spice\""));
    try t.expect(has(try gate(&fx, "G4"), "\"verdict\":\"green\""));
    const net = ".schemify/tools/lvs/dp/work/dp.schematic.spice";
    const cdl = try fx.tmp.dir.readFileAlloc(t.io, net, fx.arena.allocator(), .limited(1 << 20));
    try t.expect(std.ascii.findIgnoreCase(cdl, ".subckt dp") != null);
    // A cell saved after LVS started: the result is of another schematic.
    const later = std.Io.Timestamp.now(t.io, .real).nanoseconds + 60 * std.time.ns_per_s;
    try fx.tmp.dir.setTimestamps(t.io, "dp.shcomp", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = later } } });
    const old = (try fx.go("recompute.lvs", "{\"block\":\"dp\",\"gate\":\"G4\"}")).done;
    try t.expect(has(old, "\"verdict\":\"open\"") and has(old, "run layout.lvs again"));
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "dp.shcomp", .data = DP });
    // What the check did not report is open, never a pass.
    fx.fake.lvs = "{\"clean\":true,\"mismatches\":[]}";
    const partial = try fx.task("layout.lvs", "{\"block\":\"dp\"}");
    try t.expect(has(partial, "\"verdict\":\"open\"") and has(partial, "property_errors") and has(partial, "open nets"));
    fx.fake.lvs = "{\"clean\":false,\"mismatches\":[\"Net: da | (no matching net)\"," ++
        "\"Instance: M1 | (no matching instance)\"],\"opens\":[\"db\"],\"property_errors\":false}";
    const bad = try fx.task("layout.lvs", "{\"block\":\"dp\"}");
    try t.expect(has(bad, "\"verdict\":\"fail\"") and has(bad, "no matching net"));
    try t.expect(has(try gate(&fx, "G4"), "\"verdict\":\"red\""));
    const rep = (try fx.go("layout.report", "{\"block\":\"dp\",\"check\":\"lvs\",\"limit\":null}")).done;
    try t.expect(has(rep, "\"nets\":[\"da\"]") and has(rep, "\"devices\":[\"M1\"]"));
    // With no net named the viewer gets the last LVS run's, and their markers.
    _ = (try fx.go("layout.open", "{\"block\":\"dp\",\"net\":null}")).done;
    try t.expect(has(fx.fake.asked[1], "\"nets\":[\"da\",\"db\"]"));
    try t.expect(has(fx.fake.asked[1], "\"markers\":\".schemify/tools/layout/dp/markers.lyrdb\""));
}

test "a layout redrawn while its check runs: the answer is of the old GDS" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.gds();
    _ = (try fx.go("layout.drc", "{\"block\":\"dp\",\"tool\":null}")).done;
    const other = try std.Io.Dir.cwd().readFileAlloc(t.io, "tests/fixtures/layout/dp_sky130.gds", fx.arena.allocator(), .limited(1 << 20));
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = ".schemify/tools/layout/dp/dp.gds", .data = other });
    for (0..10) |_| try fx.h.tick();
    try t.expect(exists(&fx, ".schemify/tools/drc/dp/result.json"));
    const r = (try fx.go("recompute.drc", "{\"block\":\"dp\",\"gate\":\"G3\"}")).done;
    try t.expect(has(r, "\"verdict\":\"open\"") and has(r, "run the check on the exported file"));
}

test "layout.report gives as many rules as asked; layout.tools lists programs and decks" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.gds();
    const a = fx.arena.allocator();
    var rules: std.ArrayList(u8) = .empty;
    for (0..200) |i| try rules.print(a, "{s}\"r{d:0>3}\":1", .{ if (i > 0) "," else "", i });
    fx.fake.drc = try std.fmt.allocPrint(a, "{{\"clean\":false,\"by_rule\":{{{s}}}}}", .{rules.items});
    _ = try fx.task("layout.drc", "{\"block\":\"dp\",\"tool\":null}");
    for ([_]usize{ 3, 150 }) |n| {
        const q = try std.fmt.allocPrint(a, "{{\"block\":\"dp\",\"check\":\"drc\",\"limit\":{d}}}", .{n});
        const rep = (try fx.go("layout.report", q)).done;
        try t.expectEqual(n, std.mem.count(u8, rep, "{\"rule\":"));
    }
    const tools = (try fx.go("layout.tools", "{}")).done;
    try t.expect(has(tools, "{\"check\":\"drc\",\"runs\":\"magic\",\"programs\":[{\"program\":\"klayout\",\"found\":true}"));
    try t.expect(has(tools, "\"deck\":null"));
}

test "a licensed checker takes the one seat: another block's waits" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.gds();
    const f = try fx.tmp.dir.createFile(t.io, "bin/calibre", .{ .permissions = .fromMode(0o755) });
    f.close(t.io);
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "eq.shcomp", .data = DP });
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = ".schemify/tools/flow/gates.records", .data = "gates 1\nblock dp dp.shcomp\nblock eq eq.shcomp\n" });
    try fx.tmp.dir.createDirPath(t.io, ".schemify/tools/layout/eq");
    const bytes = try fx.tmp.dir.readFileAlloc(t.io, ".schemify/tools/layout/dp/dp.gds", fx.arena.allocator(), .limited(1 << 20));
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = ".schemify/tools/layout/eq/eq.gds", .data = bytes });
    _ = (try fx.go("layout.drc", "{\"block\":\"dp\",\"tool\":\"calibre\"}")).done;
    try t.expect(has((try fx.go("layout.drc", "{\"block\":\"eq\",\"tool\":\"calibre\"}")).err, "licence seat"));
    _ = (try fx.go("layout.drc", "{\"block\":\"eq\",\"tool\":\"magic\"}")).done;
}

test "a pex needs coupling cards and a capacitance-only reference without any" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.gds();
    fx.fake.pex = "{\"clean\":null,\"caps\":{\"coupling\":2,\"ground\":3,\"coupling_f\":3e-15," ++
        "\"ground_f\":1e-14},\"conly_caps\":{\"coupling\":0,\"ground\":1,\"coupling_f\":0,\"ground_f\":2e-14}}";
    const ok = try fx.task("layout.pex", "{\"block\":\"dp\"}");
    try t.expect(has(ok, "\"verdict\":\"pass\"") and has(ok, "\"coupling_cards\":2"));
    fx.fake.pex = "{\"clean\":null,\"caps\":{\"coupling\":0,\"ground\":3,\"coupling_f\":0,\"ground_f\":1e-14}," ++
        "\"conly_caps\":{\"coupling\":0,\"ground\":1,\"coupling_f\":0,\"ground_f\":2e-14}}";
    try t.expect(has(try fx.task("layout.pex", "{\"block\":\"dp\"}"), "no coupling cards"));
}

/// A stage door that keeps what it was given.
const Stage = struct {
    paths: std.ArrayList([]const u8) = .empty,
    ops: std.ArrayList([]const u8) = .empty,
    a: Allocator,

    fn port(s: *Stage) ports.Stage {
        return .{ .ctx = s, .run = run, .text = text };
    }

    fn run(
        ctx: *anyopaque,
        cell: []const u8,
        ops: []const u8,
        _: []const u8,
    ) Allocator.Error!?[]const u8 {
        const s: *Stage = @ptrCast(@alignCast(ctx));
        try s.paths.append(s.a, try s.a.dupe(u8, cell));
        try s.ops.append(s.a, try s.a.dupe(u8, ops));
        return null;
    }

    fn text(_: *anyopaque, _: Allocator, _: []const u8) Allocator.Error!?[]const u8 {
        return null;
    }
};

const PEX = "{\"block\":\"dp\",\"annotate\":\"yes\"}";
const EXTRACTED = "{\"clean\":null,\"netlist\":\".schemify/tools/pex/dp/dp.spice\"," ++
    "\"caps\":{\"coupling\":2,\"ground\":3,\"coupling_f\":3e-15,\"ground_f\":1e-14}," ++
    "\"conly_caps\":{\"coupling\":0,\"ground\":1,\"coupling_f\":0,\"ground_f\":2e-14}}";

test "layout.pex with annotate stages the extraction for the person, never commits it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.gds();
    try fx.tmp.dir.createDirPath(t.io, ".schemify/tools/pex/dp");
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = ".schemify/tools/pex/dp/dp.spice", .data = "* " ++
        "extracted\n.subckt dp da db ga gb s b\nC1 da db 1f\nC2 ga gb 1f\n.ends\n" });
    fx.fake.pex = EXTRACTED;
    try t.expect(has((try fx.go("layout.pex", PEX)).err, "staging needs the editor"));
    var stage: Stage = .{ .a = fx.arena.allocator() };
    fx.h.ports.stage = stage.port();
    // What a rule keeps from edit.stage is kept from this too.
    for ([_][]const u8{ "deny edit.stage\n", "ask edit.stage\n" }) |rule| {
        fx.h.policy.user = rule;
        try t.expect(has((try fx.go("layout.pex", PEX)).err, "a rule keeps edit.stage from you"));
    }
    // A rule set while the extraction runs counts when it would be staged.
    fx.h.policy.user = "";
    _ = (try fx.go("layout.pex", PEX)).done;
    fx.h.policy.user = "deny edit.stage\n";
    for (0..10) |_| try fx.h.tick();
    try t.expectEqual(@as(usize, 0), stage.paths.items.len);
    fx.h.policy.user = "";
    const a = fx.arena.allocator();
    const before = try fx.tmp.dir.readFileAlloc(t.io, "dp.shcomp", a, .limited(1 << 16));
    const ok = try fx.task("layout.pex", PEX);
    try t.expect(has(ok, "\"verdict\":\"pass\""));
    try t.expect(has(ok, "\"annotate\":{\"staged\":[\"dp.shcomp\"]}"));
    try t.expectEqual(@as(usize, 1), stage.paths.items.len);
    try t.expect(has(stage.ops.items[0], "pex"));
    const after = try fx.tmp.dir.readFileAlloc(t.io, "dp.shcomp", a, .limited(1 << 16));
    try t.expectEqualStrings(before, after); // the file is the person's to change
    // Without annotate nothing is staged; an extraction that does not pass is not either.
    _ = try fx.task("layout.pex", "{\"block\":\"dp\"}");
    fx.fake.pex = "{\"clean\":null,\"caps\":{\"coupling\":0,\"ground\":3," ++
        "\"coupling_f\":0,\"ground_f\":1e-14}}";
    const bad = try fx.task("layout.pex", PEX);
    try t.expect(has(bad, "\"annotate\":{\"staged\":[],\"why\":\"the extraction did not pass"));
    try t.expectEqual(@as(usize, 1), stage.paths.items.len);
    // The command itself stays the person's.
    const own = (try fx.go("commands.run", "{\"name\":\"layout.annotate\",\"arg\":null}")).err;
    try t.expect(has(own, "denied: layout.annotate"));
}

test "layout.open asks the viewer's provider with the block's GDS" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try t.expect(has((try fx.go("layout.open", "{\"block\":\"dp\",\"net\":null}")).err, "no layout of dp yet"));
    try fx.gds();
    const o = (try fx.go("layout.open", "{\"block\":\"dp\",\"net\":\"da\"}")).done;
    try t.expect(has(o, "\"opened\""));
    try t.expect(has(fx.fake.asked[1], "\"layout\":\".schemify/tools/layout/dp/dp.gds\"") and
        has(fx.fake.asked[1], "\"nets\":[\"da\"]"));
    try t.expect(has(fx.fake.asked[1], "\"pdk\":\"sky130A\""));
}

test "pdk.info names the layout programs the kit has files for, never their text" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.writeFile(t.io, .{
        .sub_path = "schemify.project",
        .data = "schemify 1 project\nset PDK_ROOT kit\nset PDK sky130A\n\nlib tech map tech.map\n",
    });
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "tech.map", .data = "schemify 1 techmap\n" ++
        "  pdk sky130\n\nclass nmos core\n  cell dev:nmos\n" });
    const r = (try fx.go("pdk.info", "{}")).done;
    try t.expect(has(r, "\"decks\":[\"magic\"]"));
}

test "layout.drc rows say where: at most five boxes a rule, um, the count beside them" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.gds();
    const a = fx.arena.allocator();
    var marks: std.ArrayList(u8) = .empty;
    for (0..7) |i| try marks.print(a, "{{\"rule\":\"met1.2\",\"layer\":\"met1\"," ++
        "\"box_nm\":[{d},0,{d},140]}},", .{ 1000 * i, 1000 * i + 150 });
    fx.fake.drc = try std.fmt.allocPrint(a, "{{\"clean\":false,\"by_rule\":{{\"met1.2\":7," ++
        "\"m2.1\":1}},\"markers_total\":8,\"markers\":[{s}{{\"rule\":\"none\"," ++
        "\"box_nm\":[0,0,1,1]}},{{\"rule\":\"m2.1\",\"box_nm\":[1]}},7]}}", .{marks.items});
    const r = try fx.task("layout.drc", "{\"block\":\"dp\",\"tool\":null}");
    try t.expect(has(r, "\"verdict\":\"fail\"") and has(r, "\"violations\":8"));
    const row = "{\"rule\":\"met1.2\",\"count\":7,\"at\":[[0,0,0.15,0.14],[1,0,1.15,0.14]," ++
        "[2,0,2.15,0.14],[3,0,3.15,0.14],[4,0,4.15,0.14]]}";
    try t.expect(has(r, row));
    // A rule without a marker (or with a bad one) still has its row and its count.
    try t.expect(has(r, "{\"rule\":\"m2.1\",\"count\":1,\"at\":[]}"));
    try t.expect(has(r, "\"at_unit\":\"um\""));
    const q = "{\"block\":\"dp\",\"check\":\"drc\",\"limit\":null}";
    const rep = (try fx.go("layout.report", q)).done;
    try t.expect(has(rep, row));
}

test "layout.lvs rows name both sides of each mismatch" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.gds();
    fx.fake.lvs = "{\"clean\":false,\"mismatches\":[\"Net: da | (no matching net)\"," ++
        "\"(no matching instance)      |Instance: M1:nfet\"," ++
        "\"Net: x1/y      |Net: out\"," ++
        "\"Number of nets: 8 **Mismatch**   |Number of nets: 7 **Mismatch**\"," ++
        "\"ERROR : Netlists don't match\"],\"opens\":[],\"property_errors\":false}";
    const r = try fx.task("layout.lvs", "{\"block\":\"dp\"}");
    for ([_][]const u8{
        "{\"kind\":\"net\",\"layout\":\"da\",\"schematic\":null}",
        "{\"kind\":\"device\",\"layout\":null,\"schematic\":\"M1:nfet\"}",
        "{\"kind\":\"net\",\"layout\":\"x1/y\",\"schematic\":\"out\"}",
        "{\"kind\":\"nets\",\"layout\":\"8\",\"schematic\":\"7\"}",
        "{\"kind\":\"text\",\"layout\":null,\"schematic\":null," ++
            "\"text\":\"ERROR : Netlists don't match\"}",
    }) |row| try t.expect(has(r, row));
    try t.expect(has(r, "\"property_errors\":false") and has(r, "\"match\":false"));
}

test "layout.pex gives the nets with most capacitance and the pairs that couple most" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.gds();
    try fx.tmp.dir.createDirPath(t.io, ".schemify/tools/pex/dp");
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = ".schemify/tools/pex/dp/dp.spice", .data = "* " ++
        "extracted\n.subckt dp da db ga gb s b\nC1 da db 6f\nC2 da.n1 ga 1f\nC3 da VSUBS 3f\n" ++
        "C4 da.t0 da.n1 9f\nC5 db 0 2f\nR1 da.t0 da.n1 4\n.ends\n" });
    fx.fake.pex = EXTRACTED;
    const r = try fx.task("layout.pex", "{\"block\":\"dp\"}");
    try t.expect(has(r, "\"verdict\":\"pass\""));
    // da: 6 + 1 to other nets and 3 to the substrate; a net's own nodes are not a pair.
    try t.expect(has(r, "{\"net\":\"da\",\"ff\":10,\"coupling_pct\":70}"));
    try t.expect(has(r, "{\"net\":\"db\",\"ff\":8,\"coupling_pct\":75}"));
    try t.expect(has(r, "{\"a\":\"da\",\"b\":\"db\",\"ff\":6,\"a_pct\":60,\"b_pct\":75}"));
    try t.expect(has(r, "{\"a\":\"da\",\"b\":\"ga\",\"ff\":1,\"a_pct\":10,\"b_pct\":100}"));
    try t.expect(std.mem.indexOf(u8, r, "\"a\":\"da\",\"b\":\"db\"").? <
        std.mem.indexOf(u8, r, "\"a\":\"da\",\"b\":\"ga\"").?);
}

test "a layout drawn over a foundry cell fails DRC, whatever the deck says" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.gds();
    const a = fx.arena.allocator();
    // The kit has the cell `stdinv`; the block places it at (10000, 0) and draws poly through it.
    try fx.tmp.dir.createDirPath(t.io, "kit/sky130A/libs.ref/sc/maglef");
    const listed = "kit/sky130A/libs.ref/sc/maglef/stdinv.mag";
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = listed, .data = "SECRETDECK" });
    const at = ".schemify/tools/layout/dp/dp.gds";
    const clean = "{\"clean\":true,\"by_rule\":{}}";
    for ([_]bool{ true, false }) |crosses| {
        const from = if (crosses) "foundry_over.gds" else "foundry_clear.gds";
        const path = try std.fs.path.join(a, &.{ "tests/fixtures/layout", from });
        const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, path, a, .limited(1 << 20));
        try fx.tmp.dir.writeFile(t.io, .{ .sub_path = at, .data = bytes });
        fx.fake.drc = clean;
        const r = try fx.task("layout.drc", "{\"block\":\"dp\",\"tool\":null}");
        try t.expectEqual(crosses, has(r, "\"verdict\":\"fail\""));
        const row = "{\"rule\":\"drawn over foundry cell stdinv\",\"count\":1," ++
            "\"at\":[[10.35,0.4,10.5,0.6]]}";
        try t.expectEqual(crosses, has(r, row));
        try t.expect(has(r, "\"foundry_checked\":true"));
        try t.expectEqual(!crosses, has(try gate(&fx, "G3"), "\"verdict\":\"green\""));
        const read = (try fx.go("layout.read", "{\"block\":\"dp\"}")).done;
        try t.expectEqual(crosses, has(read, "\"over_foundry\":[{\"cell\":\"stdinv\""));
    }
    // A provider never says this itself: an answer with the core's member is no check result.
    try fx.gds();
    const unlisted = "kit/sky130A/libs.ref";
    try fx.tmp.dir.rename(unlisted, fx.tmp.dir, "kit/sky130A/gone", t.io);
    const blind = try fx.task("layout.drc", "{\"block\":\"dp\",\"tool\":null}");
    try t.expect(has(blind, "\"verdict\":\"pass\",") and has(blind, "\"foundry_checked\":false"));
    fx.fake.drc = "{\"clean\":true,\"by_rule\":{},\"over_foundry\":[]}";
    const own = try fx.task("layout.drc", "{\"block\":\"dp\",\"tool\":null}");
    try t.expect(has(own, "no check result"));
}

test "layout.image draws the block's own shapes, never what is inside a kit's cell" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    const ask = "{\"block\":\"dp\",\"width\":400,\"height\":300}";
    try t.expect(has((try fx.go("layout.image", ask)).err, "no layout of dp yet"));
    try fx.gds();
    const at = ".schemify/tools/layout/dp/dp.gds";
    const path = "tests/fixtures/layout/foundry_over.gds";
    const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, path, a, .limited(1 << 20));
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = at, .data = bytes });
    // A kit that does not list its cells: nothing is drawn.
    const blind = (try fx.go("layout.image", ask)).err;
    try t.expect(has(blind, "never shown") and fx.h.pictures.items.len == 0);
    try fx.tmp.dir.createDirPath(t.io, "kit/sky130A/libs.ref/sc/maglef");
    const listed = "kit/sky130A/libs.ref/sc/maglef/other.mag";
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = listed, .data = "SECRETDECK" });
    const all = try lit(&fx, ask);
    const shipped = "kit/sky130A/libs.ref/sc/maglef/stdinv.mag";
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = shipped, .data = "SECRETDECK" });
    const own = try lit(&fx, ask);
    try t.expect(own != all and own > 0);
    try t.expectEqual(@as(usize, 1), fx.h.pictures.items.len);
}

/// The lit pixels of the picture `layout.image` saved.
fn lit(fx: *Fx, ask: []const u8) !usize {
    const a = fx.arena.allocator();
    const r = (try fx.go("layout.image", ask)).done;
    try t.expect(has(r, "\"path\":\".schemify/images/layout-dp-gds.png\""));
    try t.expect(has(r, "\"width\":400,\"height\":300"));
    try t.expect(!has(r, "SECRET"));
    const at = ".schemify/images/layout-dp-gds.png";
    const png = try fx.tmp.dir.readFileAlloc(t.io, at, a, .limited(1 << 22));
    const px = try @import("../../../presenter/raster/raster.zig").reader.decodeForTest(a, png);
    var n: usize = 0;
    for (0..px.len / 4) |i| n += @intFromBool(px[i * 4] | px[i * 4 + 1] | px[i * 4 + 2] != 0);
    return n;
}

test "a provider's names lose hidden characters and length; its netlist path stays in the project" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.gds();
    const a = fx.arena.allocator();
    const long: [2000]u8 = @splat('r');
    fx.fake.drc = try std.fmt.allocPrint(a, "{{\"clean\":false," ++
        "\"by_rule\":{{\"m\u{202e}1\u{200b}.1\":1,\"{s}\":2}}}}", .{&long});
    const r = try fx.task("layout.drc", "{\"block\":\"dp\",\"tool\":null}");
    try t.expect(has(r, "{\"rule\":\"m1.1\",\"count\":1") and !has(r, "\u{202e}"));
    try t.expect(!has(r, long[0..300]));
    for ([_][]const u8{ "/etc/x.spice", "../x.spice", "kit/sky130A/x.spice" }) |path| {
        try fx.tmp.dir.createDirPath(t.io, "kit/sky130A");
        fx.fake.pex = try std.fmt.allocPrint(a, "{{\"clean\":null,\"netlist\":\"{s}\",\"caps\":" ++
            "{{\"coupling\":2,\"ground\":3,\"coupling_f\":1e999,\"ground_f\":1e-14}}}}", .{path});
        const p = try fx.task("layout.pex", "{\"block\":\"dp\"}");
        try t.expect(has(p, "\"pairs\":[]") and has(p, "\"coupling_ff\":0"));
    }
}
