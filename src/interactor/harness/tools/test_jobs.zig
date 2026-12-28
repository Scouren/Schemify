//! The long jobs and the saved-run reads through the tool door. One
//! run with two configs feeds `recompute.equivalence` (pass at equal gains, fail at 20 %
//! apart), a one-config run leaves it open; then `results.read`, the `waves.*` reads of that run,
//! and a cancelled run. A fake simulator writes the gain the netlist names; the deck step needs
//! SPRack (`SCHEMIFY_SPRACK`), so those cases skip without it.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const run_mod = @import("../../run/run.zig");
const call = @import("call.zig");
const jobs = @import("jobs.zig");

/// Writes `v(out)` = the netlist's first `tc1=` value.
pub const GAIN_SIM =
    \\G=$(sed -n 's/.*tc1=\([0-9.]*\).*/\1/p' "$1" | head -n 1)
    \\H='Title: fake\nPlotname: Transient Analysis\nFlags: real\nNo. Variables: 2\n'
    \\V='No. Points: 2\nVariables:\n 0 time time\n 1 v(out) voltage\nValues:\n'
    \\printf "$H$V"'0 0\n %s\n1 0.001\n %s\n' "$G" "$G" > "$2"
    \\
;

const SLOW_SIM = "sleep 5\n";

fn amp(a: Allocator, sch_gain: []const u8) ![]const u8 {
    return std.fmt.allocPrint(
        a,
        "schemify 1 shprim\n  default beh\n\npin a inout 0 0\n" ++
            "pin b inout 0 20\n\nimpl beh spice\n  format spice \"R{{name}} {{a}} {{b}} 1k " ++
            "tc1=1.0\"\nimpl sch spice\n  format spice \"R{{name}} {{a}} {{b}} 1k tc1={s}\"\n",
        .{sch_gain},
    );
}

const TB = "schemify 1 shbench\n  corner tt\n\ninst 0aaaaa ./amp\n  at 0 0 R0\n  name X1\n\n" ++
    "label 0bbbba 0 0 R0 out\nlabel 0bbbbb 0 20 R0 0\n\ncorner tt\n\nconfig blocks\n" ++
    "  cell ./amp sch\nconfig golden\n  cell ./amp beh\n\noutput gain \"at(v(out), 1m)\"\n\n" ++
    "code tran spice\n  | .tran 1u 1m\n";

pub const Fx = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    root: []const u8,
    /// The app's state folder (hidden, so no listing of the project shows it).
    state: []const u8,
    h: call.Harness,
    sim_args: [5][]const u8,

    pub fn init(fx: *Fx, gain: []const u8, script: []const u8) !void {
        fx.arena = .init(t.allocator);
        const a = fx.arena.allocator();
        fx.tmp = t.tmpDir(.{});
        const files = [_][2][]const u8{
            .{ "schemify.project", "schemify 1 project\n" },
            .{ "amp.shprim", try amp(a, gain) },
            .{ "eq_tb.shbench", TB },
        };
        for (files) |f| try fx.tmp.dir.writeFile(t.io, .{ .sub_path = f[0], .data = f[1] });
        try fx.tmp.dir.createDirPath(t.io, ".schemify/tools/flow");
        try fx.tmp.dir.writeFile(t.io, .{
            .sub_path = ".schemify/tools/flow/gates.records",
            .data = "gates 1\nblock eq eq_tb.shbench\n",
        });
        fx.root = try fx.tmp.dir.realPathFileAlloc(t.io, ".", a);
        fx.state = try std.fs.path.join(a, &.{ fx.root, ".state" });
        fx.env = try t.environ.createMap(a);
        fx.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &fx.env };
        fx.sim_args = .{ "-c", script, "fake", "{netlist}", "{raw}" };
        const sprack = t.environ.getPosix("SCHEMIFY_SPRACK") orelse "";
        fx.h = call.Harness.init(t.allocator, .{
            .root = fx.root,
            .ctx = &fx.ctx,
            .state = fx.state,
            .sim = .{
                .desc = run_mod.tools.builtin("ngspice").?,
                .command = .{ .path = "sh", .args = &fx.sim_args },
                .python_path = try a.dupe([]const u8, &.{sprack}),
                .workers = 2,
            },
        }, .{});
    }

    pub fn deinit(fx: *Fx) void {
        fx.h.deinit();
        fx.tmp.cleanup();
        fx.arena.deinit();
    }

    pub fn go(fx: *Fx, tool: []const u8, args: []const u8) !call.Reply {
        return fx.h.call(fx.arena.allocator(), tool, args);
    }

    /// Ticks until task `id`'s state is not `running`; that state's status text.
    pub fn wait(fx: *Fx, id: []const u8) ![]const u8 {
        const args = try std.fmt.allocPrint(fx.arena.allocator(), "{{\"task\":\"{s}\"}}", .{id});
        for (0..4000) |_| {
            try fx.h.tick();
            const s = (try fx.go("task.status", args)).done;
            if (std.mem.indexOf(u8, s, "\"state\":\"running\"") == null) return s;
            t.io.sleep(.fromMilliseconds(2), .awake) catch {};
        }
        return error.NeverEnded;
    }
};

pub fn sprackOrSkip() !void {
    if (t.environ.getPosix("SCHEMIFY_SPRACK") == null) return error.SkipZigTest;
}

pub fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// `t<n>` of a `{task, state: running}` answer.
pub fn taskOf(r: call.Reply) []const u8 {
    const d = r.done;
    const at = std.mem.indexOf(u8, d, "\"task\":\"").? + 8;
    return d[at .. at + std.mem.indexOfScalar(u8, d[at..], '"').?];
}

test "sim.run without a simulator says why and starts nothing" {
    var fx: Fx = undefined;
    try fx.init("1.0", GAIN_SIM);
    defer fx.deinit();
    fx.h.ports.sim = null;
    const e = (try fx.go("sim.run", "{\"bench\":\"eq_tb.shbench\"}")).err;
    try t.expect(has(e, "no simulator is set up"));
    try t.expect(has((try fx.go("task.list", "{}")).done, "\"tasks\":[]"));
}

test "one run with two configs feeds equivalence" {
    try sprackOrSkip();
    for ([_][2][]const u8{ .{ "1.0", "pass" }, .{ "1.2", "fail" } }) |case| {
        var fx: Fx = undefined;
        try fx.init(case[0], GAIN_SIM);
        defer fx.deinit();
        const args = "{\"bench\":\"eq_tb.shbench\",\"configs\":[\"golden\",\"blocks\"]," ++
            "\"corners\":[\"tt\"]}";
        const started = try fx.go("sim.run", args);
        const s = try fx.wait(taskOf(started));
        try t.expect(has(s, "\"state\":\"done\""));
        try t.expect(has(s, "\"jobs\":2,\"done\":2"));
        const res = (try fx.go("results.read", "{\"bench\":\"eq_tb.shbench\"," ++
            "\"confidence\":0.95,\"response_format\":\"detailed\"}")).done;
        try t.expect(has(res, "\"jobs\":2"));
        try t.expect(has(res, "\"running\":false"));
        // The configs side by side: golden first (the reference), blocks 0 or 0.2 above it.
        try t.expect(has(res, "\"compare\":{\"reference\":\"golden\",\"rows\":[{\"output\":" ++
            "\"gain\",\"corner\":\"tt\",\"values\":{\"golden\":1,\"blocks\":"));
        const d = if (case[1][0] == 'p') "\"delta\":{\"blocks\":0}" else "\"delta\":{\"blocks\":0.19";
        try t.expect(has(res, d));
        const eq = (try fx.go("recompute.equivalence", "{\"block\":\"eq\",\"gate\":\"G1\"}")).done;
        const a = fx.arena.allocator();
        const want = try std.fmt.allocPrint(a, "\"verdict\":\"{s}\"", .{case[1]});
        try t.expect(has(eq, want));
    }
}

test "one config per run leaves equivalence open" {
    try sprackOrSkip();
    var fx: Fx = undefined;
    try fx.init("1.0", GAIN_SIM);
    defer fx.deinit();
    const started = try fx.go("sim.run", "{\"bench\":\"eq_tb.shbench\",\"configs\":[\"golden\"]}");
    try t.expect(has(try fx.wait(taskOf(started)), "\"state\":\"done\""));
    try t.expectEqualStrings("1/1 jobs", fx.h.tasks.named(taskOf(started)).?.progress());
    const eq = (try fx.go("recompute.equivalence", "{\"block\":\"eq\",\"gate\":\"G1\"}")).done;
    try t.expect(has(eq, "\"verdict\":\"open\""));
    try t.expect(has(eq, "one config only"));
}

test "waves.list, waves.read and waves.measure read the newest run's raw file" {
    try sprackOrSkip();
    var fx: Fx = undefined;
    try fx.init("1.0", GAIN_SIM);
    defer fx.deinit();
    const none = (try fx.go("waves.list", "{\"bench\":\"eq_tb.shbench\"}")).err;
    try t.expect(has(none, "no saved run"));
    const started = try fx.go("sim.run", "{\"bench\":\"eq_tb.shbench\",\"configs\":[\"golden\"]}");
    _ = try fx.wait(taskOf(started));
    const l = (try fx.go("waves.list", "{\"bench\":\"eq_tb.shbench\"}")).done;
    try t.expect(has(l, "{\"name\":\"v(out)\",\"kind\":\"voltage\"}"));
    const out = "{\"bench\":\"eq_tb.shbench\",\"vectors\":[\"v(out)\"]}";
    const r = (try fx.go("waves.read", out)).done;
    try t.expectEqualStrings("{\"vectors\":[{\"name\":\"v(out)\"," ++
        "\"unit\":\"V\",\"scale\":\"time\"," ++
        "\"scale_unit\":\"s\",\"complex\":false,\"in_range\":2,\"points\":[[0,1],[0.001,1]]}]}", r);
    const at = "{\"bench\":\"eq_tb.shbench\",\"expr\":\"at(v(out), 1m)\"}";
    const m = (try fx.go("waves.measure", at)).done;
    try t.expectEqualStrings("{\"expr\":\"at(v(out), 1m)\",\"job\":0," ++
        "\"value\":1,\"unit\":\"V\"}", m);
    const x = "{\"bench\":\"eq_tb.shbench\",\"vectors\":[\"v(x)\"]}";
    const bad = (try fx.go("waves.read", x)).err;
    try t.expect(has(bad, "no vector `v(x)`"));
}

/// An operating point with the device current the bench's `op()` output reads.
const OP_SIM =
    \\printf 'Title: fake\nPlotname: Operating Point\nFlags: real\nNo. Variables: 2\n' > "$2"
    \\printf 'No. Points: 1\nVariables:\n 0 v(out) voltage\n 1 @rx1[i] other\n' >> "$2"
    \\printf 'Values:\n0 0.5\n 0.25\n' >> "$2"
    \\
;

test "a saved run of a bench with op() outputs is re-measured (it crashed the app)" {
    try sprackOrSkip();
    var fx: Fx = undefined;
    try fx.init("1.0", OP_SIM);
    defer fx.deinit();
    const a = fx.arena.allocator();
    const tb = try std.mem.replaceOwned(u8, a, TB, "at(v(out), 1m)", "op(X1, i) * 2");
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "eq_tb.shbench", .data = tb });
    const run = try fx.go("sim.run", "{\"bench\":\"eq_tb.shbench\",\"configs\":[\"golden\"]}");
    try t.expect(has(try fx.wait(taskOf(run)), "\"done\":1"));
    const res = (try fx.go("results.read", "{\"bench\":\"eq_tb.shbench\"," ++
        "\"response_format\":\"detailed\"}")).done;
    try t.expect(has(res, "\"outputs\":{\"gain\":0.5}"));
    const at = "{\"bench\":\"eq_tb.shbench\",\"expr\":\"op(X1, i)\"}";
    try t.expect(has((try fx.go("waves.measure", at)).done, "\"value\":0.25,\"unit\":\"A\"}"));
    const op = (try fx.go("waves.op", "{\"bench\":\"eq_tb.shbench\"}")).done;
    try t.expect(has(op, "\"other\":[{\"name\":\"rx1\",\"i\":0.25}]"));
}

test "sim.optimize searches the record and answers its best point" {
    try sprackOrSkip();
    var fx: Fx = undefined;
    try fx.init("1.0", GAIN_SIM);
    defer fx.deinit();
    const none = (try fx.go("sim.optimize", "{\"bench\":\"eq_tb.shbench\"}")).err;
    try t.expect(has(none, "the bench has no optimize record"));
    const a = fx.arena.allocator();
    const at_var = std.mem.indexOf(u8, TB, "corner tt\n\nconfig").?;
    const at_out = std.mem.indexOf(u8, TB, "output gain").?;
    const tb = try std.mem.concat(a, u8, &.{
        TB[0..at_var],
        "var X 2\n  min 1\n  max 4\n\n",
        TB[at_var..at_out],
        "optimize fit\n  algo random\n  goal gain target 1\n  vary X\n  budget 3\n\n",
        TB[at_out..],
    });
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "eq_tb.shbench", .data = tb });
    const r = try fx.go("sim.optimize", "{\"bench\":\"eq_tb.shbench\"}");
    const s = try fx.wait(taskOf(r));
    try t.expect(has(s, "\"record\":\"fit\",\"evaluations\":3,\"best\":{\"score\":"));
    try t.expect(has(s, "\"staged\":false,\"why\":\"no editor to stage into\""));
}

test "a cancelled run settles cancelled and its jobs stop" {
    try sprackOrSkip();
    var fx: Fx = undefined;
    try fx.init("1.0", SLOW_SIM);
    defer fx.deinit();
    const started = try fx.go("sim.run", "{\"bench\":\"eq_tb.shbench\",\"configs\":[\"golden\"]}");
    const id = taskOf(started);
    try fx.h.tick();
    const args = try std.fmt.allocPrint(fx.arena.allocator(), "{{\"task\":\"{s}\"}}", .{id});
    try t.expect(has((try fx.go("task.cancel", args)).done, "\"state\":\"running\""));
    try t.expect(has(try fx.wait(id), "\"state\":\"cancelled\""));
}

test "a crash mid-run: the next harness reconciles the open receipt, never reruns it" {
    var fx: Fx = undefined;
    try fx.init("1.0", GAIN_SIM);
    defer fx.deinit();
    try fx.tmp.dir.createDirPath(t.io, ".schemify/tools/tasks");
    const log = ".schemify/tools/tasks/receipts.log";
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = log, .data = "start t3 sim.run " ++
        "{\"bench\":\"eq_tb.shbench\"}\nstart t4 layout.drc {\"block\":\"dp\"}\n" ++
        "settle t4 done\n" });
    const l = (try fx.go("task.list", "{}")).done;
    const one = "{\"tasks\":[{\"task\":\"t1\",\"tool\":\"sim.run\",\"state\":\"failed\"}]}";
    try t.expectEqualStrings(one, l);
    const s = (try fx.go("task.status", "{\"task\":\"t1\"}")).done;
    try t.expect(has(s, "interrupted: the app stopped while sim.run (t3 before the restart) " ++
        "ran; " ++
        "nothing was retried"));
    try t.expect(has(s, "It was: {\\\"bench\\\":\\\"eq_tb.shbench\\\"}"));
    const left = try fx.tmp.dir.readFileAlloc(t.io, log, fx.arena.allocator(), .limited(1 << 16));
    try t.expectEqualStrings("", left);
}

test "a run writes its receipt before it starts and settles it" {
    try sprackOrSkip();
    var fx: Fx = undefined;
    try fx.init("1.0", GAIN_SIM);
    defer fx.deinit();
    const started = try fx.go("sim.run", "{\"bench\":\"eq_tb.shbench\",\"configs\":[\"golden\"]}");
    const log = ".schemify/tools/tasks/receipts.log";
    const a = fx.arena.allocator();
    const before = try fx.tmp.dir.readFileAlloc(t.io, log, a, .limited(1 << 16));
    try t.expectEqualStrings("start t1 sim.run {\"bench\":\"eq_tb.shbench\"}\n", before);
    _ = try fx.wait(taskOf(started));
    const after = try fx.tmp.dir.readFileAlloc(t.io, log, a, .limited(1 << 16));
    try t.expect(has(after, "settle t1 done\n"));
}

test "admission: one run of a bench at a time; a settled run frees it" {
    var fx: Fx = undefined;
    try fx.init("1.0", SLOW_SIM);
    defer fx.deinit();
    const args = "{\"bench\":\"eq_tb.shbench\",\"configs\":[\"golden\"]}";
    const first = try fx.go("sim.run", args);
    try t.expectEqualStrings("t1", taskOf(first));
    const mc = "{\"bench\":\"eq_tb.shbench\",\"montecarlo\":\"m\"}";
    const busy = (try fx.go("sim.mc", mc)).err;
    try t.expect(has(busy, "sim.mc: eq_tb.shbench runs (sim.run): t1 holds it: wait for it"));
    _ = try fx.go("task.cancel", "{\"task\":\"t1\"}");
    try t.expect(has(try fx.wait("t1"), "\"state\":\"cancelled\""));
    try t.expectEqualStrings("t2", taskOf(try fx.go("sim.run", args)));
}

/// The bench with a second corner, a var that varies, a sweep and two Monte Carlo records.
const MC_TB = "schemify 1 shbench\n  corner tt\n\ninst 0aaaaa ./amp\n  at 0 0 R0\n  name X1\n\n" ++
    "label 0bbbba 0 0 R0 out\nlabel 0bbbbb 0 20 R0 0\n\nvar X 1\n  dist gauss 0.1\n\ncorner ss\n" ++
    "corner tt\n\nconfig golden\n  cell ./amp beh\n\nsweep xs\n  var X\n  values 1 2\n\n" ++
    "montecarlo big\n  samples 2000\nmontecarlo m\n  samples 3\n\n" ++
    "output gain \"at(v(out), 1m)\"\n\ncode tran spice\n  | .tran 1u 1m\n";

test "sim.mc and sim.sweep without corners run every corner, and say how many jobs up front" {
    try sprackOrSkip();
    var fx: Fx = undefined;
    try fx.init("1.0", GAIN_SIM);
    defer fx.deinit();
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "eq_tb.shbench", .data = MC_TB });
    const every = "\"corners\":[\"ss\",\"tt\"]";
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "sim.mc", ",\"montecarlo\":\"m\"", "\"jobs\":6" },
        .{ "sim.sweep", ",\"sweeps\":[\"xs\"]", "\"jobs\":4" },
    }) |x| {
        const a = fx.arena.allocator();
        const head = "{{\"bench\":\"eq_tb.shbench\",\"configs\":[\"golden\"]{s}";
        const args = try std.fmt.allocPrint(a, head ++ ",\"corners\":null}}", .{x[1]});
        const r = try fx.go(x[0], args);
        if (r != .done) std.debug.print("{s}\n", .{r.err});
        try t.expect(has(r.done, x[2]) and has(r.done, every));
        const done = try fx.wait(taskOf(r));
        try t.expect(has(done, x[2]) and has(done, every) and !has(done, "not_run"));
    }
    // A corner that is named is the one that runs.
    const one = "{\"bench\":\"eq_tb.shbench\",\"montecarlo\":\"m\",\"corners\":[\"ss\"]}";
    const r = try fx.go("sim.mc", one);
    try t.expect(has(r.done, "\"jobs\":3") and has(r.done, "\"corners\":[\"ss\"]"));
    _ = try fx.wait(taskOf(r));
    // Too many to start unasked: said, never cut down to the nominal corner.
    const big = "{\"bench\":\"eq_tb.shbench\",\"montecarlo\":\"big\"}";
    const e = (try fx.go("sim.mc", big)).err;
    try t.expect(has(e, "4000 jobs") and has(e, "ss, tt") and has(e, "name `corners`"));
    try t.expectEqual(@as(usize, 0), fx.h.admission.reservations.items.len);
}

test "the first run after a design change says what the original design was never run through" {
    try sprackOrSkip();
    var fx: Fx = undefined;
    try fx.init("1.0", GAIN_SIM);
    defer fx.deinit();
    const a = fx.arena.allocator();
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "eq_tb.shbench", .data = MC_TB });
    const args = "{\"bench\":\"eq_tb.shbench\",\"corners\":[\"tt\"]}";
    const first = try fx.wait(taskOf(try fx.go("sim.run", args)));
    try t.expect(!has(first, "original_not_run"));
    const gain = [_][]const u8{ "1.5", "1.6" };
    for (gain, [_]bool{ true, false }) |g, says| {
        try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "amp.shprim", .data = try amp(a, g) });
        const r = try fx.wait(taskOf(try fx.go("sim.run", args)));
        const line = "\"original_not_run\":\"before this change: corner ss, montecarlo big, " ++
            "montecarlo m\"";
        if (has(r, "original_not_run") != says) std.debug.print("{s}\n", .{r});
        try t.expectEqual(says, has(r, line));
        try t.expectEqual(says, has(r, "original_not_run"));
    }
}

test "jobs.open: a refused admission leaves no job and no reservation behind" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = call.Harness.init(t.allocator, .{ .root = "/p" }, .{});
    defer h.deinit();
    const first = switch (try jobs.open(&h, a, "sim.run", .run, 42, 0)) {
        .job => |j| j,
        .refused => return error.TestUnexpectedResult,
    };
    first.work = .{ .store = .{ .ticket = 0 } }; // nothing here steps it
    _ = try jobs.begin(&h, first, a, "sim.run", "{}");
    const busy = switch (try jobs.open(&h, a, "sim.mc", .run, 42, 0)) {
        .job => return error.TestUnexpectedResult,
        .refused => |r| r.err,
    };
    try t.expect(has(busy, "sim.mc: t1 holds it: wait for it (task.status)"));
    try t.expectEqual(@as(usize, 1), h.jobs.items.len);
    try t.expectEqual(@as(usize, 1), h.admission.reservations.items.len);
    // Another key is admitted and abandoned: its reservation goes with it.
    const other = switch (try jobs.open(&h, a, "sim.run", .run, 43, 0)) {
        .job => |j| j,
        .refused => return error.TestUnexpectedResult,
    };
    try t.expectEqual(@as(usize, 2), h.admission.reservations.items.len);
    _ = try jobs.abandon(&h, other, a, "gone", .{});
    try t.expectEqual(@as(usize, 1), h.admission.reservations.items.len);
}

test "a start that fails frees its admission: the next start on the bench is not refused" {
    var fx: Fx = undefined;
    try fx.init("1.0", GAIN_SIM);
    defer fx.deinit();
    // Admitted, then the bench does not open: twice (the second was a DuplicateJob panic).
    for (0..2) |_| {
        const r = try fx.go("sim.run", "{\"bench\":\"missing_tb.shbench\"}");
        try t.expect(r == .err);
        try t.expect(std.mem.indexOf(u8, r.err, "missing_tb.shbench") != null);
    }
    try t.expectEqual(@as(usize, 0), fx.h.admission.reservations.items.len);
}

test "file.stage keeps a file for the person: replaced, refused, written on accept, dropped on reject" {
    var fx: Fx = undefined;
    try fx.init("1.0", GAIN_SIM);
    defer fx.deinit();
    const a = fx.arena.allocator();
    const va = "{\"path\":\"va/gain.va\",\"text\":\"module gain; endmodule\\n\",\"label\":\"model\"}";
    try t.expect(std.mem.indexOf(u8, (try fx.go("file.stage", va)).done, "\"replaced\":false") != null);
    try t.expect(std.mem.indexOf(u8, (try fx.go("file.stage", va)).done, "\"replaced\":true") != null);
    const bench = try fx.go("file.stage", "{\"path\":\"x.shbench\",\"text\":\"x\",\"label\":\"x\"}");
    try t.expect(std.mem.indexOf(u8, bench.err, "edit.stage or netlist.stage") != null);
    const own = try fx.go("file.stage", "{\"path\":\"schemify.project\",\"text\":\"x\",\"label\":\"x\"}");
    try t.expect(std.mem.indexOf(u8, own.err, "own file") != null);
    try t.expect(fx.tmp.dir.access(t.io, "va/gain.va", .{}) == error.FileNotFound); // not before accept
    var said: std.ArrayList(u8) = .empty;
    try @import("test_call.zig").acceptShown(&fx.h, a, &said);
    try t.expectEqualStrings("module gain; endmodule\n", try fx.tmp.dir.readFileAlloc(t.io, "va/gain.va", a, .limited(1024)));
    try t.expectEqual(@as(usize, 0), fx.h.files.items.len);
    _ = try fx.go("file.stage", "{\"path\":\"b.va\",\"text\":\"x\",\"label\":\"y\"}");
    fx.h.rejectFiles();
    try t.expect(fx.tmp.dir.access(t.io, "b.va", .{}) == error.FileNotFound);
}
