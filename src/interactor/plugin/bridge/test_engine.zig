//! The netlist engine (`run/engine.zig`: SPRack in the app's own child) through the bridge, started
//! as the app starts it: every capability it
//! provides is found by `Dynamic.provider`, a job directory's `deck.py` becomes `netlist.cir`
//! (`netlist.emit`), the catalogue lists the dialects and a grammar's compile result, and
//! `sim.run` plans, runs and collects an ngspice job (skipped without ngspice unless
//! `SCHEMIFY_REQUIRE_SIMULATORS`). Skips without the Python bundle (`SCHEMIFY_SPRACK`).
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures
// tidy: allow-file(function-too-long) one fixture and its checks per test

const std = @import("std");
const platform = @import("../../platform/platform.zig");
const bridge = @import("bridge.zig");

const t = std.testing;
const gpa = t.allocator;
const Bridge = bridge.Bridge;

const CAPS = [_][]const u8{
    "netlist.emit", "netlist.translate", "netlist.to_script", "sim.catalogue", "sim.run",
};

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// Runs long tool `cap` to its answer (the result JSON, or the failure text).
fn job(
    b: *Bridge,
    a: std.mem.Allocator,
    cap: []const u8,
    args: []const u8,
) !platform.Res([]const u8) {
    const row = b.dyn().provider(cap).?;
    const id = row.source.package;
    const ticket = switch (try b.toolStart(id, row.name, args)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    for (0..4000) |_| {
        if (try b.toolPoll(a, id, ticket)) |done| return done;
        t.io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    return error.NeverEnded;
}

test "the netlist engine provides its capabilities and runs decks warm" {
    const py = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env = try t.environ.createMap(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    const b = try Bridge.create(gpa);
    defer b.destroy();
    var notes: std.ArrayList([]const u8) = .empty;
    const n = try b.enableProcesses(&ctx, a, root, .{
        .specs = &.{},
        .pydirs = &.{py},
        .engine = true,
        .notes = &notes,
    });
    if (n == 0) {
        for (notes.items) |note| std.debug.print("{s}\n", .{note});
        return error.PluginNotStarted;
    }
    for (CAPS) |cap| try t.expect(b.dyn().provider(cap) != null);
    try t.expect(!b.procs.?.isUp(0) and !b.procs.?.starting()); // its first job starts it
    try t.expect(b.packageList()[0].due);

    // netlist.emit: the deck of a job directory writes netlist.cir and deck.log.
    try tmp.dir.createDirPath(t.io, ".schemify/runs/x/0");
    const deck = "import sprack\nprint('deck ran')\nc = sprack.Circuit('t')\nc.write('netlist.cir', 'ngspice')\n";
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".schemify/runs/x/0/deck.py", .data = deck });
    const dir = try std.fmt.allocPrint(a, "{s}/.schemify/runs/x/0", .{root});
    const ok = try job(b, a, "netlist.emit", try std.fmt.allocPrint(a, "{{\"dir\":\"{s}\"}}", .{dir}));
    try t.expect(has(ok.ok, "\"exit\":0"));
    _ = try tmp.dir.statFile(t.io, ".schemify/runs/x/0/netlist.cir", .{});
    // A deck that fails is an answer with its last line; a directory outside the project is
    // refused.
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".schemify/runs/x/0/deck.py", .data = "raise SystemExit(3)\n" });
    const bad = try job(b, a, "netlist.emit", try std.fmt.allocPrint(a, "{{\"dir\":\"{s}\"}}", .{dir}));
    try t.expect(has(bad.ok, "\"exit\":1"));
    try t.expect(has(bad.ok, "exit 3"));
    const out = try job(b, a, "netlist.emit", "{\"dir\":\"/tmp\"}");
    try t.expect(has(out.err, "outside the project"));

    // sim.catalogue: SPRack's dialects, what it can run, and a grammar that does not exist.
    const cat = try job(b, a, "sim.catalogue", "{\"grammars\":[\"/nope/x.spgrammar\"]}");
    try t.expect(has(cat.ok, "\"ngspice\""));
    try t.expect(has(cat.ok, "\"runnable\":[\"ngspice\",\"xyce\",\"vacask\""));
    try t.expect(has(cat.ok, "\"ok\":false"));
}

test "sim.run plans, runs and collects an ngspice job" {
    const py = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try t.environ.createMap(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const found = platform.process.onPath(t.io, &buf, "ngspice", env.get("PATH"));
    if (!std.mem.startsWith(u8, found, "/")) {
        if (env.get("SCHEMIFY_REQUIRE_SIMULATORS") != null) return error.NgspiceMissing;
        return error.SkipZigTest;
    }
    const b = try Bridge.create(gpa);
    defer b.destroy();
    var notes: std.ArrayList([]const u8) = .empty;
    _ = try b.enableProcesses(&ctx, a, root, .{
        .specs = &.{},
        .pydirs = &.{py},
        .engine = true,
        .notes = &notes,
    });
    try tmp.dir.createDirPath(t.io, "job");
    const deck = "import sprack\nc = sprack.Circuit('t')\nc.V('1', 'a', '0', dc='1')\n" ++
        "c.R('1', 'a', '0', '1k')\nc.op()\nc.save('v(a)')\n";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "job/deck.py", .data = deck });
    const args = try std.fmt.allocPrint(a, "{{\"deck\":\"{s}/job/deck.py\",\"dialect\":\"ngspice\"," ++
        "\"workdir\":\"{s}/job/sim\",\"timeout_s\":60}}", .{ root, root });
    const done = try job(b, a, "sim.run", args);
    if (done == .err) std.debug.print("sim.run: {s}\n", .{done.err});
    if (done == .ok and !has(done.ok, "\"exit\":0")) std.debug.print("sim.run: {s}\n", .{done.ok});
    try t.expect(has(done.ok, "\"tool\":\"ngspice\""));
    try t.expect(has(done.ok, "\"exit\":0"));
    _ = try tmp.dir.statFile(t.io, "job/sim/out.raw", .{});
}

test "the netlist engine: no title line, kit files, long answers, a deck's input and its timeout" {
    const py = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env = try t.environ.createMap(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    const b = try Bridge.create(gpa);
    defer b.destroy();
    var notes: std.ArrayList([]const u8) = .empty;
    _ = try b.enableProcesses(&ctx, a, root, .{
        .specs = &.{},
        .pydirs = &.{py},
        .engine = true,
        .notes = &notes,
    });
    for ([_][]const u8{ "sprack.netlist", "sprack.run", "sprack.script" }) |n| {
        try t.expectEqual(.exec, b.dyn().find(n).?.effect);
    }
    try tmp.dir.createDirPath(t.io, ".schemify/import");
    try tmp.dir.createDirPath(t.io, ".schemify/pdks/k");
    var long: std.ArrayList(u8) = .empty;
    try long.appendSlice(a, "* long\n");
    for (0..4000) |i| try long.print(a, "Rlong{d} in{d} out{d} 1k\n", .{ i, i, i });
    for ([_][2][]const u8{
        .{ "inv.sp", ".subckt inv a y\nR1 a y 1k\n.foo bar\n.ends\n" },
        .{ ".schemify/pdks/k/m.sp", "* secret\nR1 a y 1k\n" },
        .{ "long.sp", long.items },
        .{ "in.py", "input()\n" },
        .{ "pick.py", "import os\nprint('runs in', os.environ['SCHEMIFY_SIMULATOR'])\n" },
        .{ "spin.py", "import time\nwhile True:\n    try: time.sleep(9)\n" ++
            "    except Exception: pass\n" },
    }) |f| try tmp.dir.writeFile(t.io, .{ .sub_path = f[0], .data = f[1] });

    const out = ".schemify/import/read.json";
    const kit = ".schemify/pdks/k/m.sp";
    const ok = try ask(b, a, root, "netlist.read", "inv.sp", out);
    try t.expect(has(ok.ok, "\"stmts\":1"));
    const got = try tmp.dir.readFileAlloc(t.io, out, a, .limited(1 << 16));
    try t.expect(has(got, "\"kind\": \"subckt\""));
    const away = try ask(b, a, root, "netlist.read", "inv.sp", "x.json");
    try t.expect(has(away.err, "not under the project's .schemify"));
    const refused = try ask(b, a, root, "netlist.read", kit, out);
    try t.expect(has(refused.err, "is a PDK file"));
    const line = try ask(b, a, root, "netlist.translate", "inv.sp", out);
    try t.expect(has(line.err, "line 3: no ngspice rule"));
    try t.expect(!has(line.err, "Unsupported("));
    const big = try ask(b, a, root, "netlist.translate", "long.sp", out);
    try t.expect(has(big.err, "over the 64 KiB"));
    const eof = try ask(b, a, root, "script.run", "in.py", out);
    try t.expect(has(eof.ok, "EOFError"));
    const picked = try ask(b, a, root, "script.run", "pick.py", out);
    try t.expect(has(picked.ok, "\"why\":\"runs in xyce\"")); // the script names none itself
    const spin = try ask(b, a, root, "script.run", "spin.py", out);
    try t.expect(has(spin.ok, "stopped after 1 s"));
}

/// `cap` of project file `rel`, with the arguments of every file tool (each reads its own).
fn ask(
    b: *Bridge,
    a: std.mem.Allocator,
    root: []const u8,
    cap: []const u8,
    rel: []const u8,
    out: []const u8,
) !platform.Res([]const u8) {
    const args = try std.fmt.allocPrint(a, "{{\"path\":\"{s}/{s}\",\"from\":\"ngspice\"," ++
        "\"to\":\"spectre\",\"strict\":\"yes\",\"simulator\":\"xyce\",\"timeout_s\":1,\"out_file\":\"{s}/{s}\"}}", .{
        root, rel, root, out,
    });
    return job(b, a, cap, args);
}
