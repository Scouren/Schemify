//! Runs and reads of what the agent staged (harness plan T1, F2, T11), through the tool door over
//! a real editor: a width staged and simulated without an Accept, the person's unsaved edits,
//! stages that stand on stages, a duplicate run answered from its record. The circuit is a
//! five-transistor OTA; the operating points need `ngspice` and SPRack and skip without them.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const doc = @import("../../../entity/doc/doc.zig");
const editor = @import("../../commands/editor.zig");
const call = @import("call.zig");
const jobs = @import("test_jobs.zig");
const editor_stage = @import("editor_stage.zig");
const drive = @import("../eval/drive.zig");
const has = jobs.has;

fn mos(comptime kind: []const u8) []const u8 {
    return "schemify 1 shprim\n\npin d inout 0 0\npin g in 0 20\npin s inout 0 40\n" ++
        "pin b inout 0 60\n\nparam W 1\n\nimpl spice spice\n" ++
        "  format spice \"M{name} {d} {g} {s} {b} " ++ kind ++ "ch w={W}u l=1u\"\n";
}

/// A device and the labels on its pins.
fn device(
    comptime x: u32,
    comptime name: []const u8,
    comptime cell: []const u8,
    comptime w: []const u8,
) []const u8 {
    const f = "inst 0000{d:0>2} {s}\n  at {d} 0 R0\n  name {s}\n  W {s}\n";
    return std.fmt.comptimePrint(f, .{ x, cell, 200 * x, name, w });
}

fn labels(comptime x: u32, comptime nets: [4][]const u8) []const u8 {
    comptime var out: []const u8 = "";
    const f = "label 1{d:0>2}00{d} {d} {d} R0 {s}\n";
    inline for (nets, 0..) |n, k| {
        out = out ++ std.fmt.comptimePrint(f, .{ x, k, 200 * x, 20 * k, n });
    }
    return out;
}

pub const OTA = "schemify 1 shcomp\n\npin INP in -80 -20\npin INN in -80 20\npin OUT out 80 0\n" ++
    "pin IBIAS in -80 40\npin VDD inout 0 -60\npin VSS inout 0 60\n\nimpl sch schematic\n\n" ++
    device(1, "M1", "./nmos", "2") ++ device(2, "M2", "./nmos", "2") ++
    device(3, "M3", "./pmos", "4") ++ device(4, "M4", "./pmos", "4") ++
    device(5, "M5", "./nmos", "2") ++ device(6, "M6", "./nmos", "2") ++ "\n" ++
    labels(1, .{ "mir", "INP", "tail", "VSS" }) ++ labels(2, .{ "OUT", "INN", "tail", "VSS" }) ++
    labels(3, .{ "mir", "mir", "VDD", "VDD" }) ++ labels(4, .{ "OUT", "mir", "VDD", "VDD" }) ++
    labels(5, .{ "tail", "IBIAS", "VSS", "VSS" }) ++
    labels(6, .{ "IBIAS", "IBIAS", "VSS", "VSS" }) ++ "\n" ++
    "port 200001 -400 -200 R0 INP\nport 200002 -400 -140 R0 INN\nport 200003 -400 -80 R0 OUT\n" ++
    "port 200004 -400 -20 R0 IBIAS\nport 200005 -400 40 R0 VDD\nport 200006 -400 100 R0 VSS\n";

pub const TB = "schemify 1 shbench\n\ninst 000001 ./ota\n  at 0 0 R0\n  name XOTA\n\n" ++
    "label 100001 -80 -20 R0 inp\nlabel 100002 -80 20 R0 out\nlabel 100003 80 0 R0 out\n" ++
    "label 100004 -80 40 R0 ib\nlabel 100005 0 -60 R0 vdd\nlabel 100006 0 60 R0 0\n\n" ++
    "var VCM 0.9\n\noutput itail \"op(\\\"XOTA/M5\\\", id)\"\n\n" ++
    "code op spice\n  | VDD vdd 0 1.8\n  | VIN inp 0 {VCM}\n  | IB vdd ib 10u\n" ++
    "  | .model nch nmos level=1 vto=0.4 kp=200u lambda=0.01\n" ++
    "  | .model pch pmos level=1 vto=-0.4 kp=80u lambda=0.01\n  | .op\n";

/// The OTA's project, a harness over it and an editor with nothing open.
pub const Fx = struct {
    j: jobs.Fx,
    e: editor.Editor,
    reqs: editor.apply.Reqs,
    stage: editor_stage.EditorStage(editor),

    pub fn init(f: *Fx) !void {
        try f.j.init("1.0", jobs.GAIN_SIM);
        for ([_][2][]const u8{
            .{ "nmos.shprim", comptime mos("n") }, .{ "pmos.shprim", comptime mos("p") },
            .{ "ota.shcomp", comptime OTA },       .{ "ota_tb.shbench", TB },
        }) |x| try f.j.tmp.dir.writeFile(t.io, .{ .sub_path = x[0], .data = x[1] });
        f.e = try drive.openEditor(f.j.root);
        f.reqs = .empty;
        f.stage = .{ .e = &f.e, .reqs = &f.reqs, .root = f.j.root, .io = t.io };
        f.j.h.ports.stage = f.stage.port();
        f.j.h.ports.sim.?.command = .{};
    }

    pub fn deinit(f: *Fx) void {
        f.j.deinit();
        f.reqs.deinit(t.allocator);
        f.e.deinit();
    }

    pub fn arena(f: *Fx) Allocator {
        return f.j.arena.allocator();
    }

    /// A call that must succeed; its refusal is shown.
    pub fn ok(f: *Fx, tool: []const u8, args: []const u8) ![]const u8 {
        const r = try f.j.go(tool, args);
        if (r != .done) std.debug.print("{s} {s}: {s}\n", .{ tool, args, r.err });
        if (r != .done) return error.TestUnexpectedResult;
        return r.done;
    }

    pub fn err(f: *Fx, tool: []const u8, args: []const u8) ![]const u8 {
        const r = try f.j.go(tool, args);
        if (r != .err) std.debug.print("{s} {s}: {s}\n", .{ tool, args, r.done });
        if (r != .err) return error.TestUnexpectedResult;
        return r.err;
    }

    /// Starts `tool` and waits for its task.
    pub fn run(f: *Fx, tool: []const u8, args: []const u8) ![]const u8 {
        const d = try f.ok(tool, args);
        return f.j.wait(jobs.taskOf(.{ .done = d }));
    }

    /// Stages width `w` of device `name` of the OTA.
    pub fn width(f: *Fx, name: []const u8, w: []const u8) ![]const u8 {
        const a = f.arena();
        const d = if (name[1] == '5') "tail" else "IBIAS";
        const text = "{{\"cell\":\"ota.shcomp\",\"set\":[\"{s} ./nmos d={s} g=IBIAS s=VSS b=VSS " ++
            "/ W={s}\"],\"label\":\"size\"}}";
        return f.ok("netlist.stage", try std.fmt.allocPrint(a, text, .{ name, d, w }));
    }

    /// Stages one record op of the bench.
    pub fn record(f: *Fx, op: []const u8) !void {
        const text = "{{\"path\":\"ota_tb.shbench\",\"ops\":\"{s}\",\"label\":\"r\"}}";
        _ = try f.ok("edit.stage", try std.fmt.allocPrint(f.arena(), text, .{op}));
    }

    /// The drain current of `XOTA/M5` as waves.op says it.
    pub fn tail(f: *Fx) !f64 {
        const d = try f.ok("waves.op", "{\"bench\":\"ota_tb.shbench\",\"devices\":[\"XOTA/M5\"]}");
        const key = "\"inst\":\"XOTA/M5\",\"id\":";
        const at = std.mem.indexOf(u8, d, key) orelse return error.NoDevice;
        const from = at + key.len;
        const end = std.mem.indexOfScalarPos(u8, d, from, ',').?;
        return std.fmt.parseFloat(f64, d[from..end]);
    }

    pub fn file(f: *Fx, name: []const u8) ![]const u8 {
        return f.j.tmp.dir.readFileAlloc(t.io, name, f.arena(), .limited(1 << 20));
    }

    /// The open document `name`.
    pub fn handle(f: *Fx, name: []const u8) !doc.open.DocHandle {
        const path = try std.fs.path.join(f.arena(), &.{ f.j.root, name });
        return f.e.session.docs.handleOf(&f.e.project, path).?;
    }

    pub fn request(f: *Fx, name: []const u8, edit: doc.requests.Edit) !void {
        try editor.apply.pushReq(&f.e, &f.reqs, try f.handle(name), edit);
        _ = try editor.apply.applyReqs(&f.e, &f.reqs);
    }

    /// The person's click on Accept (`yes`) or Reject of the `k`th stage of `name`.
    pub fn decide(f: *Fx, name: []const u8, k: usize, yes: bool) ![]const u8 {
        const h = try f.handle(name);
        const s = doc.requests.stages(&f.e.project, h)[k].id;
        const at = .{ h.index, h.generation, s };
        const arg = try std.fmt.allocPrint(f.arena(), "d{d}_{d}_{d}", at);
        try f.e.say("");
        _ = try editor.stage_port.decide(&f.e, &f.reqs, yes, arg);
        return f.arena().dupe(u8, f.e.status());
    }
};

pub fn want(hay: []const u8, needle: []const u8) !void {
    if (!has(hay, needle)) std.debug.print("no {s} in {s}\n", .{ needle, hay });
    try t.expect(has(hay, needle));
}

pub fn ngspiceOrSkip() !void {
    try jobs.sprackOrSkip();
    const r = std.process.run(t.allocator, t.io, .{ .argv = &.{ "ngspice", "--version" } }) catch
        return error.SkipZigTest;
    t.allocator.free(r.stdout);
    t.allocator.free(r.stderr);
}

pub const RUN = "{\"bench\":\"ota_tb.shbench\"}";
pub const SAVED = "{\"bench\":\"ota_tb.shbench\",\"view\":\"saved\"}";
pub const READ = "{\"cell\":\"ota.shcomp\"}";

test "a staged width is what the next run simulates; file and open document are not touched" {
    try ngspiceOrSkip();
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const first = try f.run("sim.run", RUN);
    try want(first, "\"done\":1");
    try t.expectApproxEqRel(@as(f64, 1e-5), try f.tail(), 0.05);
    const disk = try f.file("ota.shcomp");
    _ = try f.width("M5", "8");
    const s = try f.run("sim.run", RUN);
    try t.expectApproxEqRel(@as(f64, 4e-5), try f.tail(), 0.05); // four times the width
    try want(s, "\"run\":\"r2\",\"view\":\"staged\",\"digest\":\"");
    try want(first, "\"run\":\"r1\",\"view\":\"saved\",\"digest\":\"");
    try t.expectEqualStrings(disk, try f.file("ota.shcomp"));
    const open = try f.e.project.doc(try f.handle("ota.shcomp")).?.canonical(f.arena());
    try t.expect(!has(open, "W 8"));
    const waits = doc.requests.stages(&f.e.project, try f.handle("ota.shcomp"));
    try t.expectEqual(@as(usize, 1), waits.len);
}

test "the reads and check answer for the staged text, and for the file when asked" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const before = try f.ok("netlist.read", READ);
    try want(before, "\"view\":\"saved\"");
    _ = try f.width("M5", "8");
    const now = try f.ok("netlist.read", READ);
    try want(now, "M5 ./nmos d=tail g=IBIAS s=VSS b=VSS / W=8");
    try want(now, "\"view\":\"staged\"");
    const file = try f.ok("netlist.read", "{\"cell\":\"ota.shcomp\",\"view\":\"saved\"}");
    try t.expectEqualStrings(before, file);
    // A bench that instantiates it sees it too, and the digest names the text.
    const c = try f.ok("check", "{\"cell\":\"ota_tb.shbench\"}");
    try want(c, "\"view\":\"staged\"");
    const saved = "{\"cell\":\"ota_tb.shbench\",\"view\":\"saved\"}";
    try want(try f.ok("check", saved), "\"view\":\"saved\"");
    const nets = try f.ok("elab.nets", "{\"cell\":\"ota.shcomp\",\"net\":\"tail\"}");
    try want(nets, "\"view\":\"staged\"");
    try want(try f.ok("doc.find", "{\"path\":\"ota.shcomp\",\"query\":\"8\"}"), "\"name\":\"M5\"");
    try want(try f.ok("doc.read", "{\"path\":\"ota.shcomp\",\"limit\":200}"), "  W 8");
    // A staged error is found before the person accepts it.
    try f.record("set_field var VCM 1 \\\"nosuch * 2\\\"");
    try want(try f.ok("check", "{\"cell\":\"ota_tb.shbench\"}"), "\"ok\":false");
}

test "the person's unsaved edits are part of the staged view, never of the saved one" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.width("M6", "3");
    const ops = (try doc.optext.opsFromText(f.arena(), "set_attr inst 000005 W 6\n", .shcomp)).ok;
    try f.request("ota.shcomp", .{ .tx = .{ .label = "w", .ops = ops } });
    const now = try f.ok("netlist.read", READ);
    try want(now, "M5 ./nmos d=tail g=IBIAS s=VSS b=VSS / W=6");
    try want(now, "M6 ./nmos d=IBIAS g=IBIAS s=VSS b=VSS / W=3");
    const file = try f.ok("netlist.read", "{\"cell\":\"ota.shcomp\",\"view\":\"saved\"}");
    try want(file, "M5 ./nmos d=tail g=IBIAS s=VSS b=VSS / W=2");
    try want(file, "M6 ./nmos d=IBIAS g=IBIAS s=VSS b=VSS / W=2");
}

test "a person's edit under a stage that no longer applies is said, and nothing is run on it" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.width("M5", "8");
    const ops = (try doc.optext.opsFromText(f.arena(), "delete inst 000005\n", .shcomp)).ok;
    try f.request("ota.shcomp", .{ .tx = .{ .label = "gone", .ops = ops } });
    const check = "{\"cell\":\"ota_tb.shbench\"}";
    const asked = .{ .{ "netlist.read", READ }, .{ "check", check }, .{ "sim.run", RUN } };
    inline for (asked) |x| {
        const why = try f.err(x[0], x[1]);
        try want(why, "ota.shcomp");
        try want(why, "no longer apply");
    }
    _ = try f.ok("netlist.read", "{\"cell\":\"ota.shcomp\",\"view\":\"saved\"}");
}

test "a second stage starts from the first (F2); out of order the person is refused, and told" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.width("M5", "8");
    _ = try f.width("M6", "3");
    const both = try f.ok("netlist.read", READ);
    try want(both, "M5 ./nmos d=tail g=IBIAS s=VSS b=VSS / W=8");
    try want(both, "M6 ./nmos d=IBIAS g=IBIAS s=VSS b=VSS / W=3");
    // A width changed back and forth: the newest counts.
    _ = try f.width("M5", "5");
    try want(try f.ok("netlist.read", READ), "s=VSS b=VSS / W=5");
    // The same for records: the second op changes what the first inserted.
    try f.record("insert var X 1");
    try f.record("set_field var X 1 2");
    const n = doc.requests.stages(&f.e.project, try f.handle("ota.shcomp")).len;
    try t.expectEqual(@as(usize, 3), n);
    // Out of order: nothing changes and the status says what to do first.
    try want(try f.decide("ota.shcomp", 0, false), "reject the newer");
    try want(try f.decide("ota.shcomp", 2, true), "accept the older");
    try t.expectEqual(n, doc.requests.stages(&f.e.project, try f.handle("ota.shcomp")).len);
    // In order: rejecting the newest leaves the ones under it.
    _ = try f.decide("ota.shcomp", 2, false);
    try want(try f.ok("netlist.read", READ), "s=VSS b=VSS / W=8");
    _ = try f.decide("ota.shcomp", 0, true);
    _ = try f.decide("ota.shcomp", 0, true);
    const text = try f.e.project.doc(try f.handle("ota.shcomp")).?.canonical(f.arena());
    try t.expect(has(text, "W 8") and has(text, "W 3"));
}

test "a new cell and bench that are only staged are read and checked" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const ops = "insert var X 3\\ninsert code op spice\\n  | V1 a 0 {X}\\n  | R1 a 0 1k\\n" ++
        "  | .op\\n";
    _ = try f.ok("edit.stage", try std.fmt.allocPrint(f.arena(), "{{\"path\":\"new_tb.shbench\"," ++
        "\"ops\":\"{s}\",\"label\":\"b\"}}", .{ops}));
    try want(try f.ok("check", "{\"cell\":\"new_tb.shbench\"}"), "\"view\":\"staged\"");
    try t.expect(f.j.tmp.dir.access(t.io, "new_tb.shbench", .{}) == error.FileNotFound);
    _ = try f.err("check", "{\"cell\":\"new_tb.shbench\",\"view\":\"saved\"}");
    try ngspiceOrSkip();
    try want(try f.run("sim.run", "{\"bench\":\"new_tb.shbench\"}"), "\"view\":\"staged\"");
}

test "an exact duplicate is answered from its run; a change, a save and a bad run are run again" {
    try ngspiceOrSkip();
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    try want(try f.run("sim.run", RUN), "\"run\":\"r1\"");
    const again = try f.ok("sim.run", RUN);
    try want(again, "already run as r1");
    try t.expect(!has(again, "\"task\""));
    _ = try f.width("M5", "8");
    try want(try f.run("sim.run", RUN), "\"run\":\"r2\",\"view\":\"staged\"");
    try want(try f.ok("sim.run", RUN), "already run as r2");
    // The saved design is still r1, and asking for it makes it the newest run the reads take.
    try want(try f.ok("sim.run", SAVED), "already run as r1");
    try t.expectApproxEqRel(@as(f64, 1e-5), try f.tail(), 0.05);
    // Other options are another request.
    const one = "{\"bench\":\"ota_tb.shbench\",\"view\":\"saved\",\"corners\":[\"nosuch\"]}";
    _ = try f.err("sim.run", one);
    // Accepted and saved, it is another run: a staged one is never evidence for a saved design.
    _ = try f.decide("ota.shcomp", 0, true);
    const text = try f.e.project.doc(try f.handle("ota.shcomp")).?.canonical(f.arena());
    try f.j.tmp.dir.writeFile(t.io, .{ .sub_path = "ota.shcomp", .data = text });
    try want(try f.run("sim.run", SAVED), "\"run\":\"r3\",\"view\":\"saved\"");
    try t.expectApproxEqRel(@as(f64, 4e-5), try f.tail(), 0.05);
    // A run whose raw file is gone cannot answer.
    var runs = try f.j.tmp.dir.openDir(t.io, ".schemify/runs", .{ .iterate = true });
    defer runs.close(t.io);
    var it = runs.iterate();
    while (try it.next(t.io)) |d| if (d.kind == .directory) {
        const raw = try std.fmt.allocPrint(f.arena(), "{s}/0/out.raw", .{d.name});
        runs.deleteFile(t.io, raw) catch |e| if (e != error.FileNotFound) return e;
    };
    try want(try f.run("sim.run", SAVED), "\"run\":\"r4\"");
}

/// The fastest of `n` calls, in ms.
fn fastest(f: *Fx, n: u32, tool: []const u8, args: []const u8) !f64 {
    var best: f64 = std.math.inf(f64);
    for (0..n) |_| {
        const t0 = std.Io.Timestamp.now(t.io, .awake);
        _ = try f.ok(tool, args);
        const ns = t0.durationTo(std.Io.Timestamp.now(t.io, .awake)).toNanoseconds();
        best = @min(best, @as(f64, @floatFromInt(ns)) / 1e6);
    }
    return best;
}

test "budget: one sizing step of the OTA (SCHEMIFY_BUDGET=1)" {
    if (t.environ.getPosix("SCHEMIFY_BUDGET") == null) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const check = "{\"cell\":\"ota_tb.shbench\"}";
    std.debug.print("budget check {d:.3} ms, netlist.read {d:.3} ms: nothing pending\n", .{
        try fastest(&f, 50, "check", check), try fastest(&f, 50, "netlist.read", READ),
    });
    var start: f64 = std.math.inf(f64);
    for ([_][]const u8{ "3", "4", "5", "6", "7", "8" }) |w| {
        _ = try f.width("M5", w);
        const t0 = std.Io.Timestamp.now(t.io, .awake);
        const id = jobs.taskOf(.{ .done = try f.ok("sim.run", RUN) });
        const ns = t0.durationTo(std.Io.Timestamp.now(t.io, .awake)).toNanoseconds();
        start = @min(start, @as(f64, @floatFromInt(ns)) / 1e6);
        f.j.h.tasks.find(try std.fmt.parseInt(u32, id[1..], 10)).?.cancel = true;
        _ = try f.j.wait(id);
    }
    std.debug.print("budget check {d:.3} ms, netlist.read {d:.3} ms, sim.run starts in {d:.3} " ++
        "ms: six stages pending\n", .{
        try fastest(&f, 50, "check", check), try fastest(&f, 50, "netlist.read", READ), start,
    });
}
