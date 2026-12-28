//! Wrapper discovery, corner paths and the runner without SPRack: installed wrappers are read,
//! refused without consent or with a bad file, and ordered by name; relative corner paths resolve
//! against the bench, the project or home; and the runner drives a fake deck step (`sh deck.py`)
//! and a fake simulator through platform's deadline child: values recorded, a failing deck and a
//! timed-out simulator fail their jobs with the texts. Run from the repo root.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const platform = @import("../platform/platform.zig");
const run_entity = @import("../../entity/run/run.zig");
const run = @import("run.zig");
const fake_deck = @import("test_fake_deck.zig");
const wrappers = @import("wrappers.zig");
const tools = @import("tools.zig");
const sources = @import("sources.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;

fn tmpRoot(a: std.mem.Allocator, t: *std.testing.TmpDir) ![]const u8 {
    const cwd = try std.process.currentPathAlloc(io, a);
    return std.fmt.allocPrint(a, "{s}/.zig-cache/tmp/{s}", .{ cwd, t.sub_path });
}

fn put(dir: []const u8, name: []const u8, data: []const u8) !void {
    var b: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&b, "{s}/{s}", .{ dir, name });
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

const espice =
    \\schemify 1 simulator
    \\name espice
    \\grammar grammar/espice.spgrammar
    \\program espice
    \\args -b -r {raw} {netlist}
    \\raw out.raw
    \\raw_format spice3
    \\
;

test "wrappers: consented ones by name, the rest refused with a reason" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const root = try tmpRoot(a, &t);
    const dir = struct {
        fn f(x: std.mem.Allocator, r: []const u8, n: []const u8) ![]const u8 {
            return std.fmt.allocPrint(x, "{s}/{s}", .{ r, n });
        }
    }.f;
    try put(try dir(a, root, "es"), wrappers.RECORDS, espice);
    const va = try std.mem.replaceOwned(u8, a, espice, "espice", "mini2");
    try put(try dir(a, root, "va"), wrappers.RECORDS, va);
    const ng = try std.mem.replaceOwned(u8, a, espice, "name espice", "name ngspice");
    try put(try dir(a, root, "ng"), wrappers.RECORDS, ng);
    const installed = [_]wrappers.Installed{
        .{ .name = "mini2", .dir = try dir(a, root, "va") },
        .{ .name = "espice", .dir = try dir(a, root, "es") },
        .{ .name = "ng", .dir = try dir(a, root, "ng") },
        .{ .name = "missing", .dir = try dir(a, root, "none") },
        .{ .name = "sneaky", .dir = try dir(a, root, "es") },
    };
    const f = try wrappers.discover(io, a, &installed, &.{ "mini2", "espice", "ng", "missing" });
    try std.testing.expectEqual(2, f.descs.len);
    try std.testing.expectEqualStrings("espice", f.descs[0].name);
    try std.testing.expectEqualStrings("mini2", f.descs[1].name);
    try std.testing.expectEqualStrings(try dir(a, root, "es"), f.python_path[0]);
    const ends = std.mem.endsWith;
    try std.testing.expect(ends(u8, f.descs[0].grammar, "/es/grammar/espice.spgrammar"));
    try std.testing.expectEqual(3, f.refused.len);
    try std.testing.expect(ends(u8, f.refused[0], "simulator.records: No such file or directory"));
    try std.testing.expect(ends(u8, f.refused[1], "simulator.records:2: name `ngspice` is taken"));
    try std.testing.expectEqualStrings(
        "sneaky: not consented (a simulator wrapper runs Python)",
        f.refused[2],
    );
    try std.testing.expect(wrappers.find(&f, "ngspice") == run.tools.builtin("ngspice"));
    try std.testing.expectEqualStrings("mini2", wrappers.find(&f, "mini2").?.name);
}

test "a wrapper package with its own grammar reads, and lists beside the built-ins once consented" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try std.process.currentPathAlloc(io, a);
    const dir = try std.fmt.allocPrint(a, "{s}/tests/fixtures/run/wrapper_mini", .{cwd});
    const installed = [_]wrappers.Installed{.{ .name = "minisim", .dir = dir }};
    const off = try wrappers.discover(io, a, &installed, &.{});
    try std.testing.expectEqual(0, off.descs.len);
    try std.testing.expectEqualStrings(
        "minisim: not consented (a simulator wrapper runs Python)",
        off.refused[0],
    );
    const f = try wrappers.discover(io, a, &installed, &.{"minisim"});
    try std.testing.expectEqual(0, f.refused.len);
    const d = wrappers.find(&f, "minisim").?;
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/mini.spgrammar", .{dir}), d.grammar);
    try std.testing.expectEqualStrings("minisim", d.program);
    try std.testing.expectEqualStrings("{netlist}", d.args[0]);
    try std.testing.expectEqualStrings("out.raw", d.raw[0]);
    try std.testing.expectEqual(run_entity.simulator.RawFormat.spice3, d.raw_format);
}

test "VACASK is a built-in row: Verilog-A is copied, each analysis names its raw file" {
    const d = tools.builtin("vacask").?;
    try std.testing.expectEqualStrings("vacask", d.grammar);
    try std.testing.expectEqualStrings("{netlist}", d.args[0]);
    try std.testing.expectEqualStrings("op1.raw", d.raw[0]);
    try std.testing.expectEqualStrings("tran1.raw", d.raw[3]);
    try std.testing.expectEqual(run_entity.simulator.VerilogA.hdl, d.veriloga);
}

test "corner paths: relative ones resolve against the bench, absolute ones stay" {
    for ([_]struct { []const u8, bool }{
        .{ "m.lib", true },      .{ "/m.lib", false },    .{ "~/m", false }, .{ "$PDK/m", false },
        .{ "C:\\m.lib", false }, .{ "\"m.lib\"", false }, .{ "", false },
    }) |c| try std.testing.expectEqual(c[1], sources.relative(c[0]));
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const bench = "schemify 1 shbench\n\ncorner tt\n  lib models/x.lib tt\n  include /abs/y.inc\n";
    var diags: std.ArrayList(@import("../../entity/format/format.zig").Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try doc.project.Project.init(gpa, null, null, 7, &diags);
    defer p.deinit(gpa);
    const o = try p.open(gpa, "", "tb.shbench", bench, null, &diags);
    gpa.free(o.diags);
    var e = try elab.elaborateTop(gpa, &p, o.handle, .{
        .corner = "tt",
        .dialect = .ngspice,
    }, elab.no_funcs);
    defer e.deinit(gpa);
    const dirs: sources.Dirs = .{ .base = "/b", .project = "/p", .home = "/h" };
    const n = try sources.resolveCorners(gpa, a, &e, dirs);
    try std.testing.expectEqual(1, n);
    const args = e.bench.corner_args.items;
    try std.testing.expectEqualStrings("/b/models/x.lib", e.names.get(args[0]));
    try std.testing.expectEqualStrings("tt", e.names.get(args[1]));
    try std.testing.expectEqualStrings("/abs/y.inc", e.names.get(args[2]));
}

/// The fake simulator: `.param R=` of the netlist, v(out) linear from 0 to R over 1 s.
const fake =
    \\R=$(sed -n 's/^\.param R=//p' "$1")
    \\printf 'Title: fake\nPlotname: Transient Analysis\nFlags: real\n' > "$2"
    \\printf 'No. Variables: 2\nNo. Points: 2\nVariables:\n 0 time time\n' >> "$2"
    \\printf ' 1 v(out) voltage\nValues:\n0 0\n 0\n1 1\n %s\n' "$R" >> "$2"
;

test "runner: a fake deck step and simulator record values; failures name their cause" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var why: std.ArrayList(u8) = .empty;
    const bench_path = "tests/fixtures/run/rc/tb.shbench";
    const bench_text = try std.Io.Dir.cwd().readFileAlloc(io, bench_path, a, .limited(1 << 20));
    var d = try doc.Document.fromText(gpa, bench_text, 7, &why);
    defer d.deinit(gpa);
    var err: run_entity.PlanError = .{};
    const plan = try run_entity.plan.read(a, &d, &err);
    var jobs = run_entity.Jobs.init(gpa);
    defer jobs.deinit(gpa);
    try run_entity.jobs.expand(gpa, a, &plan, .{ .sweeps = &.{"rsw"} }, &jobs, &err);
    try std.testing.expectEqual(3, jobs.len());
    var results = try run_entity.Results.init(gpa, &plan, @splat(1));
    defer results.deinit(gpa);
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const sim: run.SimDesc = .{
        .name = "fake",
        .grammar = "ngspice",
        .program = "sh",
        .args = &.{ "-c", fake, "fake", "{netlist}", "{raw}" },
        .raw = &.{"out.raw"},
    };
    var env = try std.testing.environ.createMap(a);
    const ctx: platform.Context = .{ .io = io, .gpa = gpa, .environ = &env };
    var r = run.Runner.init(&ctx, .{
        .sim = &sim,
        .deck = fake_deck.door,
        .python_path = &.{},
        .dir = try std.fmt.allocPrint(a, "{s}/run", .{try tmpRoot(a, &t)}),
        .workers = 2,
        .timeout_ms = 2000,
    });
    defer r.deinit();
    const decks = [_][]const u8{
        "printf '.param R=0.5\\n.end\\n' > netlist.cir\n",
        "echo 'no sprack here' >&2; exit 3\n",
        "printf '.param R=2\\n.end\\n' > netlist.cir\n",
    };
    for (decks, 0..) |deck, j| try r.submit(&jobs, &results, @intCast(j), deck, &.{});
    var finished: std.ArrayList(u32) = .empty;
    defer finished.deinit(gpa);
    try r.wait(&plan, &jobs, &results, &finished);
    try std.testing.expectEqual(3, finished.items.len);
    const v1m = plan.output("v1m").?;
    try std.testing.expectEqual(run_entity.State.done, jobs.state.items[0]);
    try std.testing.expectApproxEqAbs(0.5e-3, results.valueOf(0, v1m).?, 1e-12);
    try std.testing.expectEqual(run_entity.State.failed, jobs.state.items[1]);
    const msg = results.error_message.items[0];
    const want = "deck.py exited with exit status: 3: no sprack here (see ";
    try std.testing.expect(std.mem.startsWith(u8, msg, want));
    try std.testing.expectEqual(run_entity.State.done, jobs.state.items[2]);
    try std.testing.expectApproxEqAbs(2e-3, results.valueOf(2, v1m).?, 1e-12);
}

test "runner: a simulator past its deadline is killed and its job fails" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var jobs = run_entity.Jobs.init(gpa);
    defer jobs.deinit(gpa);
    var err: run_entity.PlanError = .{};
    _ = try jobs.push(gpa, .{}, &err);
    const plan: run_entity.Plan = .{};
    var results = try run_entity.Results.init(gpa, &plan, @splat(1));
    defer results.deinit(gpa);
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const sim: run.SimDesc = .{
        .name = "slow",
        .grammar = "ngspice",
        .program = "sleep",
        .args = &.{"5"},
        .raw = &.{"out.raw"},
    };
    var env = try std.testing.environ.createMap(a);
    const ctx: platform.Context = .{ .io = io, .gpa = gpa, .environ = &env };
    var r = run.Runner.init(&ctx, .{
        .sim = &sim,
        .deck = fake_deck.door,
        .python_path = &.{},
        .dir = try std.fmt.allocPrint(a, "{s}/run", .{try tmpRoot(a, &t)}),
        .timeout_ms = 150,
    });
    defer r.deinit();
    try r.submit(&jobs, &results, 0, "echo '.end' > netlist.cir\n", &.{});
    var finished: std.ArrayList(u32) = .empty;
    defer finished.deinit(gpa);
    try r.wait(&plan, &jobs, &results, &finished);
    try std.testing.expectEqual(run_entity.State.failed, jobs.state.items[0]);
    try std.testing.expectEqualStrings("timed out after 150ms", results.error_message.items[0]);
}

test {
    std.testing.refAllDecls(sources);
    std.testing.refAllDecls(wrappers);
}
