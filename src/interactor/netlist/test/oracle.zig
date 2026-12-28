//! Every netlist SPRack writes from our builder scripts: each fixture document and the core
//! library's bench, for all 8 dialects, through the real `sprack` package, against the texts in
//! tests/fixtures/netlist/sprack/ (`SCHEMIFY_BLESS=1` rewrites them). A new SPRack, or a change of
//! our script, shows as a diff of the netlists. Needs the Python bundle (`SCHEMIFY_SPRACK`).
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop) test fixtures, built once per case

const std = @import("std");
const testing = std.testing;
const common = @import("common.zig");
const netlist = @import("../netlist.zig");
const core = @import("core.zig");
const gpa = common.gpa;
const List = std.ArrayList(u8);
const Dir = std.Io.Dir;

/// Writes the script of document `k` for `target` as `<name>.py` in `dir`, and its line of `run`.
fn script(
    dir: Dir,
    list: *List,
    pr: *const common.Proj,
    k: usize,
    name: []const u8,
    target: netlist.Dialect,
) !void {
    // Spectre reads the ngspice rows; every other target its own (espice and Verilog too).
    const source: netlist.Dialect = if (target == .spectre) .ngspice else target;
    var e = try common.elaborate(pr, k, source);
    defer e.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var s: netlist.Script = .{};
    defer s.deinit(gpa);
    var map: netlist.NameMap = .{};
    defer map.deinit(gpa);
    try netlist.emitScript(gpa, &arena, &e, .{ .source = source }, &s, &map);
    var deck: List = .empty;
    defer deck.deinit(gpa);
    try s.finish(gpa, "n.out", target.asStr(), &deck);
    const file = try std.fmt.allocPrint(arena.allocator(), "{s}.{s}.py", .{ name, target.asStr() });
    try dir.writeFile(testing.io, .{ .sub_path = file, .data = deck.items });
    try list.print(gpa, "{s}.{s}\n", .{ name, target.asStr() });
}

/// Runs each script the arguments name, one process for all: `@@@ <case>`, then the netlist it
/// wrote, or the last line of why it wrote none.
const RUN =
    \\import os, runpy, sys
    \\for case in open("cases").read().split():
    \\    if os.path.exists("n.out"): os.remove("n.out")
    \\    print("@@@", case)
    \\    try:
    \\        runpy.run_path(case + ".py", run_name="__main__")
    \\        text = open("n.out", encoding="utf-8").read()
    \\    except Exception as e:
    \\        text = "FAILS " + str(e)
    \\    print(text.rstrip("\n"))
;

fn check(target: netlist.Dialect) !void {
    const sprack = testing.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    var files = try common.fixtures();
    defer common.freeFixtures(&files);
    var pr = try common.Proj.init(&files);
    defer pr.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cases: List = .empty;
    defer cases.deinit(gpa);
    for (common.fixture_names, 0..) |name, k| try script(tmp.dir, &cases, &pr, k, name, target);
    // The bundled core library: every core device in one bench (test/core.zig).
    const b = try core.bench(&core.devices);
    defer gpa.free(b);
    var cp = try core.project(b);
    defer cp.deinit();
    try script(tmp.dir, &cases, &cp, core.top(&cp), "core_tb", target);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "cases", .data = cases.items });
    var env = try testing.environ.createMap(gpa);
    defer env.deinit();
    try env.put("PYTHONPATH", sprack);
    const r = try std.process.run(gpa, testing.io, .{
        .argv = &.{ "python3", "-c", RUN },
        .cwd = .{ .dir = tmp.dir },
        .environ_map = &env,
        .stdout_limit = .limited(64 << 20),
    });
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    errdefer std.debug.print("{s}\n", .{r.stderr});
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
    var buf: [96]u8 = undefined;
    const file = try std.fmt.bufPrint(&buf, "sprack/{s}.golden", .{target.asStr()});
    if (testing.environ.getPosix("SCHEMIFY_BLESS") != null) {
        var path: [160]u8 = undefined;
        const at = try std.fmt.bufPrint(&path, "tests/fixtures/netlist/{s}", .{file});
        return Dir.cwd().writeFile(testing.io, .{ .sub_path = at, .data = r.stdout });
    }
    const want = try common.readFixture(file);
    defer gpa.free(want);
    try testing.expectEqualStrings(want, r.stdout);
}

test "SPRack's ngspice netlists of our scripts equal the goldens" {
    try check(.ngspice);
}

test "SPRack's xyce netlists of our scripts equal the goldens" {
    try check(.xyce);
}

test "SPRack's cdl netlists of our scripts equal the goldens" {
    try check(.cdl);
}

test "SPRack's hspice netlists of our scripts equal the goldens" {
    try check(.hspice);
}

test "SPRack's ltspice netlists of our scripts equal the goldens" {
    try check(.ltspice);
}

test "SPRack's spectre netlists of our scripts equal the goldens" {
    try check(.spectre);
}

test "SPRack's espice netlists of our scripts equal the goldens" {
    try check(.espice);
}

test "SPRack's verilog netlists of our scripts equal the goldens" {
    try check(.verilog);
}
