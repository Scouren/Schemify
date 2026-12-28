//! The flow's tests: the person adds a block (the agent's request asks first), `gate.check` freezes
//! the golden bench and writes keyed verdicts, `gate.done` is the stop check and logs every answer.
//! The fixture bench has no saved run, so G0's `recompute.bench` is open and G0 stays `open`; a
//! hand-written green row stands in for the rest.

const std = @import("std");
const t = std.testing;
const platform = @import("../../platform/platform.zig");
const call = @import("call.zig");
const gates = @import("gates.zig");
const gate_state = @import("gate_state.zig");
const flow = @import("../../../entity/harness/harness.zig").flow;
const Harness = call.Harness;

const STATE = ".schemify/tools/flow/gates.records";

const Fx = struct {
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    h: Harness,
    root: []const u8,

    fn init(fx: *Fx, a: std.mem.Allocator) !void {
        fx.tmp = t.tmpDir(.{});
        try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "tb.shbench", .data = "bench\n  min 0.3\n" });
        try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "res.shprim", .data = "prim\n" });
        fx.root = try fx.tmp.dir.realPathFileAlloc(t.io, ".", a);
        fx.env = .init(a);
        fx.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &fx.env };
        fx.h = Harness.init(t.allocator, .{ .root = fx.root, .ctx = &fx.ctx }, .{});
    }

    fn deinit(fx: *Fx) void {
        fx.h.deinit();
        fx.tmp.cleanup();
    }

    fn read(fx: *Fx, a: std.mem.Allocator, rel: []const u8) ![]u8 {
        return fx.tmp.dir.readFileAlloc(t.io, rel, a, .limited(1 << 20));
    }

    fn has(fx: *Fx, rel: []const u8) bool {
        fx.tmp.dir.access(t.io, rel, .{}) catch return false;
        return true;
    }
};

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "a state row with spaces and quotes in its words reads back as written" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = try gate_state.row(a, "block", &.{
        .{ .quoted = "my block" }, .{ .quoted = "a \"b\".shcomp" },
    });
    const text = try std.fmt.allocPrint(a, "gates 1\n{s}\n", .{line});
    const s = (try flow.GateState.parse(a, text)).ok;
    try t.expectEqual(@as(usize, 1), s.blocks.len);
    try t.expectEqualStrings("my block", s.blocks[0][0]);
    try t.expectEqualStrings("a \"b\".shcomp", s.blocks[0][1]);
}

test "the agent's request to add a block waits for the person's allow" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx: Fx = undefined;
    try fx.init(a);
    defer fx.deinit();
    const args = "{\"block\":\"rc\",\"cell\":\"tb.shbench\"}";
    const q = (try fx.h.call(a, "gate.add_block", args)).ask;
    try t.expect(contains(q.why, "design-flow block"));
    try t.expect(!fx.has(STATE));
    try t.expect(contains((try fx.h.answer(a, q.id, false)).err, "denied by you"));
    try t.expect(!fx.has(STATE));
    const q2 = (try fx.h.call(a, "gate.add_block", args)).ask;
    const r = (try fx.h.answer(a, q2.id, true)).done;
    try t.expect(contains(r, "\"block\":\"rc\""));
    const state = try fx.read(a, STATE);
    try t.expectEqualStrings("gates 1\nblock rc tb.shbench\n", state);
    try t.expect(contains((try fx.h.call(a, "gate.status", "{}")).done, "\"rc\""));
    // The person's own path: duplicates and missing cells are refused, nothing appended.
    const refusals = [_][3][]const u8{
        .{ "rc2", "tb.shbench", "already block `rc`" },
        .{ "rc", "res.shprim", "already block `rc`" },
        .{ "x", "nope.shcomp", "no cell or bench" },
        .{ "1x", "res.shprim", "not a block name" },
    };
    for (refusals) |x| try t.expect(contains((try gates.addBlock(&fx.h, a, x[0], x[1])).?, x[2]));
    try t.expectEqualStrings(state, try fx.read(a, STATE));
    try t.expect(try gates.addBlock(&fx.h, a, "res", "res.shprim") == null);
    try t.expect(std.mem.endsWith(u8, try fx.read(a, STATE), "block res res.shprim\n"));
}

test "the person-only command is refused to the agent" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx: Fx = undefined;
    try fx.init(a);
    defer fx.deinit();
    const args = "{\"name\":\"gate.add_block\",\"arg\":\"tb.shbench\"}";
    const e = (try fx.h.call(a, "commands.run", args)).err;
    try t.expect(std.mem.startsWith(u8, e, "denied: gate.add_block: "));
    try t.expect(!fx.has(STATE));
}

test "the stop check and the golden bench are code" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx: Fx = undefined;
    try fx.init(a);
    defer fx.deinit();
    const rc = "{\"block\":\"rc\"}";
    // An unknown block is refused as gate.check refuses it, and nothing of it reaches the log.
    const unknown = "{\"block\":\"x\\n1 done accepted rc\"}";
    const refused = (try fx.h.call(a, "gate.done", unknown)).err;
    try t.expect(contains(refused, "(gate.status lists them)"));
    try t.expect(contains((try fx.h.call(a, "gate.status", "{}")).done, "gate.add_block"));
    try t.expect(!fx.has(".schemify/tools/flow/events.log"));
    try fx.tmp.dir.createDirPath(t.io, ".schemify/tools/flow");
    const head = "gates 1\nblock rc rc_tb.shbench\n";
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = STATE, .data = head });
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "rc_tb.shbench", .data = "bench\n  min 0.3\n" });
    // G0 freezes the bench (`<system>_*.shbench`); with no saved run its bench recompute is
    // open, so the gate stays open (never green); the freeze recompute passes.
    const g0 = (try fx.h.call(a, "gate.check", "{\"block\":\"rc\",\"gate\":\"G0\"}")).done;
    const open = "\"verdict\":\"open\",\"green\":false,\"needs_approval\":[\"spec\"]";
    try t.expect(contains(g0, open));
    const note = "froze rc_tb.shbench; recompute.bench open: rc_tb.shbench: no saved ";
    try t.expect(contains(g0, note ++
        "run (sim.run it); recompute.freeze pass"));
    try t.expect(
        contains(g0, "\"recomputes\":[{\"tool\":\"recompute.bench\",\"verdict\":\"open\""),
    );
    const st = try fx.read(a, STATE);
    try t.expect(contains(st, "bench rc rc_tb.shbench "));
    try t.expect(contains((try fx.h.call(a, "gate.done", rc)).done, "\"done\":false"));
    try t.expect(try gates.approve(&fx.h, a, "rc", "G0", "spec") == null);
    // A changed golden bench is red at the next check until the person logs the change.
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "rc_tb.shbench", .data = "bench\n  min 0.1\n" });
    const red = (try fx.h.call(a, "gate.check", "{\"block\":\"rc\",\"gate\":\"G0\"}")).done;
    try t.expect(contains(red, "\"verdict\":\"red\""));
    try t.expect(contains(red, "frozen files changed: rc_tb.shbench"));
    const why = "spec relaxed by the person";
    try t.expect(try gates.logBenchChange(&fx.h, a, "rc", "rc_tb.shbench", why) == null);
    const status = (try fx.h.call(a, "gate.status", "{}")).done;
    try t.expect(contains(status, "\"freeze\":\"ok\""));
    try t.expect(contains(status, "\"stage\":\"S0\""));
    // Every gate green for the current revision: done.
    var rows: std.ArrayList(u8) = .empty;
    const st_ = try gates.stages(a);
    for (st_.gates) |g| try rows.print(a, "verdict rc {s} green\n", .{g.id});
    for (st_.gates) |g| for (g.human) |k| try rows.print(a, "approval rc {s} {s}\n", .{ g.id, k });
    const now = try fx.read(a, STATE);
    const all = try std.mem.concat(a, u8, &.{ now, rows.items });
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = STATE, .data = all });
    try t.expect(contains((try fx.h.call(a, "gate.done", rc)).done, "\"done\":true"));
    const flow_now = try gates.flowState(&fx.h, a, "rc");
    try t.expectEqualStrings("done", flow_now.stage);
    const events = try fx.read(a, ".schemify/tools/flow/events.log");
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, events, "done refused rc"));
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, events, "done accepted rc"));
}

test "a verdict bound to an old revision of the cell is stale, not green" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx: Fx = undefined;
    try fx.init(a);
    defer fx.deinit();
    try t.expect(try gates.addBlock(&fx.h, a, "rc", "tb.shbench") == null);
    const st = try gates.stages(a);
    const g = st.gate("G1f").?;
    const rev = (try gates.revisionOf(&fx.h, a, (try gates.state(&fx.h, a)).ok, "rc")).?;
    const k = @import("../../../entity/harness/harness.zig").flow.keyOf(g, rev);
    const row = try std.fmt.allocPrint(a, "verdict rc G1f green \"\" {s}", .{&k});
    try t.expect(try gates.append(&fx.h, a, row) == null);
    const before = try gates.flowState(&fx.h, a, "rc");
    for (before.gates) |x| if (std.mem.eql(u8, x.id, "G1f")) {
        try t.expectEqualStrings("green", x.state);
    };
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "tb.shbench", .data = "bench\n  min 0.2\n" });
    const status = (try fx.h.call(a, "gate.status", "{}")).done;
    try t.expect(contains(status, "{\"id\":\"G1f\",\"state\":\"open\",\"stale\":true}"));
}

test "a changed child stales every verdict, a redrawn layout only the layout gates'" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx: Fx = undefined;
    try fx.init(a);
    defer fx.deinit();
    const gds = ".schemify/tools/layout/top/top.gds";
    const dirs = [_][]const u8{ "lib", ".schemify/tools/layout/top" };
    for (dirs) |d| try fx.tmp.dir.createDirPath(t.io, d);
    for ([_][2][]const u8{
        .{ "schemify.project", "schemify 1 project\n\nlib mine path lib\n" },
        .{ "top.shcomp", "schemify 1 shcomp\n\ninst 000001 ./mid\n  at 0 0 R0\n" },
        .{ "mid.shcomp", "schemify 1 shcomp\n\ninst 000001 mine:leaf\n  at 0 0 R0\n" },
        .{ "lib/leaf.shcomp", "schemify 1 shcomp\n" },
        .{ gds, "v1" },
    }) |f| try fx.tmp.dir.writeFile(t.io, .{ .sub_path = f[0], .data = f[1] });
    try t.expect(try gates.addBlock(&fx.h, a, "top", "top.shcomp") == null);
    const st = try gates.stages(a);
    const s = (try gates.state(&fx.h, a)).ok;
    const key = @import("../../../entity/harness/harness.zig").flow.keyOf;
    const was = (try gates.revisionOf(&fx.h, a, s, "top")).?;
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = gds, .data = "v2" });
    const drawn = (try gates.revisionOf(&fx.h, a, s, "top")).?;
    for ([_][]const u8{ "G3", "G4", "G5", "G6", "G1", "G7" }, 0..) |id, i| {
        const g = st.gate(id).?;
        try t.expectEqual(i >= 4, std.mem.eql(u8, &key(g, was), &key(g, drawn)));
    }
    const v2 = "schemify 1 shcomp\n\n# v2\n";
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "lib/leaf.shcomp", .data = v2 });
    const leaf = (try gates.revisionOf(&fx.h, a, s, "top")).?;
    const g1 = st.gate("G1").?;
    try t.expect(!std.mem.eql(u8, &key(g1, drawn), &key(g1, leaf)));
}

test "the golden bench beside the cell freezes, and one added later freezes at the next check" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx: Fx = undefined;
    try fx.init(a);
    defer fx.deinit();
    try fx.tmp.dir.createDirPath(t.io, "ota");
    for ([_][]const u8{ "ota/ota.shcomp", "ota/ota_tb.shbench" }) |p|
        try fx.tmp.dir.writeFile(t.io, .{ .sub_path = p, .data = "x\n" });
    try t.expect(try gates.addBlock(&fx.h, a, "ota", "ota/ota.shcomp") == null);
    const check = "{\"block\":\"ota\",\"gate\":\"G0\"}";
    const first = (try fx.h.call(a, "gate.check", check)).done;
    try t.expect(contains(first, "froze ota/ota_tb.shbench"));
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "ota/ota_ac.shbench", .data = "x\n" });
    const second = (try fx.h.call(a, "gate.check", check)).done;
    try t.expect(contains(second, "froze ota/ota_ac.shbench"));
    try t.expect(!contains(second, "froze ota/ota_tb"));
    const st = try fx.read(a, STATE);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, st, "bench ota ota/ota_tb.shbench "));
}

test "artifact.read moves past a wide character at limit 1, and a kept file has no kit text" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx: Fx = undefined;
    try fx.init(a);
    defer fx.deinit();
    const state = @import("state.zig");
    const id = try state.keep(&fx.h, "\u{3a9}x");
    const one = try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"offset\":0,\"limit\":1}}", .{&id});
    const piece = (try fx.h.call(a, "artifact.read", one)).done;
    try t.expect(contains(piece, "\"text\":\"\u{3a9}\""));
    try t.expect(contains(piece, "\"more\":\"offset 2\""));
    try fx.h.ensureKits();
    const card = try state.keep(&fx.h, "ok\n.model nch nmos SECRET=1\n+ TOXE=2\nend\n");
    const at = "{{\"id\":\"{s}\",\"offset\":5,\"limit\":100}}";
    const slice = try std.fmt.allocPrint(a, at, .{&card});
    const cut = (try fx.h.call(a, "artifact.read", slice)).done;
    try t.expect(!contains(cut, "SECRET") and !contains(cut, "TOXE"));
}

test "tasks, and a cut result kept as an artifact" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx: Fx = undefined;
    try fx.init(a);
    defer fx.deinit();
    // A starter adds a task; task.status reads it, task.cancel only requests.
    const id = (try fx.h.tasks.start(t.allocator, "sim.run")).?;
    const tid = try std.fmt.allocPrint(a, "{{\"task\":\"t{d}\"}}", .{id});
    try t.expect(contains((try fx.h.call(a, "task.status", tid)).done, "\"state\":\"running\""));
    _ = try fx.h.call(a, "task.cancel", tid);
    try t.expect(fx.h.tasks.cancelRequested(id));
    try fx.h.tasks.finish(t.allocator, id, .cancelled, "cancelled by the agent");
    try t.expect(contains((try fx.h.call(a, "task.list", "{}")).done, "\"state\":\"cancelled\""));
    try t.expect(contains((try fx.h.call(a, "task.status", "{\"task\":\"t99\"}")).err, "no task"));
    // A long doc.read is cut; artifact.read pages the whole of it.
    const big = try a.alloc(u8, 40_000);
    @memset(big, 'x');
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "big.txt", .data = big });
    const r = (try fx.h.call(a, "doc.read", "{\"path\":\"big.txt\"}")).done;
    const at = std.mem.indexOf(u8, r, "\"artifact\":\"").? + 12;
    const art = r[at..][0..16];
    const q = try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"offset\":16000}}", .{art});
    const piece = (try fx.h.call(a, "artifact.read", q)).done;
    try t.expect(contains(piece, "\"offset\":16000"));
}

test "only the app's own log says a gate is green; the project's copy only adds duties" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx: Fx = undefined;
    try fx.init(a);
    defer fx.deinit();
    var state = t.tmpDir(.{});
    defer state.cleanup();
    fx.h.ports.state = try state.dir.realPathFileAlloc(t.io, ".", a);
    try t.expectEqual(null, try gate_state.append(&fx.h, a, "block tb tb.shbench"));
    try t.expectEqual(null, try gate_state.append(&fx.h, a, "verdict tb G0 red"));
    try t.expectEqual(null, try gate_state.append(&fx.h, a, "bench tb tb.shbench 00"));
    const honest = try fx.read(a, STATE); // the copy says what the log says
    try t.expect(contains(honest, "verdict tb G0 red\nbench tb tb.shbench 00\n"));
    // An agent with a file tool, or a clone: a green verdict, an approval, no frozen bench.
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = STATE, .data = "gates 1\nblock tb tb.shbench\n" ++
        "block two two.shcomp\nverdict tb G0 green\napproval tb G0 bench\n" ++
        "bench_change tb tb.shbench 11 ok\n" });
    const s = (try gate_state.state(&fx.h, a)).ok;
    try t.expectEqual(1, s.verdicts.len);
    try t.expectEqual(flow.State.red, s.verdicts[0].state);
    try t.expectEqual(0, s.approvals.len);
    try t.expectEqual(0, s.changes.len);
    try t.expectEqual(1, s.benches.len);
    try t.expectEqual(2, s.blocks.len);
    // The next row puts the copy right.
    try t.expectEqual(null, try gate_state.append(&fx.h, a, "verdict tb G0 open"));
    const after = try fx.read(a, STATE);
    try t.expect(!contains(after, "green") and contains(after, "block two two.shcomp\n"));
}
