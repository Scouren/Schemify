//! The runner without SPRack: a fake deck step (`sh deck.py`) and the fake simulator
//! (tests/fixtures/run/fake.sh). One worker and eight write the same results; cancel kills running
//! and drops queued jobs; the progress tail shows the simulator's last line; the compile cache
//! compiles a source once for every job with a stand-in OpenVAF, fails every job clearly without
//! one, runs Icarus with its argument order, keeps two models of one name apart (and refuses both
//! in one netlist), and copies a `copy` source with its includes in their layout. Run from the repo
//! root.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const platform = @import("../platform/platform.zig");
const run_entity = @import("../../entity/run/run.zig");
const run = @import("run.zig");
const fake_deck = @import("test_fake_deck.zig");
const sources = @import("sources.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;
const Source = sources.Source;

/// A scratch run: its arena, a temp dir, the RC plan with `n` jobs (`R` = job + 1).
pub const Bed = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root: []const u8 = "",
    env: std.process.Environ.Map = undefined,
    ctx: platform.Context = undefined,
    plan: run_entity.Plan = .{},
    jobs: run_entity.Jobs,
    results: run_entity.Results = undefined,
    finished: std.ArrayList(u32) = .empty,

    pub fn init(b: *Bed, n: u32) !void {
        b.* = .{ .arena = .init(gpa), .tmp = std.testing.tmpDir(.{}), .jobs = .init(gpa) };
        const a = b.arena.allocator();
        const cwd = try std.process.currentPathAlloc(io, a);
        b.root = try std.fmt.allocPrint(a, "{s}/.zig-cache/tmp/{s}", .{ cwd, b.tmp.sub_path });
        b.env = try std.testing.environ.createMap(a);
        b.ctx = .{ .io = io, .gpa = gpa, .environ = &b.env };
        const text = try std.Io.Dir.cwd().readFileAlloc(
            io,
            "tests/fixtures/run/rc/tb.shbench",
            a,
            .limited(1 << 20),
        );
        var why: std.ArrayList(u8) = .empty;
        var d = try @import("../../entity/doc/doc.zig").Document.fromText(gpa, text, 7, &why);
        defer d.deinit(gpa);
        var err: run_entity.PlanError = .{};
        b.plan = try run_entity.plan.read(a, &d, &err);
        for (0..n) |_| _ = try b.jobs.push(gpa, .{}, &err);
        b.results = try run_entity.Results.init(gpa, &b.plan, @splat(1));
    }

    pub fn deinit(b: *Bed) void {
        b.results.deinit(gpa);
        b.jobs.deinit(gpa);
        b.finished.deinit(gpa);
        b.tmp.cleanup();
        b.arena.deinit();
    }

    pub fn path(b: *Bed, name: []const u8) ![]const u8 {
        return std.fs.path.join(b.arena.allocator(), &.{ b.root, name });
    }

    /// Writes `data` at `name` under the root (parents made).
    pub fn put(b: *Bed, name: []const u8, data: []const u8) !void {
        const p = try b.path(name);
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(p).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = data });
    }

    /// An executable `#!/bin/sh` stand-in at `name`; its absolute path.
    pub fn exe(b: *Bed, name: []const u8, script: []const u8) ![]const u8 {
        const a = b.arena.allocator();
        try b.put(name, try std.fmt.allocPrint(a, "#!/bin/sh\n{s}", .{script}));
        const p = try b.path(name);
        var out = try platform.process.spawn(&b.ctx, ".", &.{ "chmod", "+x", p }, "", &.{});
        defer out.deinit(gpa);
        try std.testing.expectEqual(0, out.status);
        return p;
    }

    /// A config: `sh deck.py`, the fake simulator, `workers`, the cache under the root.
    pub fn cfg(b: *Bed, sim: *const run.SimDesc, workers: u16) !run.tools.Config {
        return .{
            .sim = sim,
            .deck = fake_deck.door,
            .python_path = &.{},
            .dir = try b.path("run"),
            .cache = try b.path("cache"),
            .lib_dirs = try b.arena.allocator().dupe([]const u8, &.{b.root}),
            .workers = workers,
            .timeout_ms = 20_000,
        };
    }

    /// Submits every job with a deck writing `.param R=<j+1>` and `srcs`, then waits.
    pub fn runAll(b: *Bed, r: *run.Runner, srcs: []const Source) !void {
        const a = b.arena.allocator();
        for (0..b.jobs.len()) |j| {
            const deck = try std.fmt.allocPrint(
                a,
                "printf '.param R={d}\\n.end\\n' > netlist.cir\n",
                .{j + 1},
            );
            try r.submit(&b.jobs, &b.results, @intCast(j), deck, srcs);
        }
        try r.wait(&b.plan, &b.jobs, &b.results, &b.finished);
    }

    /// The file `name` under the root, in the arena.
    pub fn read(b: *Bed, name: []const u8) ![]u8 {
        const p = try b.path(name);
        return std.Io.Dir.cwd().readFileAlloc(io, p, b.arena.allocator(), .limited(1 << 20));
    }

    pub fn state(b: *const Bed, j: u32) run_entity.State {
        return b.jobs.state.items[j];
    }

    pub fn message(b: *const Bed, j: u32) []const u8 {
        const r = &b.results;
        for (r.error_job.items, r.error_message.items) |ej, m| if (ej == j) return m;
        return "";
    }
};

/// The fake simulator through `sh` (absolute script path, cwd is the job directory).
pub fn fakeSim(a: std.mem.Allocator) !run.SimDesc {
    const cwd = try std.process.currentPathAlloc(io, a);
    const script = try std.fmt.allocPrint(a, "{s}/tests/fixtures/run/fake.sh", .{cwd});
    const args = try a.dupe([]const u8, &.{ script, "{netlist}", "{raw}" });
    return .{
        .name = "fake",
        .grammar = "ngspice",
        .program = "sh",
        .args = args,
        .raw = &.{"out.raw"},
    };
}

test "one worker and eight write identical results" {
    var texts: [2][]const u8 = undefined;
    var keep: std.heap.ArenaAllocator = .init(gpa);
    defer keep.deinit();
    for ([_]u16{ 1, 8 }, &texts) |w, *t| {
        var b: Bed = undefined;
        try b.init(24);
        defer b.deinit();
        const sim = try fakeSim(b.arena.allocator());
        var r = run.Runner.init(&b.ctx, try b.cfg(&sim, w));
        defer r.deinit();
        try b.runAll(&r, &.{});
        try std.testing.expectEqual(24, b.finished.items.len);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try run_entity.results_file.write(gpa, &b.jobs, &b.results, &out);
        t.* = try keep.allocator().dupe(u8, out.items);
        for (0..24) |j| try std.testing.expectEqual(run_entity.State.done, b.state(@intCast(j)));
    }
    try std.testing.expectEqualStrings(texts[0], texts[1]);
}

test "cancel kills running and drops queued jobs; progress shows the last line" {
    var b: Bed = undefined;
    try b.init(3);
    defer b.deinit();
    const sim: run.SimDesc = .{
        .name = "slow",
        .grammar = "ngspice",
        .program = "sh",
        .args = &.{ "-c", "echo 'step 1 of 9'; echo '27000@lic1 busy'; sleep 30" },
        .raw = &.{"out.raw"},
    };
    var r = run.Runner.init(&b.ctx, try b.cfg(&sim, 1));
    defer r.deinit();
    const deck = "echo .end > netlist.cir\n";
    for (0..3) |j| try r.submit(&b.jobs, &b.results, @intCast(j), deck, &.{});
    var lines: std.ArrayList(run.runner.Progress) = .empty;
    defer lines.deinit(gpa);
    const t0 = std.Io.Timestamp.now(io, .awake);
    // Bounded: the stand-in prints at once; 10 s at most.
    for (0..2000) |_| {
        try r.poll(&b.plan, &b.jobs, &b.results, &b.finished);
        lines.clearRetainingCapacity();
        try r.progress(gpa, &lines);
        if (lines.items.len == 1 and std.mem.eql(u8, lines.items[0].line, "step 1 of 9")) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expectEqualStrings("step 1 of 9", lines.items[0].line);
    try std.testing.expectEqual(run_entity.State.running, b.state(0));
    try std.testing.expectEqual(run_entity.State.queued, b.state(1));
    try r.cancelAll(&b.jobs);
    for (0..3) |j| try std.testing.expectEqual(run_entity.State.cancelled, b.state(@intCast(j)));
    try std.testing.expect(!r.busy());
    const ms = t0.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds();
    try std.testing.expect(ms < 10_000);
}

test "a source compiles once for every job, or every job fails naming the tool" {
    var b: Bed = undefined;
    try b.init(2);
    defer b.deinit();
    const a = b.arena.allocator();
    try b.put("vres.va", "module vres; endmodule\n");
    const sim = try fakeSim(a);
    const srcs = [_]Source{.{
        .tool = .openvaf,
        .origin = .{ .file = .{ .lib = 0, .path = "vres.va" } },
        .out = "vres.osdi",
    }};
    {
        var c = try b.cfg(&sim, 2);
        c.openvaf = "openvaf-not-installed";
        var r = run.Runner.init(&b.ctx, c);
        defer r.deinit();
        try b.runAll(&r, &srcs);
        try std.testing.expectEqual(run_entity.State.failed, b.state(0));
        try std.testing.expectEqual(run_entity.State.failed, b.state(1));
        const msg = b.message(0);
        try std.testing.expect(std.mem.indexOf(u8, msg, "openvaf-not-installed") != null);
        try std.testing.expect(std.mem.indexOf(u8, msg, "not found") != null);
        try std.testing.expect(std.mem.indexOf(u8, msg, "vres.va") != null);
    }
    var b2: Bed = undefined;
    try b2.init(2);
    defer b2.deinit();
    try b2.put("vres.va", "module vres; endmodule\n");
    var c = try b2.cfg(&sim, 1);
    c.openvaf = try b2.exe("fake-openvaf", "echo run >> \"$1.count\"\ncp \"$1\" \"$3\"\n");
    var r = run.Runner.init(&b2.ctx, c);
    defer r.deinit();
    try b2.runAll(&r, &srcs);
    try std.testing.expectEqual(run_entity.State.done, b2.state(0));
    try std.testing.expectEqual(run_entity.State.done, b2.state(1));
    for ([_][]const u8{ "run/0/vres.osdi", "run/1/vres.osdi" }) |f|
        try std.Io.Dir.cwd().access(io, try b2.path(f), .{});
    try std.testing.expectEqualStrings("run\n", try b2.read("vres.va.count"));
}

test "models of one name in one run are compiled apart, and each job gets its own" {
    const Case = struct { sources.Tool, []const u8 };
    const cases = [_]Case{
        .{ .openvaf, "amp.osdi" }, .{ .iverilog, "amp.vvp" }, .{ .copy, "amp.va" },
        .{ .copy, "amp.v" },       .{ .copy, "amp.sv" },
    };
    // Two impls of one cell, then one file name in two folders.
    const words = [_][]const u8{ "low", "high", "one", "two" };
    // One worker runs the jobs in turn, four at once.
    for (cases) |case| for ([_]u16{ 1, 4 }) |workers| {
        const tool, const out = case;
        var b: Bed = undefined;
        try b.init(words.len);
        defer b.deinit();
        const a = b.arena.allocator();
        const sim = try fakeSim(a);
        var c = try b.cfg(&sim, workers);
        c.openvaf = try b.exe("fake-openvaf", "sleep 0.1\ncp \"$1\" \"$3\"\n");
        c.iverilog = try b.exe("fake-iverilog", "sleep 0.1\ncp \"$3\" \"$2\"\n");
        var r = run.Runner.init(&b.ctx, c);
        defer r.deinit();
        for (words, 0..) |word, j| {
            const text = try std.fmt.allocPrint(a, "module amp; // {s}\nendmodule\n", .{word});
            const file = try std.fmt.allocPrint(a, "{s}/amp.va", .{word});
            if (j >= 2) try b.put(file, text);
            const srcs = [_]Source{.{
                .tool = tool,
                .origin = if (j < 2)
                    .{ .body = text }
                else
                    .{ .file = .{ .lib = 0, .path = file } },
                .out = out,
            }};
            const deck = "printf '.param R=1\\n.end\\n' > netlist.cir\n";
            try r.submit(&b.jobs, &b.results, @intCast(j), deck, &srcs);
        }
        try r.wait(&b.plan, &b.jobs, &b.results, &b.finished);
        for (words, 0..) |word, j| {
            try std.testing.expectEqualStrings("", b.message(@intCast(j)));
            const got = try b.read(try std.fmt.allocPrint(a, "run/{d}/{s}", .{ j, out }));
            try std.testing.expect(std.mem.indexOf(u8, got, word) != null);
        }
    };
}

test "VerA in OpenVAF's place is told to make OSDI" {
    var b: Bed = undefined;
    try b.init(1);
    defer b.deinit();
    const sim = try fakeSim(b.arena.allocator());
    var c = try b.cfg(&sim, 1);
    c.openvaf = try b.exe("vera", "[ \"$4\" = --emit-osdi ] || exit 9\ncp \"$1\" \"$3\"\n");
    var r = run.Runner.init(&b.ctx, c);
    defer r.deinit();
    const body = "module va(A); endmodule\n";
    try b.runAll(&r, &.{.{ .tool = .openvaf, .origin = .{ .body = body }, .out = "va.osdi" }});
    try std.testing.expectEqualStrings("", b.message(0));
    try std.testing.expectEqualStrings(body, try b.read("run/0/va.osdi"));
}

test "a body is compiled with Icarus's argument order; a failure says why" {
    var b: Bed = undefined;
    try b.init(1);
    defer b.deinit();
    const a = b.arena.allocator();
    const sim = try fakeSim(a);
    var c = try b.cfg(&sim, 1);
    c.iverilog = try b.exe("fake-iverilog", "[ \"$1\" = -o ] || exit 9\ncp \"$3\" \"$2\"\n");
    c.openvaf = try b.exe("bad-openvaf", "echo 'syntax error at line 1' >&2\nexit 2\n");
    const srcs = [_]Source{.{
        .tool = .iverilog,
        .origin = .{ .body = "module vb(A, B);\nendmodule\n" },
        .out = "vb.vvp",
    }};
    var r = run.Runner.init(&b.ctx, c);
    defer r.deinit();
    try b.runAll(&r, &srcs);
    try std.testing.expectEqual(run_entity.State.done, b.state(0));
    try std.testing.expectEqualStrings("module vb(A, B);\nendmodule\n", try b.read("run/0/vb.vvp"));
    var b2: Bed = undefined;
    try b2.init(1);
    defer b2.deinit();
    var c2 = c;
    c2.dir = try b2.path("run");
    c2.cache = try b2.path("cache");
    const bad = [_]Source{.{ .tool = .openvaf, .origin = .{ .body = "x\n" }, .out = "m.osdi" }};
    var r2 = run.Runner.init(&b2.ctx, c2);
    defer r2.deinit();
    try b2.runAll(&r2, &bad);
    // The cache gives each text a directory of its own.
    const head = try std.fmt.allocPrint(a, "syntax error at line 1: `{s}` on {s}/", .{
        c.openvaf, c2.cache,
    });
    const tail = "/m.va failed (exit status: 2)";
    const got = b2.message(0);
    try std.testing.expect(std.mem.startsWith(u8, got, head));
    try std.testing.expectEqualStrings(tail, got[head.len + 16 ..]);
}

test "a source that does not compile fails its job with the compiler's first message and line" {
    for ([_][2][]const u8{
        .{ "openvaf", "bad.va:9: unexpected token 'end'; expected ';' (and 1 more)" },
        .{ "icarus", "e.v:3: Unable to bind wire/reg/memory `b' in `d' (and 3 more)" },
    }) |case| {
        var b: Bed = undefined;
        try b.init(1);
        defer b.deinit();
        const a = b.arena.allocator();
        const sim = try fakeSim(a);
        var c = try b.cfg(&sim, 1);
        const cwd = try std.process.currentPathAlloc(io, a);
        const says = try std.fmt.allocPrint(
            a,
            "cat '{s}/tests/fixtures/run/compilers/{s}.log' >&2\nexit 65\n",
            .{ cwd, case[0] },
        );
        c.openvaf = try b.exe("openvaf", says);
        const src: Source = .{ .tool = .openvaf, .origin = .{ .body = "x\n" }, .out = "m.osdi" };
        var r = run.Runner.init(&b.ctx, c);
        defer r.deinit();
        try b.runAll(&r, &.{src});
        // First, before any path: Results shows the start of a message, as much as fits.
        const head = try std.fmt.allocPrint(a, "{s}: `{s}` on ", .{ case[1], c.openvaf });
        try std.testing.expect(std.mem.startsWith(u8, b.message(0), head));
        try std.testing.expect(std.mem.endsWith(u8, b.message(0), " failed (exit status: 65)"));
    }
}

test "a simulator that compiles the source itself: its job fails with the compiler's message" {
    var b: Bed = undefined;
    try b.init(1);
    defer b.deinit();
    const a = b.arena.allocator();
    const cwd = try std.process.currentPathAlloc(io, a);
    const says = "echo 'Simulating: x'; cat '{s}/tests/fixtures/run/compilers/openvaf.log'; exit 1";
    const script = try std.fmt.allocPrint(a, says, .{cwd});
    const fake = try fakeSim(a);
    const sim: run.SimDesc = .{
        .name = "vacask",
        .grammar = "ngspice",
        .program = "sh",
        .args = try a.dupe([]const u8, &.{ "-c", script }),
        .raw = fake.raw,
    };
    var r = run.Runner.init(&b.ctx, try b.cfg(&sim, 1));
    defer r.deinit();
    try b.runAll(&r, &.{});
    const want = "`sh` exited with exit status: 1: bad.va:9: unexpected token 'end'; expected ';'";
    try std.testing.expect(std.mem.startsWith(u8, b.message(0), want));
}

test "an output follows its includes, and a compiler that failed leaves none" {
    var dir: Bed = undefined; // the project and its cache, one run after another
    try dir.init(1);
    defer dir.deinit();
    const srcs = [_]Source{.{
        .tool = .openvaf,
        .origin = .{ .file = .{ .lib = 0, .path = "va/m.va" } },
        .out = "m.osdi",
    }};
    try dir.put("va/m.va", "`include \"gain.vh\"\nmodule m; endmodule\n");
    // Writes half of its output and fails, then compiles (the include is in the output).
    const bad = "echo half > \"$3\"\nexit 1\n";
    const good = "cat \"$(dirname \"$1\")/gain.vh\" \"$1\" > \"$3\"\n";
    for ([_][3][]const u8{
        .{ "`define G 2\n", bad, "" },
        .{ "`define G 2\n", good, "`define G 2\n" },
        .{ "`define G 5\n", good, "`define G 5\n" },
        .{ "`define G 2\n", "exit 1\n", "`define G 2\n" }, // there already
    }) |step| {
        try dir.put("va/gain.vh", step[0]);
        var b: Bed = undefined;
        try b.init(1);
        defer b.deinit();
        const sim = try fakeSim(b.arena.allocator());
        var c = try b.cfg(&sim, 1);
        c.cache = try dir.path("cache");
        c.lib_dirs = &.{dir.root};
        c.openvaf = try dir.exe("openvaf", step[1]);
        var r = run.Runner.init(&b.ctx, c);
        defer r.deinit();
        try b.runAll(&r, &srcs);
        if (step[2].len == 0) {
            try std.testing.expectEqual(run_entity.State.failed, b.state(0));
            continue;
        }
        try std.testing.expectEqualStrings("", b.message(0));
        try std.testing.expect(std.mem.startsWith(u8, try b.read("run/0/m.osdi"), step[2]));
    }
}

test "a job that needs two models of one name is refused; one text under two paths is one model" {
    const low = "module amp; // low\nendmodule\n";
    const Case = struct { sources.Tool, [2][]const u8, [2][]const u8, bool };
    // The second file of the third defines the module the first is loaded for.
    for ([_]Case{
        .{ .openvaf, .{ "amp.osdi", "amp.osdi" }, .{ low, "module amp; endmodule\n" }, true },
        .{ .iverilog, .{ "amp.vvp", "AMP.vvp" }, .{ low, "module amp; endmodule\n" }, true },
        .{ .copy, .{ "amp.va", "b.va" }, .{ low, "module Amp; endmodule module b;\n" }, true },
        .{ .iverilog, .{ "amp.vvp", "b.vvp" }, .{ low, "module amp; endmodule\n" }, false },
        .{ .openvaf, .{ "amp.osdi", "amp.osdi" }, .{ low, low }, false },
        .{ .openvaf, .{ "amp.osdi", "b.osdi" }, .{ low, "module b; endmodule // amp\n" }, false },
    }) |case| {
        const tool, const outs, const texts, const refused = case;
        var b: Bed = undefined;
        try b.init(1);
        defer b.deinit();
        const sim = try fakeSim(b.arena.allocator());
        var c = try b.cfg(&sim, 1);
        c.openvaf = try b.exe("openvaf", "cp \"$1\" \"$3\"\n");
        c.iverilog = try b.exe("iverilog", "cp \"$3\" \"$2\"\n");
        try b.put("one/x.va", texts[0]);
        try b.put("two/x.va", texts[1]);
        var srcs: [2]Source = undefined;
        for (&srcs, outs, [_][2][]const u8{
            .{ "one/x.va", "a:amp beh" }, .{ "two/x.va", "b:amp beh" },
        }) |*s, out, x| s.* = .{
            .tool = tool,
            .origin = .{ .file = .{ .lib = 0, .path = x[0] } },
            .out = out,
            .of = x[1],
        };
        var r = run.Runner.init(&b.ctx, c);
        defer r.deinit();
        try b.runAll(&r, &srcs);
        const why = b.message(0);
        try std.testing.expectEqual(refused, why.len > 0);
        if (refused) for ([_][]const u8{ "`amp`", "a:amp beh", "b:amp beh" }) |w| {
            try std.testing.expect(std.mem.indexOf(u8, why, w) != null);
        };
    }
}

test "a copied source takes its includes in their layout" {
    var b: Bed = undefined;
    try b.init(1);
    defer b.deinit();
    const a = b.arena.allocator();
    try b.put("va/vtop.va", "`include \"disciplines.vams\"\n`include \"macros.include\"\n" ++
        "// `include \"nope.inc\"\n`include \"sub/a.inc\"\nmodule vtop; endmodule\n");
    try b.put("va/macros.include", "`define M 1\n");
    try b.put("va/sub/a.inc", "`include \"b.inc\"\n");
    try b.put("va/sub/b.inc", "`define B 1\n");
    try b.put("va/nope.inc", "never copied\n");
    const check = "for f in vtop.va macros.include sub/a.inc sub/b.inc; do " ++
        "[ -f \"$f\" ] || { echo \"missing $f\" >&2; exit 5; }; done\n" ++
        "[ -e nope.inc ] && { echo 'copied a commented include' >&2; exit 6; }\n" ++
        "exec sh \"$0\" netlist.cir out.raw\n";
    const fake = try fakeSim(a);
    const sim: run.SimDesc = .{
        .name = "copy",
        .grammar = "ngspice",
        .program = "sh",
        .args = try a.dupe([]const u8, &.{ "-c", check, fake.args[0] }),
        .raw = &.{"out.raw"},
    };
    const srcs = [_]Source{.{
        .tool = .copy,
        .origin = .{ .file = .{ .lib = 0, .path = "va/vtop.va" } },
        .out = "vtop.va",
    }};
    var r = run.Runner.init(&b.ctx, try b.cfg(&sim, 1));
    defer r.deinit();
    try b.runAll(&r, &srcs);
    try std.testing.expectEqualStrings("", b.message(0));
    try std.testing.expectEqual(run_entity.State.done, b.state(0));
    // An include outside the source's directory, and a missing one, fail the job.
    try b.put("va2/x.va", "`include \"../up.h\"\n");
    try b.put("va3/y.va", "`include \"gone.h\"\n");
    for ([_][2][]const u8{
        .{ "va2/x.va", "includes \"../up.h\", outside the source's directory" },
        .{ "va3/y.va", "includes \"gone.h\": no file " },
    }) |c| {
        const res = try run.includes.includes(io, a, try b.path(c[0]));
        try std.testing.expect(std.mem.indexOf(u8, res.err, c[1]) != null);
    }
}

test "includes nest 16 deep, refuse the 17th, and end on a cycle" {
    var b: Bed = undefined;
    try b.init(1);
    defer b.deinit();
    const a = b.arena.allocator();
    // chain{n}/top.va includes c1.inc, which includes c2.inc, ... down to c{n}.inc.
    for ([_]u32{ 16, 17 }) |n| {
        const dir = try std.fmt.allocPrint(a, "chain{d}", .{n});
        try b.put(try std.fmt.allocPrint(a, "{s}/top.va", .{dir}), "`include \"c1.inc\"\n");
        for (1..n + 1) |k| {
            const text = if (k < n)
                try std.fmt.allocPrint(a, "`include \"c{d}.inc\"\n", .{k + 1})
            else
                "x\n";
            try b.put(try std.fmt.allocPrint(a, "{s}/c{d}.inc", .{ dir, k }), text);
        }
    }
    const ok = try run.includes.includes(io, a, try b.path("chain16/top.va"));
    try std.testing.expectEqual(@as(usize, 16), ok.ok.len);
    const deep = try run.includes.includes(io, a, try b.path("chain17/top.va"));
    try std.testing.expect(std.mem.indexOf(u8, deep.err, "includes nest deeper than 16") != null);
    try b.put("cyc/top.va", "`include \"p.inc\"\n");
    try b.put("cyc/p.inc", "`include \"q.inc\"\n");
    try b.put("cyc/q.inc", "`include \"p.inc\"\n");
    const cyc = (try run.includes.includes(io, a, try b.path("cyc/top.va"))).ok;
    try std.testing.expectEqual(@as(usize, 2), cyc.len);
    try std.testing.expectEqualStrings("p.inc", cyc[0]);
    try std.testing.expectEqualStrings("q.inc", cyc[1]);
}

test "without the netlist engine the job fails and says what to install" {
    var b: Bed = undefined;
    try b.init(1);
    defer b.deinit();
    const sim = try fakeSim(b.arena.allocator());
    var c = try b.cfg(&sim, 1);
    c.deck = null; // no bridge, and no plugin under the (empty) Python directories
    var r = run.Runner.init(&b.ctx, c);
    defer r.deinit();
    try r.submit(&b.jobs, &b.results, 0, "echo .end > netlist.cir\n", &.{});
    try r.wait(&b.plan, &b.jobs, &b.results, &b.finished);
    try std.testing.expectEqual(run_entity.State.failed, b.state(0));
    try std.testing.expect(std.mem.indexOf(u8, b.message(0), "engine is not installed") != null);
}
