//! The topology and bench library (T14, T15) through the tool door, a real editor, the drawing
//! plugin and ngspice with level-1 models: every cell is staged, elaborates and simulates with
//! every device in saturation (what is dynamic or a switch does what it is for), every bench
//! measures. They need `ngspice` and SPRack (`SCHEMIFY_SPRACK`) and skip without.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const editor = @import("../../commands/editor.zig");
const expr = @import("../../../entity/expr/expr.zig");
const elab = @import("../../../entity/elab/elab.zig");
const jobs = @import("test_jobs.zig");
const staged = @import("test_staged.zig");
const library = @import("library.zig");
const editor_stage = @import("editor_stage.zig");
const drive = @import("../eval/drive.zig");
const Draw = @import("test_draw_plugin.zig").Draw;
const has = jobs.has;
const want = staged.want;

const MOS1 = " level=1 lambda=0.02 kf=1e-26 af=1 tox=4n cgso=0.2n cgdo=0.2n";
const MODELS = ".model nmos nmos" ++ MOS1 ++ " vto=0.4 kp=200u\n" ++
    ".model pmos pmos" ++ MOS1 ++ " vto=-0.4 kp=80u\n" ++
    ".model pnp pnp is=1e-16 bf=50\n";
const OTA = "VDD vdd 0 1.8\nVIP inp 0 dc 0.9 ac 1\nIB0 vdd ib 10u\n";
/// The loop closed at DC and open at 1 Hz: the gain says which input is which.
const SERVO = "LFB out inn 1e9\nCFB inn 0 1e9\n.ac dec 1 1 10\n.op\n";
const GAIN = "re(at(v(out), 1))";

/// How a cell is biased to be judged: the nets its ports are on when not their own names, the
/// cards, and what is true of the run besides the operating region.
const Bias = struct {
    name: []const u8,
    nets: []const [2][]const u8 = &.{},
    cards: []const u8,
    /// `waves.measure` expressions and their bounds.
    is: []const struct { []const u8, f64, f64 } = &.{},
    region: bool = true,
};

const GROUND = [_][2][]const u8{.{ "vss", "0" }};
const BIASES = [_]Bias{
    .{
        .name = "mirror",
        .nets = &GROUND,
        .cards = "I1 0 iin 10u\nV2 iout 0 0.6\n.op\n",
        .is = &.{.{ "-i(V2)", 9e-6, 11e-6 }},
    },
    .{
        .name = "cascode_mirror",
        .nets = &GROUND,
        .cards = "I1 0 iin 10u\nV2 iout 0 1.2\n.op\n",
        .is = &.{.{ "-i(V2)", 9.5e-6, 10.5e-6 }},
    },
    .{
        .name = "wide_swing_mirror",
        .nets = &GROUND,
        .cards = "I1 0 iin 10u\nI2 0 ib 10u\nV2 iout 0 0.6\n.op\n",
        .is = &.{.{ "-i(V2)", 9.5e-6, 10.5e-6 }},
    },
    .{ .name = "diff_pair", .nets = &GROUND, .cards = "VDD vdd 0 1.8\nV1 inp 0 0.91\n" ++
        "V2 inn 0 0.89\nVB vb 0 0.6\n" ++
        "R1 vdd outp 40k\nR2 vdd outn 40k\n.op\n", .is = &.{.{ "v(outp)-v(outn)", 0.02, 1 }} },
    .{ .name = "ota5t", .nets = &GROUND, .cards = OTA ++ SERVO, .is = &.{.{ GAIN, 50, 1e4 }} },
    .{ .name = "miller2", .nets = &GROUND, .cards = OTA ++ SERVO, .is = &.{.{ GAIN, 1e3, 1e7 }} },
    .{
        .name = "folded_cascode",
        .nets = &GROUND,
        .cards = OTA ++ "V3 vbp 0 1.2\nV4 vcp 0 0.96\nV5 vcn 0 0.79\n" ++ SERVO,
        .is = &.{.{ GAIN, 1e3, 1e7 }},
    },
    .{
        .name = "telescopic",
        .nets = &GROUND,
        .cards = "VDD vdd 0 1.8\nVIP inp 0 dc 0.8 ac 1\nIB0 vdd ib 10u\nV4 vcp 0 1.01\n" ++
            "V5 vcn 0 1.04\nVLS out x 0.4\nLFB x inn 1e9\nCFB inn 0 1e9\n.ac dec 1 1 10\n.op\n",
        .is = &.{.{ GAIN, 1e3, 1e7 }},
    },
    .{
        .name = "strongarm",
        .nets = &GROUND,
        .cards = "VDD vdd 0 1.8\nV1 inp 0 0.92\nV2 inn 0 0.9\n" ++
            "VC clk 0 pulse(0 1.8 1n 50p 50p 4n 10n)\n" ++
            "C1 outp 0 10f\nC2 outn 0 10f\n.tran 5p 8n\n",
        .is = &.{
            .{ "at(v(outp), 0.9n)", 1.7, 1.9 }, .{ "at(v(outn), 0.9n)", 1.7, 1.9 },
            .{ "at(v(outp), 4.5n)", 1.6, 1.9 }, .{ "at(v(outn), 4.5n)", -0.1, 0.1 },
        },
        .region = false,
    },
    .{
        .name = "bandgap_core",
        .nets = &GROUND,
        .cards = "VDD vdd 0 2.2\nEG vg 0 vb va 1000\n" ++
            ".nodeset v(vg)=1.4 v(va)=0.65 v(vb)=0.65\n.op\n",
        .is = &.{ .{ "v(vref)", 1.15, 1.4 }, .{ "v(va)-v(vb)", -2e-3, 2e-3 } },
    },
    .{
        .name = "beta_multiplier",
        .nets = &GROUND,
        .cards = "VDD vdd 0 1.8\n.nodeset v(vbn)=0.6 v(vbp)=1.2\n.op\n",
        .is = &.{.{ "op(\"X1/M1\", id)", 8e-6, 13e-6 }},
    },
    .{
        .name = "switch",
        .nets = &GROUND,
        .cards = "*@ triode X1/M1 X1/M2\nVDD vdd 0 1.8\nVE en 0 1.8\n" ++
            "VN enb 0 0\nVA a 0 0.9\nI1 b 0 1u\n.op\n",
        .is = &.{.{ "v(a)-v(b)", 0, 5e-3 }},
    },
};

/// The project, its editor and the drawing plugin.
const Fx = struct {
    f: staged.Fx,
    draw: Draw,

    fn init(x: *Fx) !void {
        try staged.ngspiceOrSkip();
        try x.f.init();
        errdefer x.f.deinit();
        const j = &x.f.j;
        x.draw = (try Draw.start(t.allocator, j.arena.allocator(), t.io, j.root, &j.env)).?;
        j.h.ports.plugin = x.draw.door();
        j.h.ports.dyn = &x.draw.dyn;
    }

    fn deinit(x: *Fx) void {
        x.f.deinit();
        x.draw.deinit();
    }

    fn print(x: *Fx, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(x.f.arena(), fmt, args);
    }

    /// Stages `cards` as code block `code` of bench `rel`.
    fn code(x: *Fx, rel: []const u8, name: []const u8, cards: []const u8) !void {
        const a = x.f.arena();
        var ops: std.ArrayList(u8) = .empty;
        try ops.print(a, "insert code {s} spice\n", .{name});
        var it = std.mem.tokenizeScalar(u8, cards, '\n');
        while (it.next()) |l| try ops.print(a, "  | {s}\n", .{l});
        const args = std.json.fmt(.{ .path = rel, .ops = ops.items, .label = "bias" }, .{});
        _ = try x.f.ok("edit.stage", try x.print("{f}", .{args}));
    }

    /// Stages instance X1 of `cell` with each port on the net `nets` says, else of its own name.
    fn place(x: *Fx, rel: []const u8, e: *const library.Entry, nets: []const [2][]const u8) !void {
        const a = x.f.arena();
        var line: std.ArrayList(u8) = .empty;
        try line.print(a, "X1 ./{s}", .{e.name});
        var it = std.mem.tokenizeScalar(u8, e.first("ports"), ' ');
        while (it.next()) |p| {
            const port = p[0..std.mem.indexOfScalar(u8, p, ':').?];
            const net = for (nets) |n| {
                if (std.mem.eql(u8, n[0], port)) break n[1];
            } else port;
            try line.print(a, " {s}={s}", .{ port, net });
        }
        const args = std.json.fmt(.{ .cell = rel, .set = .{line.items}, .label = "x1" }, .{});
        _ = try x.f.ok("netlist.stage", try x.print("{f}", .{args}));
    }

    /// The value `ex` has in the newest run of `bench`.
    fn value(x: *Fx, bench: []const u8, ex: []const u8) !f64 {
        const args = std.json.fmt(.{ .bench = bench, .expr = ex }, .{});
        const d = try x.f.ok("waves.measure", try x.print("{f}", .{args}));
        const key = "\"value\":";
        const at = (std.mem.indexOf(u8, d, key) orelse {
            std.debug.print("{s}: {s}\n", .{ ex, d }); // catch: no value is a failure
            return error.NoValue;
        }) + key.len;
        const end = std.mem.indexOfAnyPos(u8, d, at, ",}").?;
        return std.fmt.parseFloat(f64, d[at..end]);
    }
};

fn entry(name: []const u8) library.Entry {
    var it: library.Entries = .{};
    while (it.next()) |e| if (std.mem.eql(u8, e.name, name)) return e;
    unreachable;
}

test "T15: every cell is whole, and has a bias to be judged with" {
    var it: library.Entries = .{};
    var cells: usize = 0;
    var benches: usize = 0;
    while (it.next()) |e| {
        try t.expect(e.first("title").len > 0 and e.first("tags").len > 0);
        try t.expect(e.first("trap").len > 0 or e.kind == .bench);
        var refs = e.all("ref");
        while (refs.next()) |r| try t.expect(has(r, "https://"));
        if (e.kind == .bench) {
            benches += 1;
            for ([_][]const u8{ "roles", "inst", "output", "code" }) |k| {
                try t.expect(e.first(k).len > 0);
            }
            continue;
        }
        cells += 1;
        for ([_][]const u8{ "role", "limit" }) |k| try t.expect(e.first(k).len > 0);
        for (BIASES) |b| {
            if (std.mem.eql(u8, b.name, e.name)) break;
        } else return error.NoBias;
        var mos = e.all("mos");
        while (mos.next()) |m| {
            var w = std.mem.tokenizeScalar(u8, m, ' ');
            _ = w.next();
            const group = w.next().?;
            var groups = e.all("group");
            while (groups.next()) |g| {
                if (std.mem.startsWith(u8, g, group) and g[group.len] == ' ') break;
            } else return error.NoGroup;
            for (0..4) |_| try t.expect(w.next() != null);
        }
        // No kit and no typed width in the data.
        for ([_][]const u8{ "sky130", "gf180", "asap7", "tsmc", "w=", "W=" }) |x| {
            try t.expect(!has(e.body, x));
        }
    }
    try t.expectEqual(@as(usize, 12), cells);
    try t.expectEqual(@as(usize, 7), benches);
}

test "T15: every cell elaborates and simulates, each device in saturation" {
    var bad: usize = 0;
    for (BIASES) |b| {
        var x: Fx = undefined;
        try x.init();
        defer x.deinit();
        judge(&x, b) catch |e| {
            bad += 1;
            std.debug.print("{s}: {t}\n", .{ b.name, e }); // catch
        };
    }
    try t.expectEqual(@as(usize, 0), bad);
}

fn judge(x: *Fx, b: Bias) !void {
    const e = entry(b.name);
    const cell = try x.print("{s}.shcomp", .{b.name});
    const ask = "{{\"name\":\"{s}\",\"cell\":\"{s}\"}}";
    const r = try x.f.ok("topology.stage", try x.print(ask, .{ b.name, cell }));
    try want(r, "\"widths\":\"Id/jd");
    const bench = try x.print("{s}_tb.shbench", .{b.name});
    const op = "insert var UNUSED 0\n";
    const new = std.json.fmt(.{ .path = bench, .ops = op, .label = "bench" }, .{});
    _ = try x.f.ok("edit.stage", try x.print("{f}", .{new}));
    try x.place(bench, &e, b.nets);
    try x.code(bench, "bias", try x.print("{s}{s}", .{ b.cards, MODELS }));
    const done = try x.f.run("sim.run", try x.print("{{\"bench\":\"{s}\"}}", .{bench}));
    try want(done, "\"done\":1,\"failed\":0");
    if (b.region) {
        try want(done, "\"spec\":\"op.region\"");
        try want(done, "\"verdicts\":{\"pass\":1,\"fail\":0,\"unmeasured\":0}");
    }
    for (b.is) |m| {
        const v = try x.value(bench, m[0]);
        if (!(v >= m[1] and v <= m[2])) std.debug.print("{s}: {s} = {d}\n", .{ b.name, m[0], v });
        try t.expect(v >= m[1] and v <= m[2]);
    }
}

/// `gmid.w` of the level-1 models: W/L = Id gm/Id^2 / (2 kp).
fn square(_: ?*anyopaque, name: []const u8, args: []const expr.Value) ?elab.values.FuncResult {
    if (!std.mem.eql(u8, name, "gmid.w")) return null;
    var x: [3]f64 = undefined;
    for (&x, args[1..4]) |*o, v| o.* = switch (v) {
        .int => |i| @floatFromInt(i),
        .num => |n| n,
        else => return null,
    };
    const kp: f64 = if (args[0].str[0] == 'n') 200e-6 else 80e-6;
    return .{ .value = .{ .num = x[2] * x[1] * x[0] * x[0] / (2 * kp) } };
}

const CELL = "{\"name\":\"mirror\",\"cell\":\"m2.shcomp\",";
const BENCH = "{\"name\":\"ota_ol\",\"cell\":\"ota.shcomp\",";

const KIT = "schemify 1 shprim\n\npin D inout 20 -30\npin G in -20 0\npin S inout 20 30\n" ++
    "pin B in 20 0\n\n" ++
    "param L 0.5\n  unit um\nparam W 1\n  unit um\n\nimpl spice spice\n" ++
    "  format spice \"M{name} {D} {G} {S} {B} nmos w={W}u l={L}u\"\n";

test "T15: with a gm/Id table the widths ask it; a kit's own symbols take um and upper-case pins" {
    var x: Fx = undefined;
    try x.init();
    defer x.deinit();
    x.f.j.h.ports.funcs = .{ .callFn = square };
    try x.f.j.tmp.dir.writeFile(t.io, .{ .sub_path = "kitn.shprim", .data = KIT });
    const r = try x.f.ok("topology.stage", "{\"name\":\"mirror\",\"cell\":\"m1.shcomp\"," ++
        "\"nmos\":\"./kitn\",\"set\":[\"N=2\",\"gmid_m=8\"]}");
    try want(r, "\"widths\":\"gmid.w(");
    try want(r, "\"gmid_m=8\"");
    const read = try x.f.ok("netlist.read", "{\"cell\":\"m1.shcomp\"}");
    try want(read, "M1 ./kitn D=iin G=iin S=vss B=vss / W=W_m*1e6 L=L_m*1e6");
    try want(read, "m=N");
    // Refusals, each before anything is staged.
    for ([_][2][]const u8{
        .{ "{\"name\":\"nope\",\"cell\":\"m2.shcomp\"}", "no entry `nope`" },
        .{ "{\"name\":\"mirror\",\"cell\":\"m1.shcomp\"}", "m1.shcomp exists" },
        .{ "{\"name\":\"mirror\",\"cell\":\"ota.shcomp\"}", "ota.shcomp exists" },
        .{ "{\"name\":\"mirror\",\"cell\":\"m2.shbench\"}", "is a .shcomp path" },
        .{ "{\"name\":\"mirror\",\"cell\":\"../m2.shcomp\"}", "outside the project" },
        .{ CELL ++ "\"set\":[\"W=1u\"]}", "no variable `W`" },
        .{ CELL ++ "\"set\":[\"N=1\\ninsert inst a b\"]}", "one line each" },
        .{ CELL ++ "\"nmos\":\"core:res\"}", "four-terminal" },
        .{ CELL ++ "\"nmos\":\"./gone\"}", "no cell ./gone" },
        .{ "{\"name\":\"ota_ol\",\"cell\":\"m2.shcomp\"}", "no such cell" },
        .{ "{\"name\":\"ota_ol\",\"cell\":\"m1.shcomp\"}", "what are the ports iin iout" },
        .{ BENCH ++ "\"pins\":[\"inp=NOPE\"]}", "no port `NOPE`" },
        .{ BENCH ++ "\"pins\":[\"inp=INP / W=1\"]}", "role=port" },
        .{ BENCH ++ "\"specs\":[\"gain min\"]}", "min|max" },
        .{ BENCH ++ "\"specs\":[\"vos min 1\"]}", "no output `vos`" },
    }) |c| {
        const said = try x.f.err("topology.stage", c[0]);
        try want(said, c[1]);
        try t.expect(!has(said, "tell the person to reject"));
    }
}

test "T14: every bench measures a five-transistor OTA; the coverage names what no spec asks about" {
    var x: Fx = undefined;
    try x.init();
    defer x.deinit();
    _ = try x.f.ok("topology.stage", "{\"name\":\"ota5t\",\"cell\":\"amp5.shcomp\"}");
    const Is = struct { []const u8, f64, f64 };
    const Case = struct { name: []const u8, spec: []const u8, is: []const Is };
    for ([_]Case{
        .{ .name = "ota_ol", .spec = "pm min 45", .is = &.{
            .{ "gain_db", 25, 60 }, .{ "ugf", 5e6, 60e6 }, .{ "pm", 60, 100 }, .{ "bw", 1e4, 5e6 },
        } },
        .{ .name = "ota_step", .spec = "t_settle max 1u", .is = &.{
            .{ "overshoot_pct", -1, 30 }, .{ "t_settle", 1e-9, 5e-7 },
            .{ "err", -2e-3, 2e-3 },      .{ "idd", 25e-6, 35e-6 },
        } },
        .{ .name = "ota_slew", .spec = "sr_up min 1e6", .is = &.{
            .{ "sr_up", 5e6, 60e6 }, .{ "sr_down", 5e6, 60e6 },
        } },
        .{ .name = "ota_psrr", .spec = "psrr_db min 20", .is = &.{.{ "psrr_db", 20, 60 }} },
        .{ .name = "ota_cmrr", .spec = "cmrr_db min 20", .is = &.{.{ "cmrr_db", 60, 120 }} },
        .{ .name = "ota_noise", .spec = "vn_out_rms max 1m", .is = &.{
            .{ "vn_in", 1e-9, 1e-6 }, .{ "vn_out_rms", 1e-6, 1e-3 },
        } },
        .{ .name = "ota_loop", .spec = "", .is = &.{} },
    }) |c| {
        const bench = try x.print("amp5_{s}.shbench", .{c.name});
        const specs = if (c.spec.len > 0) try x.print("\"{s}\"", .{c.spec}) else "";
        const args = "{{\"name\":\"{s}\",\"cell\":\"amp5.shcomp\",\"specs\":[{s}]}}";
        const r = try x.f.ok("topology.stage", try x.print(args, .{ c.name, specs }));
        try want(r, try x.print("\"staged\":[\"{s}\"]", .{bench}));
        try x.code(bench, "models", MODELS);
        const q = try x.print("{{\"bench\":\"{s}\"}}", .{bench});
        if (c.is.len == 0) {
            const loop = try x.f.run("sim.stability", q);
            try want(loop, "\"pm_deg\":");
            continue;
        }
        const done = try x.f.run("sim.run", q);
        try want(done, "\"done\":1,\"failed\":0");
        try want(done, "\"fail\":0,\"unmeasured\":0");
        const read = try x.f.ok("results.read", q);
        for (c.is) |m| {
            const e = entry(c.name);
            var outs = e.all("output");
            const ex = while (outs.next()) |o| {
                var w = std.mem.tokenizeScalar(u8, o, ' ');
                if (!std.mem.eql(u8, w.next().?, m[0])) continue;
                _ = w.next();
                break w.rest();
            } else return error.NoOutput;
            const v = try x.value(bench, ex);
            const ok = v >= m[1] and v <= m[2];
            if (!ok) std.debug.print("{s} {s} = {d}: {s}\n", .{ c.name, m[0], v, read });
            try t.expect(ok);
        }
        if (!std.mem.eql(u8, c.name, "ota_noise")) continue;
        try want((try x.f.ok("waves.noise", q)), "\"inst\":\"X1/M");
    }
    // A bench is never staged over one that is there, staged or saved.
    const again = "{\"name\":\"ota_ol\",\"cell\":\"amp5.shcomp\"}";
    try want(try x.f.err("topology.stage", again), "amp5_ota_ol.shbench exists");
}

test "T15: a search answers with what it knows, best first; no word of it lists everything" {
    var x: Fx = undefined;
    try x.init();
    defer x.deinit();
    const ota = try x.f.ok("topology.search", "{\"query\":\"single stage ota\"}");
    try want(ota, "{\"found\":[{\"name\":\"ota5t\",\"kind\":\"cell\"");
    for ([_][]const u8{ "traps", "limits", "devices" }) |k| {
        try want(ota, try x.print("\"{s}\":[", .{k}));
    }
    const psrr = try x.f.ok("topology.search", "{\"query\":\"psrr\",\"kind\":\"bench\"}");
    try want(psrr, "\"found\":[{\"name\":\"ota_psrr\"");
    for ([_][]const u8{ "{}", "{\"query\":\"zzz\"}" }) |q| {
        const all = try x.f.ok("topology.search", q);
        try want(all, "\"name\":\"mirror\"");
        try want(all, "\"name\":\"ota_loop\"");
        try t.expect(all.len < 4096);
    }
}
