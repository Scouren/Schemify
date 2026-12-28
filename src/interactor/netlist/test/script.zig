//! The builder script: hand-checked conversions of SPICE lines to calls, and byte goldens of
//! every fixture's script (tests/fixtures/netlist/scripts.golden, our own output: a regression
//! check; `SCHEMIFY_BLESS=1` rewrites it). The semantic oracle is test/oracle.zig.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(function-too-long) test bodies list their cases
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures, built once per test

const std = @import("std");
const testing = std.testing;
const common = @import("common.zig");
const netlist = @import("../netlist.zig");
const rd = netlist.spice_read;
const gpa = common.gpa;
const List = std.ArrayList(u8);

/// The calls (netlist, then analyses, then gaps) of SPICE `text`.
fn convert(text: []const u8) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var net: List = .empty;
    defer net.deinit(gpa);
    var ana: List = .empty;
    defer ana.deinit(gpa);
    var gaps: List = .empty;
    defer gaps.deinit(gpa);
    var r: rd.Reader = .{
        .a = arena.allocator(),
        .gpa = gpa,
        .net = &net,
        .ana = &ana,
        .gaps = &gaps,
        .where = "t",
    };
    try r.feed(text);
    try r.finish();
    return std.mem.concat(gpa, u8, &.{ net.items, "--\n", ana.items, "--\n", gaps.items });
}

fn expectConvert(text: []const u8, want: []const u8) !void {
    const got = try convert(text);
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);
}

test "element lines become device calls" {
    try expectConvert(
        "R1 a b 1k m=1\nCC[0] ld[0] 0 1e-14\nMMN Y A 0 0 nch W=1u L=0.15u ad=0.3p\n" ++
            "X1 in out vdd! chain\nD1 in 0 dmod area=1\nQ1 c b 0 qn 2\nE1 e 0 in 0 10\n" ++
            "F1 f 0 VM1 2\nT1 a 0 b 0 z0=50 td=1e-8\nN1 a 0 vsrc_m\nNG1 in out gain_x " ++
            "a=4 mfactor=2\n",
        "c.R(\"1\", \"a\", \"b\", \"1k\", m=\"1\")\nc.C(\"C[0]\", \"ld[0]\", \"0\", \"1e-14\")\n" ++
            "c.M(\"MN\", \"Y\", \"A\", \"0\", \"0\", \"nch\", W=\"1u\", L=\"0.15u\", " ++
            "ad=\"0.3p\")\n" ++
            "c.X(\"1\", \"in\", \"out\", \"vdd!\", \"chain\")\n" ++
            "c.D(\"1\", \"in\", \"0\", \"dmod\", area=\"1\")\n" ++
            "c.Q(\"1\", \"c\", \"b\", \"0\", \"qn\", area=\"2\")\n" ++
            "c.E(\"1\", \"e\", \"0\", \"in\", \"0\", \"10\")\nc.F(\"1\", \"f\", \"0\", " ++
            "\"VM1\", \"2\")\n" ++
            "c.T(\"1\", \"a\", \"0\", \"b\", \"0\", z0=\"50\", td=\"1e-8\")\n" ++
            "c.N(\"1\", \"a\", \"0\", \"vsrc_m\")\n" ++
            "c.N(\"G1\", \"in\", \"out\", \"gain_x\", a=\"4\", mfactor=\"2\")\n--\n--\n",
    );
}

test "sources, xspice, braces" {
    try expectConvert(
        "VVDD vdd! 0 dc 1.8\nVIN in 0 dc 0.9 ac 1 0\nVCLK clk 0 PULSE(0 1.8 1n 10p 10p 5n 10n)\n" ++
            "VPWL r 0 pwl(0 0 1n 1.8)\nIB vdd b dc 10u sin(10u 1u 1meg)\n" ++
            "AU1 [ d_1_ d_0 ] [ y ] dbus\nA1 [d_1 d_0] [y_0] m\nR2 a 0 {2*k}\n",
        "c.V(\"VDD\", \"vdd!\", \"0\", \"1.8\")\nc.V(\"IN\", \"in\", \"0\", \"0.9\", " ++
            "ac=(\"1\", \"0\"))\n" ++
            "c.V(\"CLK\", \"clk\", \"0\", pulse=(\"0\", \"1.8\", \"1n\", \"10p\", \"10p\", " ++
            "\"5n\", \"10n\"))\n" ++
            "c.V(\"PWL\", \"r\", \"0\", pwl=[(\"0\", \"0\"), (\"1n\", \"1.8\")])\n" ++
            "c.I(\"B\", \"vdd\", \"b\", \"10u\", sin=(\"10u\", \"1u\", \"1meg\"))\n" ++
            "c.xspice(\"AU1\", [\"[\", \"d_1_\", \"d_0\", \"]\", \"[\", \"y\", \"]\"], " ++
            "\"dbus\")\n" ++
            "c.xspice(\"A1\", [\"[\", \"d_1\", \"d_0\", \"]\", \"[\", \"y_0\", \"]\"], \"m\")\n" ++
            "c.R(\"2\", \"a\", \"0\", \"2*k\")\n--\n--\n",
    );
}

test "cards, blocks and analyses" {
    try expectConvert(
        ".model rm r\n.model nch nmos level=1 vto=0.5\n.model dvm d_cosim simulation=\"dv.vvp\"" ++
            "\n" ++
            ".model dm d (is=1e-14)\n.param tstop=2e-9\n.lib models.lib tt\n.temp 27\n" ++
            ".subckt rcfilt a b\nR1 a b 1k\n.ends rcfilt\n.control\nrun\n.endc\n.tran 1p 2n\n" ++
            ".save v( out )\n.save i(VM1)\n.end\n",
        "c.model(\"rm\", \"resistor\")\nc.model(\"nch\", \"mos1\", \"n\", vto=\"0.5\")\n" ++
            "c.model(\"dvm\", type=\"d_cosim\", simulation=sprack.quoted(\"dv.vvp\"))\n" ++
            "c.model(\"dm\", \"diode\", **{\"is\": \"1e-14\"})\nc.param(tstop=\"2e-9\")\n" ++
            "c.lib(\"models.lib\", \"tt\")\nc.temp(\"27\")\n" ++
            "with c.subckt(\"rcfilt\", \"a\", \"b\") as s:\n    s.R(\"1\", \"a\", \"b\", " ++
            "\"1k\")\n" ++
            "c.save(\"v(out)\")\nc.save(\"i(VM1)\")\n--\n" ++
            "with c.script() as s:\n    s.simctl(\"run\")\nc.tran(\"1p\", \"2n\")\n--\n",
    );
}

test "what has no builder is a gap, never text" {
    try expectConvert(
        ".verilog \"sar.v\"\nY1 a b\n.save all\n.save @m.x1.mm2[gm] @m1[vth]\n.save out\n" ++
            ".subckt open a\n",
        "c.save(\"all\")\nc.save(sprack.p(\"m.x1.mm2\", \"gm\"), sprack.p(\"m1\", \"vth\"))\n" ++
            "with c.subckt(\"open\", \"a\") as s:\n    pass\n--\n--\n" ++
            "t: `.verilog \"sar.v\"`: card `.verilog` has no builder\n" ++
            "t: `Y1 a b`: element letter `Y` has no builder\n" ++
            "t: `.save out`: signal `out` has no builder (a bare name)\n" ++
            "t: ``: `.subckt` without `.ends`\n",
    );
}

/// The script parts of fixture `top` for `d`, as one golden block body.
fn scriptOf(pr: *const common.Proj, top: usize, d: netlist.Dialect, out: *List) !void {
    var e = try common.elaborate(pr, top, d);
    defer e.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var s: netlist.Script = .{};
    defer s.deinit(gpa);
    var map: netlist.NameMap = .{};
    defer map.deinit(gpa);
    try netlist.emitScript(gpa, &arena, &e, .{ .source = d }, &s, &map);
    try out.appendSlice(gpa, s.netlist.items);
    try out.appendSlice(gpa, "#--- analyses\n");
    try out.appendSlice(gpa, s.analyses.items);
    try out.appendSlice(gpa, "#--- gaps\n");
    try out.appendSlice(gpa, s.gaps.items);
}

/// The SPICE-syntax sources a script is elaborated in (a Spectre run reads ngspice rows).
pub const sources = [_]netlist.Dialect{
    .ngspice,
    .xyce,
    .cdl,
    .hspice,
    .ltspice,
    .espice,
    .verilog,
};

test "two models of one name are a gap: the simulator would keep the first and say nothing" {
    const cell = "schemify 1 shprim\n\npin p inout 0 -30\n\nimpl va veriloga\n  model {s}\n  " ++
        "file va/{s}.va\n";
    const one = comptime std.fmt.comptimePrint(cell, .{ "amp", "a" });
    const bench = "schemify 1 shbench\n\ninst 0a0001 ./a\n  at 0 0 R0\n  name N1\n" ++
        "inst 0a0002 ./b\n  at 100 0 R0\n  name N2\n\n" ++
        "label 0n0001 0 -30 R0 x\nlabel 0n0002 100 -30 R0 x\n";
    const others = .{ .{ "AMP", "b", true }, .{ "amp2", "b", false }, .{ "amp", "a", false } };
    inline for (others) |other| {
        const two = comptime std.fmt.comptimePrint(cell, .{ other[0], other[1] });
        var pr = try common.Proj.init(&.{
            .{ "a.shprim", one }, .{ "b.shprim", two }, .{ "tb.shbench", bench },
        });
        defer pr.deinit();
        var e = try common.elaborate(&pr, 2, .ngspice);
        defer e.deinit(gpa);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var s: netlist.Script = .{};
        defer s.deinit(gpa);
        var map: netlist.NameMap = .{};
        defer map.deinit(gpa);
        try netlist.emitScript(gpa, &arena, &e, .{ .source = .ngspice }, &s, &map);
        const said = std.mem.indexOf(u8, s.gaps.items, "two models have this name") != null;
        try testing.expectEqual(other[2], said);
    }
}

test "every fixture's script is its golden" {
    var files = try common.fixtures();
    defer common.freeFixtures(&files);
    var pr = try common.Proj.init(&files);
    defer pr.deinit();
    var all: List = .empty;
    defer all.deinit(gpa);
    for (common.fixture_names, 0..) |name, k| for (sources) |d| {
        var body: List = .empty;
        defer body.deinit(gpa);
        try scriptOf(&pr, k, d, &body);
        try all.print(
            gpa,
            "@@@ script {s} {s} {d}\n{s}\n",
            .{ name, d.asStr(), body.items.len, body.items },
        );
    };
    const path = "tests/fixtures/netlist/scripts.golden";
    if (testing.environ.getPosix("SCHEMIFY_BLESS") != null) {
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = all.items });
        return;
    }
    const want = try common.readFixture("scripts.golden");
    defer gpa.free(want);
    try testing.expectEqualStrings(want, all.items);
}
