//! A kept run (`kept.zig`, `keeper.zig`), the keeper driven here instead of in a process of its
//! own: the window goes before the first job starts and another reads every result; a keeper that
//! dies is followed by one that runs only what had not ended; a job on an ssh host outlives its
//! keeper; Stop reaches the jobs; a second Simulate of a run that goes on takes it up.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const platform = @import("../platform/platform.zig");
const run_entity = @import("../../entity/run/run.zig");
const run = @import("run.zig");
const kept = @import("kept.zig");
const Keeper = @import("keeper.zig").Keeper;
const Bed = @import("test_runner.zig").Bed;
const fakeSim = @import("test_runner.zig").fakeSim;

const t = std.testing;
const gpa = t.allocator;
const io = t.io;
const K: kept.Keep = .{ .exe = "", .bench = "/p/tb.shbench", .name = "tb", .select = "" };

/// A window's runner on the run of `b` in `run/`, which it starts or takes up.
fn window(b: *Bed, c: run.tools.Config) !run.Runner {
    const a = b.arena.allocator();
    try std.Io.Dir.cwd().createDirPath(io, c.dir);
    var r = run.Runner.init(&b.ctx, c);
    r.kept = (try kept.begin(&b.ctx, a, &r.cfg, K, &@splat(1), b.jobs.len())).ok;
    var pos: u64 = 0;
    for (try kept.hear(kept.Ask, io, a, c.dir, kept.QUEUE, &pos)) |w| if (w == .job) {
        try b.jobs.setState(gpa, w.job.job, .queued);
        r.kept.?.open += 1;
    };
    return r;
}

fn submit(b: *Bed, r: *run.Runner) !void {
    for (0..b.jobs.len()) |j| {
        const f = "printf '.param R={d}\\n.end\\n' > netlist.cir\n";
        const deck = try std.fmt.allocPrint(b.arena.allocator(), f, .{j + 1});
        try r.submit(&b.jobs, &b.results, @intCast(j), deck, &.{});
    }
    try r.kept.?.end();
}

fn keeper(b: *Bed, c: run.tools.Config) !*Keeper {
    const k = (try Keeper.create(&b.ctx, c.dir)).ok;
    k.runner.cfg.deck = c.deck; // the bed's stand-in for the netlist engine
    return k;
}

/// Runs `k` until it has nothing more to do.
fn all(k: *Keeper) !void {
    while (try k.step()) try io.sleep(.fromMilliseconds(5), .awake);
}

fn text(b: *Bed) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try run_entity.results_file.write(gpa, &b.jobs, &b.results, &out);
    return b.arena.allocator().dupe(u8, out.items);
}

test "a run goes on without its window, and the next window reads every result" {
    var here: Bed = undefined;
    try here.init(5);
    defer here.deinit();
    const sim = try fakeSim(here.arena.allocator());
    var plain = run.Runner.init(&here.ctx, try here.cfg(&sim, 2));
    defer plain.deinit();
    try here.runAll(&plain, &.{});

    var b: Bed = undefined;
    try b.init(5);
    defer b.deinit();
    const c = try b.cfg(&sim, 2);
    {
        var r = try window(&b, c);
        defer r.deinit(); // the window closes before anything ran
        try submit(&b, &r);
        try t.expect(r.busy());
    }
    const k = try keeper(&b, c);
    try all(k);
    k.destroy();
    try t.expect(try kept.unread(io, b.arena.allocator(), c.dir));
    // Another window: nothing of this one's tables but the plan.
    var next: Bed = undefined;
    try next.init(5);
    defer next.deinit();
    var r = try window(&next, c);
    defer r.deinit();
    try r.wait(&next.plan, &next.jobs, &next.results, &next.finished);
    try t.expectEqual(5, next.finished.items.len);
    try t.expectEqualStrings(try text(&here), try text(&next));
    // Its numbers saved, it is a run like any other: the next Simulate starts anew.
    try t.expect((try r.save(next.arena.allocator(), &next.jobs, &next.results)) == .ok);
    try t.expect(!try kept.unread(io, next.arena.allocator(), c.dir));
}

test "a keeper that dies is followed by one that runs only what had not ended" {
    var b: Bed = undefined;
    try b.init(3);
    defer b.deinit();
    const a = b.arena.allocator();
    const fake = try fakeSim(a);
    // Each job says that it started; the second waits until it is told to go.
    const word = try std.fmt.allocPrint(a, "n=$(sed -n 's/.param R=//p' netlist.cir); " ++
        "echo $n >> {s}/starts; while [ $n = 2 ] && [ ! -f {s}/go ]; do sleep 0.02; done; " ++
        "exec sh \"$0\" netlist.cir out.raw", .{ b.root, b.root });
    const sim: run.SimDesc = .{
        .name = "x",
        .grammar = "ngspice",
        .program = "sh",
        .args = &.{ "-c", word, fake.args[0] },
        .raw = &.{"out.raw"},
    };
    const c = try b.cfg(&sim, 1);
    var r = try window(&b, c);
    defer r.deinit();
    try submit(&b, &r);
    const one = try keeper(&b, c);
    try t.expectEqualStrings("the run is kept already", (try Keeper.create(&b.ctx, c.dir)).err);
    try t.expect(!(try kept.ends(io, a, c.dir)).over);
    try t.expect(try kept.alive(io, a, c.dir));
    for (0..2000) |_| {
        _ = try one.step();
        if (std.mem.eql(u8, b.read("starts") catch "", "1\n2\n")) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.NeverStarted;
    one.destroy();
    try t.expect(!try kept.alive(io, a, c.dir));
    try b.put("go", "");
    const two = try keeper(&b, c);
    try all(two);
    two.destroy();
    try r.wait(&b.plan, &b.jobs, &b.results, &b.finished);
    for (0..3) |j| try t.expectEqual(run_entity.State.done, b.state(@intCast(j)));
    try t.expectEqualStrings("1\n2\n2\n3\n", try b.read("starts"));
    try t.expectEqual(kept.Ends{ .ran = 3, .over = true }, try kept.ends(io, a, c.dir));
}

test "a job on a server outlives its keeper: the next one finds it there, with its whole log" {
    var b: Bed = undefined;
    try b.init(1);
    defer b.deinit();
    const a = b.arena.allocator();
    const fake = try fakeSim(a);
    const word = try std.fmt.allocPrint(a, "echo start >> {s}/starts; echo first; " ++
        "while [ ! -f {s}/go ]; do sleep 0.02; done; echo last; " ++
        "exec sh \"$0\" netlist.cir out.raw", .{ b.root, b.root });
    const sim: run.SimDesc = .{
        .name = "x",
        .grammar = "ngspice",
        .program = "sh",
        .args = &.{ "-c", word, fake.args[0] },
        .raw = &.{"out.raw"},
    };
    var c = try b.cfg(&sim, 1);
    c.host = "lab";
    c.ssh = try b.exe("fake-ssh", "for last; do :; done\nXDG_STATE_HOME=" ++
        "$PWD/../../host exec sh -c \"$last\"\n");
    var r = try window(&b, c);
    defer r.deinit();
    try submit(&b, &r);
    const one = try keeper(&b, c);
    for (0..2000) |_| {
        _ = try one.step();
        const log = b.read("run/0/stderr.log") catch "";
        if (std.mem.endsWith(u8, log, "first\n")) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.NeverStarted;
    // The window shows the server's words while it runs, and which job it is there.
    try r.poll(&b.plan, &b.jobs, &b.results, &b.finished);
    try t.expectEqual(run_entity.State.running, b.state(0));
    try t.expectEqualStrings("first", r.kept.?.running.items[0].tail.last.items);
    one.destroy(); // the computer went to sleep, or was restarted
    try b.put("go", "");
    try io.sleep(.fromMilliseconds(300), .awake); // the job ends with nobody there
    const two = try keeper(&b, c);
    try all(two);
    two.destroy();
    try r.wait(&b.plan, &b.jobs, &b.results, &b.finished);
    try t.expectEqualStrings("", b.message(0));
    try t.expectEqual(run_entity.State.done, b.state(0));
    try t.expectEqualStrings("start\n", try b.read("starts"));
    try t.expect(std.mem.startsWith(u8, try b.read("run/0/stderr.log"), "first\nlast\n"));
    try t.expectEqual(0, (try platform.fs.children(io, a, try b.path("host/schemify/jobs"))).len);
}

test "one design is a run on each server; a run is taken up only by the design it started with" {
    var b: Bed = undefined;
    try b.init(1);
    defer b.deinit();
    const a = b.arena.allocator();
    const sim = try fakeSim(a);
    var c = try b.cfg(&sim, 1);
    const digest: run_entity.results.Digest = @splat(1);
    const here = try kept.place(a, &digest, &c);
    try t.expectEqual(here, try kept.place(a, &digest, &c));
    c.host = "lab";
    const lab = try kept.place(a, &digest, &c);
    c.host = "farm";
    const farm = try kept.place(a, &digest, &c);
    try t.expect(!std.mem.eql(u8, &here, &lab) and !std.mem.eql(u8, &lab, &farm));

    var r = try window(&b, c);
    defer r.deinit();
    const spec = (try kept.readSpec(io, a, c.dir)).?;
    try t.expectEqualStrings("farm", spec.config(c.dir).host.?);
    var again = K;
    again.only = true;
    try t.expect(try kept.begin(&b.ctx, a, &c, again, &digest, 1) == .ok);
    const other = (try kept.begin(&b.ctx, a, &c, again, &@splat(2), 1)).err;
    try t.expect(std.mem.startsWith(u8, other, "the design changed since that run started"));
}

test "Stop reaches the keeper's jobs; one it never heard of is not asked for" {
    var b: Bed = undefined;
    try b.init(3);
    defer b.deinit();
    const sim: run.SimDesc = .{
        .name = "slow",
        .grammar = "ngspice",
        .program = "sh",
        .args = &.{ "-c", "exec sleep 60" },
        .raw = &.{"out.raw"},
    };
    const c = try b.cfg(&sim, 1);
    var r = try window(&b, c);
    defer r.deinit();
    try submit(&b, &r);
    const k = try keeper(&b, c);
    defer k.destroy();
    for (0..2000) |_| {
        _ = try k.step();
        try r.poll(&b.plan, &b.jobs, &b.results, &b.finished);
        if (b.state(0) == .running) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.NeverStarted;
    try r.cancel(&b.jobs, 2);
    try r.cancelAll(&b.jobs);
    for (0..3) |j| try t.expectEqual(run_entity.State.cancelled, b.state(@intCast(j)));
    try t.expect(!r.busy());
    try all(k);
    try t.expectEqual(0, k.runner.running.items.len);
    try r.poll(&b.plan, &b.jobs, &b.results, &b.finished); // what it says of them is no news
    try t.expectEqual(0, b.finished.items.len);
}

test "the words survive the way through a file: a half line waits, a strange one is left out" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    const src: run.sources.Source = .{
        .tool = .openvaf,
        .origin = .{ .file = .{ .lib = 2, .path = "a \"b\".va" } },
        .out = "x.osdi",
    };
    const word: kept.Ask = .{ .job = .{ .job = 7, .sources = &.{src} } };
    try t.expectEqual(null, try kept.say(io, a, dir, "q", word));
    const q = try std.fs.path.join(a, &.{ dir, "q" });
    _ = try platform.fs.append(io, a, q, "{\"new\":1}\n{\"can");
    var pos: u64 = 0;
    const got = try kept.hear(kept.Ask, io, a, dir, "q", &pos);
    try t.expectEqual(1, got.len);
    try t.expectEqualDeep(src, got[0].job.sources[0]);
    try t.expectEqual(0, (try kept.hear(kept.Ask, io, a, dir, "q", &pos)).len);
    _ = try platform.fs.append(io, a, q, "cel\":3}\n");
    try t.expectEqual(3, (try kept.hear(kept.Ask, io, a, dir, "q", &pos))[0].cancel);
}
