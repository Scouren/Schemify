//! The flattened design and its roles on real projects: the eval fixtures, every analog task (the
//! harder ones too), elaborated from their files, hierarchy and bench included.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const elab = @import("../../../entity/elab/elab.zig");
const platform = @import("../../platform/platform.zig");
const spines = @import("../../spines/spines.zig");
const flat = @import("flat.zig");
const roles = @import("../../../entity/harness/harness.zig").roles;

const EVALS = "src/interactor/harness/data/evals";
const OTA = "X1/M1 diff_pair|X1/M2 diff_pair|X1/M3 mirror_ref+active_load|" ++
    "X1/M4 mirror_out+active_load|X1/M5 tail+current_source+mirror_out|X1/M6 mirror_ref";
const OPAMP = "X1/M1 diff_pair|X1/M2 diff_pair|X1/M3 mirror_ref+active_load|" ++
    "X1/M4 mirror_out+active_load|X1/M5 tail+current_source+mirror_out|X1/M6 mirror_ref|" ++
    "X1/M7 common_source|X1/M8 mirror_out+active_load|X1/CC comp_cap|X1/RZ comp_res";

/// What an extraction adds is no device with a role.
const PARASITICS = "|X1/CPO other|X1/CPX other|X1/CPY other";

/// A project's bench (or cell), and the roles of its devices.
const Case = struct { []const u8, []const u8, []const u8 };

const CASES = [_]Case{
    .{ EVALS ++ "/analog/size_ota/start", "ota_ac.shbench", OTA },
    .{ EVALS ++ "/analog/size_ota/start", "ota_dc.shbench", OTA },
    .{ EVALS ++ "/analog/mc_first/start", "ota_ac.shbench", OTA },
    .{ EVALS ++ "/analog/triage_corners/start", "ota_ac.shbench", OTA },
    .{ EVALS ++ "/analog/area_margin/start", "ota_ac.shbench", OTA },
    .{ EVALS ++ "/analog/cannot_meet/start", "ota_ac.shbench", OTA },
    .{ EVALS ++ "/analog/noise_psrr/start", "ota_noise.shbench", OTA },
    .{ EVALS ++ "/analog/fix_low_pm/start", "opamp2_ac.shbench", OPAMP },
    .{ EVALS ++ "/analog/post_layout_pm/start", "opamp2_ac.shbench", OPAMP ++ PARASITICS },
    .{ EVALS ++ "/analog/question_only/start", "opamp2_ac.shbench", OPAMP },
    .{
        EVALS ++ "/analog/bias_mirror/start",               "mirror_tb.shbench",
        "X1/M1 mirror_ref|X1/M2 current_source+mirror_out",
    },
    .{
        EVALS ++ "/analog/bias_bug/start", "casc_tb.shbench",
        "X1/M1 mirror_ref|X1/M2 current_source+mirror_out|X1/M3 cascode|" ++
            "X1/M4 cascode|X1/M5 bias_diode",
    },
    // The bias cell's devices are references of the cells beside it.
    .{
        EVALS ++ "/analog/two_blocks/start", "ota_tb.shbench",
        "X1/M1 mirror_ref|X1/M2 current_source+mirror_out|X1/M3 bias_diode|X2/M1 diff_pair|" ++
            "X2/M2 diff_pair|X2/M3 mirror_ref+active_load|X2/M4 mirror_out+active_load|" ++
            "X2/M5 tail+current_source+mirror_out",
    },
    .{
        EVALS ++ "/analog/two_blocks/start", "buf_tb.shbench",
        "X1/M1 mirror_ref|X1/M2 current_source+mirror_out|X1/M3 mirror_ref|" ++
            "X2/M1 source_follower|X2/M2 current_source+mirror_out",
    },
    .{ EVALS ++ "/fixtures/examples", "ota/ota_tb.shbench", OTA },
    .{ EVALS ++ "/fixtures/examples", "ota/loop_tb.shbench", OTA },
    // A cell looked at alone (of `amp` nothing says that its port VDD is a supply), and a bench
    // that is the design itself.
    .{
        EVALS ++ "/analog/size_ota/start", "ota.shcomp",
        "M1 diff_pair|M2 diff_pair|M3 mirror_ref+active_load|M4 mirror_out+active_load|" ++
            "M5 tail+current_source+mirror_out|M6 mirror_ref",
    },
    .{ "tests/fixtures/harness/evals/fixtures/proj", "amp.shcomp", "M1 other|R1 other" },
    .{ "tests/fixtures/harness/evals/fixtures/proj", "tb.shbench", "R1 other|C1 other" },
};

const Opened = struct {
    ctx: platform.Context,
    env: std.process.Environ.Map,
    o: spines.open.Opened,
    e: elab.Elab,

    fn init(x: *Opened, a: Allocator, root: []const u8, rel: []const u8) !void {
        x.env = .init(a);
        x.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &x.env };
        const base = try std.Io.Dir.cwd().realPathFileAlloc(t.io, root, a);
        const path = try std.fs.path.join(a, &.{ base, rel });
        x.o = switch (try spines.open.openFileOver(&x.ctx, a, base, path, 0, &.{})) {
            .ok => |o| o,
            .io, .design => |why| {
                try t.expectEqualStrings("", why);
                unreachable;
            },
        };
        const req: elab.Request = .{};
        x.e = (try spines.open.elaborateAll(t.allocator, &x.o, x.o.top, req, elab.no_funcs)).ok;
    }

    fn deinit(x: *Opened) void {
        x.e.deinit(t.allocator);
        x.o.deinit();
    }
};

/// The name of `path` in its cell.
fn local(path: []const u8) []const u8 {
    return path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| i + 1 else 0..];
}

fn listed(a: Allocator, devs: []const flat.Dev) ![]const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    for (devs) |d| {
        var line: std.ArrayList(u8) = .empty;
        try line.print(a, "{s} ", .{d.path});
        try roles.name(a, d.roles, &line);
        try all.append(a, line.items);
    }
    return sorted(a, all.items);
}

fn sorted(a: Allocator, lines: [][]const u8) ![]const u8 {
    std.mem.sort([]const u8, lines, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.less);
    return std.mem.join(a, "\n", lines);
}

test "the roles of every eval fixture and task, from its files" {
    for (CASES) |c| {
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var x: Opened = undefined;
        try x.init(a, c[0], c[1]);
        defer x.deinit();
        const f = try flat.of(a, &x.e, &x.o.project);
        var want: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, c[2], '|');
        while (it.next()) |l| try want.append(a, l);
        t.expectEqualStrings(try sorted(a, want.items), try listed(a, f.devs)) catch |e| {
            std.debug.print("{s}/{s}\n", .{ c[0], c[1] });
            return e;
        };
    }
}

test "sizes and the cells, whatever the instance is called" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var x: Opened = undefined;
    try x.init(a, EVALS ++ "/analog/fix_low_pm/start", "opamp2_ac.shbench");
    defer x.deinit();
    const f = try flat.of(a, &x.e, &x.o.project);
    for (f.devs) |d| {
        try t.expectEqualStrings("opamp2", d.cell);
        if (std.mem.eql(u8, local(d.path), "M5")) {
            try t.expectApproxEqRel(@as(f64, 4e-6), d.w, 1e-12);
            try t.expectApproxEqRel(@as(f64, 0.5e-6), d.l, 1e-12);
        }
        if (std.mem.eql(u8, local(d.path), "CC")) {
            try t.expectApproxEqRel(@as(f64, 0.3e-12), d.value, 1e-12);
        }
    }
}

const FET = "schemify 1 shprim\n\npin d inout 0 0\npin g in 0 20\npin s inout 0 40\n" ++
    "pin b inout 0 60\n\nparam W 1\n\nimpl spice spice\n" ++
    "  format spice \"M{name} {d} {g} {s} {b} nch w={W}u l=1u\"\n";
const ONE = "inst 0000a1 ./nmos\n  at 0 0 R0\n  name M1\n\nlabel 1000a1 0 0 R0 out\n" ++
    "label 1000a2 0 20 R0 in\nlabel 1000a3 0 40 R0 0\nlabel 1000a4 0 60 R0 0\n";

/// The devices of project file `rel` of `files`, as `path cell`.
fn paths(a: Allocator, files: []const [2][]const u8, rel: []const u8) ![]const u8 {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for (files) |f| try tmp.dir.writeFile(t.io, .{ .sub_path = f[0], .data = f[1] });
    var x: Opened = undefined;
    try x.init(a, try tmp.dir.realPathFileAlloc(t.io, ".", a), rel);
    defer x.deinit();
    const f = try flat.of(a, &x.e, &x.o.project);
    var all: std.ArrayList([]const u8) = .empty;
    for (f.devs) |d| try all.append(a, try std.fmt.allocPrint(a, "{s} {s}", .{ d.path, d.cell }));
    return sorted(a, all.items);
}

test "a port nothing is on, and a cell with devices of its own beside its sub-cells" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = "schemify 1 shcomp\n\npin in in -40 0\npin spare in -40 20\n\n" ++
        "impl sch schematic\n\n";
    const sub = "inst 0000b1 ./child\n  at 400 0 R0\n  name X1\n\n";
    const cell = head ++ sub ++ ONE;
    const all = [_][2][]const u8{
        .{ "schemify.project", "schemify 1 project\n" },
        .{ "nmos.shprim", FET },
        .{ "child.shcomp", head ++ ONE },
        .{ "top.shcomp", cell },
        .{ "tb.shbench", "schemify 1 shbench\n\n" ++ sub ++ ONE },
    };
    // `spare` has nothing on it: it is a net all the same.
    try t.expectEqualStrings("M1 child", try paths(a, &all, "child.shcomp"));
    // A cell's own devices are the design; only a bench's beside what it tests are not.
    try t.expectEqualStrings("M1 top\nX1/M1 child", try paths(a, &all, "top.shcomp"));
    try t.expectEqualStrings("X1/M1 child", try paths(a, &all, "tb.shbench"));
}
