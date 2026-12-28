//! The annotate spine (run from the repo root): every case
//! (`tests/fixtures/cli/annotate_spine.expected`, PROVENANCE part 3) on a fresh copy of the
//! annotate fixture project, its stdout, stderr and exit code compared line by line (an OS error
//! without ` (os error N)`), and the files a real run writes against the goldens. Also the argument
//! test.
// tidy: allow-file(missing-assertion, allocation-in-loop, missing-reserve) test code

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const platform = @import("../platform/platform.zig");
const annotate = @import("annotate.zig");

const gpa = testing.allocator;
const io = testing.io;
const FIX = "tests/fixtures/cli/annotate";

/// Copies `from` into `to`, recursively, leaving `golden/` out.
fn copyTree(a: Allocator, from: std.Io.Dir, to: std.Io.Dir) !void {
    var stack: std.ArrayList([]const u8) = .empty;
    try stack.append(a, "");
    // Bounded by the fixture's directories.
    while (stack.pop()) |rel| {
        var d = try from.openDir(io, if (rel.len == 0) "." else rel, .{ .iterate = true });
        defer d.close(io);
        var it = d.iterate();
        while (try it.next(io)) |e| {
            const sub = if (rel.len == 0)
                try a.dupe(u8, e.name)
            else
                try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, e.name });
            if (e.kind == .directory) {
                if (std.mem.eql(u8, sub, "golden")) continue;
                try to.createDirPath(io, sub);
                try stack.append(a, sub);
            } else {
                const bytes = try from.readFileAlloc(io, sub, a, .limited(1 << 22));
                try to.writeFile(io, .{ .sub_path = sub, .data = bytes });
            }
        }
    }
}

const Env = struct {
    a: Allocator,
    ctx: *const platform.Context,
    cwd: []const u8,
    out: *std.ArrayList(u8),
    tmp: *testing.TmpDir,
    dir: []const u8 = "",

    /// A fresh copy of the fixture project, its block opened in the dump.
    fn fresh(s: *Env, name: []const u8) !void {
        s.tmp.cleanup();
        s.tmp.* = testing.tmpDir(.{});
        var src = try std.Io.Dir.cwd().openDir(io, FIX, .{ .iterate = true });
        defer src.close(io);
        try copyTree(s.a, src, s.tmp.dir);
        s.dir = try std.fmt.allocPrint(s.a, "{s}/.zig-cache/tmp/{s}", .{ s.cwd, s.tmp.sub_path });
        try s.out.print(s.a, "== {s}\n", .{name});
    }

    fn run(s: *Env, argv: []const []const u8) !void {
        var r: annotate.Report = .{};
        try annotate.run(s.ctx, s.a, s.dir, argv, 7, &r);
        const joined = try std.mem.join(s.a, " ", argv);
        try s.out.print(s.a, "-- {s} => {d}\n", .{ joined, @backingInt(r.code) });
        const Buf = struct { []const u8, []const u8 };
        for ([_]Buf{ .{ "out", r.out.items }, .{ "err", r.err.items } }) |b| {
            var lines = std.mem.splitScalar(u8, b[1], '\n');
            while (lines.next()) |l| {
                if (l.len == 0 and lines.index == null) break;
                const t = try std.mem.replaceOwned(u8, s.a, l, s.dir, "<P>");
                try s.out.print(s.a, "{s}| {s}\n", .{ b[0], t });
            }
        }
    }

    fn read(s: *Env, name: []const u8) ![]u8 {
        return s.tmp.dir.readFileAlloc(io, name, s.a, .limited(1 << 22));
    }

    fn write(s: *Env, name: []const u8, data: []const u8) !void {
        try s.tmp.dir.writeFile(io, .{ .sub_path = name, .data = data });
    }
};

const REG = "schemify 1 shprim\n  prefix X\n\npin d[1:0] in -20 0\npin q out 20 0\n" ++
    "pin vdd inout 0 -20\n  inherit vdd!\n\nimpl beh spice\n  " ++
    "format spice \"X{name} {pins} reg_beh\"\n\nrect -10 -10 10 10\n";
const REG_PEX = ".subckt reg VDD q d[0] d[1]\nR1 d[0] q 1k\nR2 d[1] q 1k\nR3 VDD q 1k\n.ends reg\n";
const REG_TB = "schemify 1 shbench\n\ninst 0x0001 ./reg\n  at 0 0 R0\n  name X1\n\n" ++
    "label 0n0001 -20 0 R0 d[1:0]\nlabel 0n0002 20 0 R0 q\n";

fn cases(s: *Env) !void {
    try s.fresh("refusals");
    try s.run(&.{ "dp.shcomp", "dp.missing.spice" });
    try s.run(&.{ "dp.shcomp", "dp_layout.spice" });
    try s.run(&.{ "tb.shbench", "dp.magic.spice" });
    try s.run(&.{ "dp.shcomp", "nowhere.spice" });
    try s.run(&.{"dp.shcomp"});
    try s.run(&.{ "dp.shcomp", "dp.magic.spice", "--impl", "a b" });
    try s.run(&.{ "dp.shcomp", "dp.magic.spice", "--impl", "sch" });
    try s.fresh("magic");
    try s.run(&.{ "dp.shcomp", "dp.magic.spice", "--dry-run" });
    try s.run(&.{ "dp.shcomp", "dp.magic.spice" });
    for ([_][]const u8{ "dp.shcomp", "tb.shbench", "top_tb.shbench" }) |f| {
        try s.out.print(s.a, "file {s}\n{s}\n", .{ f, try s.read(f) });
    }
    try s.run(&.{ "dp.shcomp", "dp.gpurify.spice", "--dry-run" });
    const tb = try s.read("tb.shbench");
    const sch = try std.mem.replaceOwned(u8, s.a, tb, "cell ./dp pex", "cell ./dp sch");
    try s.write("tb.shbench", sch);
    try s.run(&.{ "dp.shcomp", "dp.magic.spice", "--dry-run" });
    try s.fresh("gpurify");
    try s.run(&.{ "dp.shcomp", "dp.gpurify.spice", "--dry-run" });
    try s.fresh("layout");
    try s.run(&.{
        "dp.shcomp", "dp_layout.spice", "--subckt", "dp_layout", "--dry-run", "--config", "lay",
        "--impl",    "lx",
    });
    try s.fresh("kit");
    const magic = try s.read("dp.magic.spice");
    const hvt = "VSS sky130_fd_pr__pfet_01v8_hvt";
    const at = std.mem.indexOf(u8, magic, "VSS sky130_fd_pr__nfet_01v8").?;
    const len = "VSS sky130_fd_pr__nfet_01v8".len;
    const swapped = try std.mem.concat(s.a, u8, &.{ magic[0..at], hvt, magic[at + len ..] });
    try s.write("dp.hvt.spice", swapped);
    try s.run(&.{ "dp.shcomp", "dp.hvt.spice", "--dry-run" });
    try s.write("schemify.project", "schemify 1 project\n\nset PDK_MODELS kit/none.lib.spice\n");
    try s.run(&.{ "dp.shcomp", "dp.hvt.spice", "--dry-run" });
    try s.fresh("bus");
    try s.write("reg.shprim", REG);
    try s.write("reg.pex.spice", REG_PEX);
    try s.write("reg_tb.shbench", REG_TB);
    try s.run(&.{ "reg.shprim", "reg.pex.spice", "--dry-run" });
}

fn fixture(a: Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 22));
}

fn normal(line: []const u8) []const u8 {
    const i = std.mem.indexOf(u8, line, " (os error ") orelse return line;
    return line[0..i];
}

test "golden: the annotate spine equals the golden" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HOME", "/home/u");
    try env.put("PATH", "/usr/bin:/bin");
    const ctx: platform.Context = .{ .io = io, .gpa = gpa, .environ = &env };
    var out: std.ArrayList(u8) = .empty;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Env = .{
        .a = a,
        .ctx = &ctx,
        .cwd = try std.process.currentPathAlloc(io, a),
        .out = &out,
        .tmp = &tmp,
    };
    try cases(&s);
    const want = try fixture(a, "tests/fixtures/cli/annotate_spine.expected");
    var w = std.mem.splitScalar(u8, want, '\n');
    var g = std.mem.splitScalar(u8, out.items, '\n');
    var n: u32 = 1;
    // Bounded by the longer text's lines.
    while (true) : (n += 1) {
        const x = w.next();
        const y = g.next();
        if (x == null and y == null) break;
        const xs = normal(x orelse "<end>");
        const ys = normal(y orelse "<end>");
        if (!std.mem.eql(u8, xs, ys)) {
            std.debug.print("line {d}:\n want {s}\n got  {s}\n", .{ n, xs, ys });
            return error.TestExpectedEqual;
        }
    }
}

test "golden: a real run writes the recorded files" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const ctx: platform.Context = .{ .io = io, .gpa = gpa, .environ = &env };
    var out: std.ArrayList(u8) = .empty;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(io, a);
    var s: Env = .{ .a = a, .ctx = &ctx, .cwd = cwd, .out = &out, .tmp = &tmp };
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "dp.magic.spice", "dp.shcomp", "dp.magic.shcomp" },
        .{ "dp.gpurify.spice", "dp.shcomp", "dp.gpurify.shcomp" },
        .{ "dp.magic.spice", "tb.shbench", "tb.shbench" },
        .{ "dp.magic.spice", "top_tb.shbench", "top_tb.shbench" },
    }) |c| {
        try s.fresh(c[0]);
        var r: annotate.Report = .{};
        try annotate.run(&ctx, a, s.dir, &.{ "dp.shcomp", c[0] }, 7, &r);
        try testing.expectEqual(.ok, r.code);
        const golden = try std.fmt.allocPrint(a, FIX ++ "/golden/{s}", .{c[2]});
        const want = try fixture(a, golden);
        try testing.expectEqualStrings(want, try s.read(c[1]));
    }
    try s.fresh("layout");
    var r: annotate.Report = .{};
    const layout = [_][]const u8{ "dp.shcomp", "dp_layout.spice", "--subckt", "dp_layout" };
    try annotate.run(&ctx, a, s.dir, &layout, 7, &r);
    const want = try fixture(a, FIX ++ "/golden/dp.layout.shcomp");
    try testing.expectEqualStrings(want, try s.read("dp.shcomp"));
    try s.fresh("dry");
    r = .{};
    try annotate.run(&ctx, a, s.dir, &.{ "dp.shcomp", "dp.magic.spice", "--dry-run" }, 7, &r);
    const dry = try fixture(a, FIX ++ "/golden/dry-run.magic.out");
    try testing.expectEqualStrings(dry, r.out.items);
    const ops = (try annotate.ops(&ctx, a, s.dir, "dp.shcomp", "dp.magic.spice", 7)).ok;
    try testing.expectEqual(3, ops.len);
}

test "args take two files and identifiers" {
    const full = [_][]const u8{
        "c.shcomp", "x.spice", "--impl", "lay", "--config", "pl", "--dry-run",
    };
    const ok = annotate.parseArgs(&full).?;
    try testing.expectEqualStrings("lay", ok.imp);
    try testing.expectEqualStrings("pl", ok.config);
    try testing.expect(ok.dry_run);
    const ok2 = annotate.parseArgs(&.{ "c.shcomp", "x.spice", "--subckt", "top" }).?;
    try testing.expectEqualStrings("pex", ok2.imp);
    try testing.expectEqualStrings("post", ok2.config);
    try testing.expectEqualStrings("top", ok2.subckt.?);
    for ([_][]const []const u8{
        &.{"c.shcomp"},
        &.{ "c.shcomp", "x.spice", "y.spice" },
        &.{ "c.shcomp", "x.spice", "--impl" },
        &.{ "c.shcomp", "x.spice", "--impl", "1x" },
        &.{ "c.shcomp", "x.spice", "--config", "a.b" },
        &.{ "c.shcomp", "x.spice", "--frob" },
    }) |bad| try testing.expectEqual(null, annotate.parseArgs(bad));
}
