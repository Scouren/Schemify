//! The built-in layout checks plugin (`checks_plugin`) through the bridge, started as the
//! app starts it: it provides `layout.check` and `layout.view`, and a DRC request runs
//! `klayout -b -r <script>` on a GDS and answers the evidence object. The run needs KLayout
//! (`KLAYOUT` names it, else `klayout` on `PATH`); without it the answer says it is not installed.
//! Skips without the Python bundle (`SCHEMIFY_SPRACK`).
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks

const std = @import("std");
const platform = @import("../../platform/platform.zig");
const bridge = @import("bridge.zig");

const t = std.testing;
const gpa = t.allocator;

const DRC = "source($input)\nreport(\"fixture\", $report)\n" ++
    "input(1, 0).width(5.um).output(\"m1.w\", \"layer 1 narrower than 5 um\")\n";

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "the checks plugin provides layout.check and runs a KLayout DRC script on a GDS" {
    const py = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const fixture = "tests/fixtures/layout/dp_synth.gds";
    const gds = try std.Io.Dir.cwd().readFileAlloc(t.io, fixture, a, .limited(1 << 20));
    try tmp.dir.createDirPath(t.io, ".schemify/tools/layout/dp");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".schemify/tools/layout/dp/dp.gds", .data = gds });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "drc.drc", .data = DRC });
    var env = try t.environ.createMap(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    const b = try bridge.Bridge.create(gpa);
    defer b.destroy();
    var notes: std.ArrayList([]const u8) = .empty;
    const n = try b.enableProcesses(&ctx, a, root, .{
        .specs = &.{.{ .name = "checks", .source = .{ .builtin = "checks" } }},
        .pydirs = &.{py},
        .notes = &notes,
    });
    if (n == 0) {
        for (notes.items) |note| std.debug.print("{s}\n", .{note});
        return error.PluginNotStarted;
    }
    try t.expectEqualStrings("checks.view", b.dyn().provider("layout.view").?.name);
    const row = b.dyn().provider("layout.check").?;
    try t.expectEqualStrings("checks.run", row.name);

    const klayout = env.get("KLAYOUT") orelse "";
    const args = try std.fmt.allocPrint(a, "{{\"tool\":\"klayout\",\"stage\":\"drc\"," ++
        "\"layout\":\".schemify/tools/layout/dp/dp.gds\",\"top\":\"dp\",\"deck\":\"drc.drc\"," ++
        "\"programs\":{{\"klayout\":{{\"path\":\"{s}\",\"host\":\"\"}}}}}}", .{klayout});
    const ticket = switch (try b.toolStart(row.source.package, row.name, args)) {
        .ok => |x| x,
        .err => |e| {
            std.debug.print("start: {s}\n", .{e});
            return error.NotStarted;
        },
    };
    const done = for (0..12000) |_| {
        if (try b.toolPoll(a, row.source.package, ticket)) |d| break d;
        t.io.sleep(.fromMilliseconds(5), .awake) catch {};
    } else return error.NeverEnded;
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const on_path = platform.process.onPath(t.io, &buf, "klayout", env.get("PATH"));
    if (klayout.len == 0 and !std.mem.startsWith(u8, on_path, "/")) {
        try t.expect(has(done.err, "klayout is not installed"));
        return;
    }
    if (done == .err) std.debug.print("layout.check: {s}\n", .{done.err});
    try t.expect(has(done.ok, "\"clean\":false"));
    try t.expect(has(done.ok, "\"m1.w\":12"));
    try t.expect(has(done.ok, "\"report\":\".schemify/tools/drc/dp/reports/dp.lyrdb\""));
}

test "with the kit readable, the plugin runs the kit's own sky130A DRC runset" {
    const py = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    const kit = t.environ.getPosix("SCHEMIFY_KIT_SKY130A") orelse return error.SkipZigTest;
    const klayout = t.environ.getPosix("KLAYOUT") orelse return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const fixture = "tests/fixtures/layout/rla_pair.gds";
    const gds = try std.Io.Dir.cwd().readFileAlloc(t.io, fixture, a, .limited(1 << 20));
    try tmp.dir.createDirPath(t.io, ".schemify/tools/layout/pair");
    const rel = ".schemify/tools/layout/pair/pair.gds";
    try tmp.dir.writeFile(t.io, .{ .sub_path = rel, .data = gds });
    var env = try t.environ.createMap(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    const b = try bridge.Bridge.create(gpa);
    defer b.destroy();
    var notes: std.ArrayList([]const u8) = .empty;
    // As the app does: the directory holding the project's kit is readable in the sandbox.
    const kit_root = std.fs.path.dirname(kit).?;
    _ = try b.enableProcesses(&ctx, a, root, .{
        .specs = &.{.{ .name = "checks", .source = .{ .builtin = "checks" } }},
        .pydirs = &.{py},
        .kit = &.{kit_root},
        .notes = &notes,
    });
    const row = b.dyn().provider("layout.check").?;
    const args = try std.fmt.allocPrint(a, "{{\"tool\":\"klayout\",\"stage\":\"drc\"," ++
        "\"layout\":\"{s}\",\"top\":\"pair\",\"pdk\":\"sky130A\",\"kit_dir\":\"{s}\"," ++
        "\"programs\":{{\"klayout\":{{\"path\":\"{s}\",\"host\":\"\"}}}}}}", .{
        rel, kit, klayout,
    });
    const ticket = (try b.toolStart(row.source.package, row.name, args)).ok;
    const done = for (0..60000) |_| {
        if (try b.toolPoll(a, row.source.package, ticket)) |d| break d;
        t.io.sleep(.fromMilliseconds(5), .awake) catch {};
    } else return error.NeverEnded;
    if (done == .err) std.debug.print("layout.check: {s}\n", .{done.err});
    try t.expect(has(done.ok, "libs.tech/klayout/drc/sky130A_mr.drc\""));
    try t.expect(has(done.ok, "\"clean\":false"));
    try t.expect(has(done.ok, "\"m1.1\":1") and has(done.ok, "\"m1.2\":1"));
}
