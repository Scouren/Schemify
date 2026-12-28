//! The espice dialect: ngspice text but for its Verilog-A loads (`.hdl`), its `N` lines' instance
//! parameters, and its Verilog leaves, `N` devices whose sources load with `.verilog`.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(function-too-long) test bodies mirror the tests assert for assert
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures, built once per test

const std = @import("std");
const testing = std.testing;
const common = @import("common.zig");
const gpa = common.gpa;
const has = common.has;

fn absent(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) == null;
}

test "espice loads verilog-a sources with hdl and is ngspice text otherwise" {
    const body = "schemify 1 shprim\n\npin p inout 0 -30\npin n inout 0 30\n\nimpl va " ++
        "veriloga\n  " ++
        "model vgain_m\n\nbody va\n  | `include \"disciplines.vams\"\n  | module vgain(p, " ++
        "n);\n  |   electrical p, n;\n  |   analog V(n) <+ 3 * V(p);\n  | endmodule\n";
    const file = "schemify 1 shprim\n\npin p inout 0 -30\npin n inout 0 30\n\nparam model " ++
        "m1\n  kind " ++
        "string\n\nimpl va veriloga\n  file va/amp1.va\n";
    const bench = "schemify 1 shbench\n\ninst 0a0001 ./vgain\n  at 0 0 R0\n  name N1\n" ++
        "inst 0a0002 ./amp\n" ++
        "  at 100 0 R0\n  name 2\n\nlabel 0n0001 0 -30 R0 a\nlabel 0n0002 0 30 R0 y\nlabel " ++
        "0n0003 100 -30 R0 a\nlabel 0n0004 100 30 R0 0\n";
    var pr = try common.Proj.init(&.{
        .{ "vgain.shprim", body },
        .{ "amp.shprim", file },
        .{ "tb.shbench", bench },
    });
    defer pr.deinit();
    const ng = try common.text(&pr, 2, .ngspice);
    defer gpa.free(ng);
    var e = try common.elaborate(&pr, 2, .espice);
    defer e.deinit(gpa);
    try testing.expect(!e.violations.blocking());
    var o = try common.emit(&e, .espice);
    defer o.deinit();
    const es = o.text.items;
    const w1 = try common.replace(ng, "(schemify ngspice)", "(schemify espice)");
    defer gpa.free(w1);
    const w2 = try common.replace(
        w1,
        ".control\npre_osdi amp1.osdi\n.endc\n",
        ".hdl \"amp1.va\"\n",
    );
    defer gpa.free(w2);
    const want = try common.replace(
        w2,
        ".control\npre_osdi vgain.osdi\n.endc\n",
        ".hdl \"vgain.va\"\n",
    );
    defer gpa.free(want);
    try testing.expect(!std.mem.eql(u8, es, ng));
    try testing.expectEqualStrings(want, es);
    try testing.expect(absent(es, "pre_osdi") and absent(es, ".control"));
    try testing.expect(has(
        es,
        ".hdl \"amp1.va\"\n.hdl \"vgain.va\"\n.model m1 amp1\n.model vgain_m vgain\n",
    ));
    try testing.expect(has(es, "\nN1 a y vgain_m\n") and has(es, "\nN2 a 0 m1\n"));
    try testing.expect(absent(es, "/"));
}

/// The verilog-leaves project: prims g (bus, params), s (SystemVerilog file), b (body), n (model
/// only), and a bench of U1..U5.
fn verilogLeaves() !common.Proj {
    const pins = "pin A in -20 0\n  domain digital\npin Y out 20 0\n  domain digital\n";
    const g = "schemify 1 shprim\n\n" ++ pins ++
        "pin B[7:0] in -20 20\n  domain digital\n\nparam model gm\n  kind string\nparam vth " ++
        "0.9\nparam rout 100\nparam tr 1n\n  computed 2*rout*1p\n\nimpl v verilog\n  file " ++
        "rtl/g.v\n";
    const s = "schemify 1 shprim\n\n" ++ pins ++ "\nimpl v verilog\n  model sm\n  file rtl/s.sv\n";
    const b = "schemify 1 shprim\n\n" ++ pins ++
        "\nimpl v verilog\n\nbody v\n  | module b(input A, output Y);\n  |   assign Y = A;\n" ++
        "  | endmodule\n";
    const n = "schemify 1 shprim\n\n" ++ pins ++ "\nimpl v verilog\n  model nm\n";
    var bench: std.ArrayList(u8) = .empty;
    defer bench.deinit(gpa);
    try bench.appendSlice(gpa, "schemify 1 shbench\n\n");
    const insts = [_]struct { u32, []const u8, i32, []const u8 }{
        .{ 1, "g", 0, "" },   .{ 2, "g", 100, "  model gx\n  vth 0.6\n" },
        .{ 3, "s", 200, "" }, .{ 4, "b", 300, "" },
        .{ 5, "n", 400, "" },
    };
    for (insts) |i| try bench.print(
        gpa,
        "inst 0a000{d} ./{s}\n  at {d} 0 R0\n  name U{d}\n{s}",
        .{ i[0], i[1], i[2], i[0], i[3] },
    );
    try bench.append(gpa, '\n');
    const labels = [_]struct { i32, i32, []const u8 }{
        .{ -20, 0, "a" },      .{ -20, 20, "b[7:0]" }, .{ 20, 0, "y" },  .{ 80, 0, "a" },
        .{ 80, 20, "b[7:0]" }, .{ 120, 0, "z" },       .{ 180, 0, "a" }, .{ 220, 0, "s" },
        .{ 280, 0, "a" },      .{ 320, 0, "w" },       .{ 380, 0, "a" }, .{ 420, 0, "v" },
    };
    for (labels, 1..) |l, k| try bench.print(
        gpa,
        "label 0n00{d:0>2} {d} {d} R0 {s}\n",
        .{ k, l[0], l[1], l[2] },
    );
    return common.Proj.init(&.{
        .{ "g.shprim", g },
        .{ "s.shprim", s },
        .{ "b.shprim", b },
        .{ "n.shprim", n },
        .{ "tb.shbench", bench.items },
    });
}

test "espice writes verilog leaves as N devices" {
    var pr = try verilogLeaves();
    defer pr.deinit();
    var e = try common.elaborate(&pr, 4, .espice);
    defer e.deinit(gpa);
    try testing.expect(!e.violations.blocking());
    var o = try common.emit(&e, .espice);
    defer o.deinit();
    const es = o.text.items;
    const bus = "b[7] b[6] b[5] b[4] b[3] b[2] b[1] b[0]";
    for ([_][]const u8{
        "\nNU1 a y " ++ bus ++ " gm vth=0.9 rout=100\n",
        "\nNU2 a z " ++ bus ++ " gx vth=0.6 rout=100\n",
        "\nNU3 a s sm\n",
        "\nNU4 a w b\n",
        "\nNU5 a v nm\n",
    }) |l| try testing.expect(has(es, l));
    try testing.expect(std.mem.endsWith(u8, es, "\n.model b b\n.model gm g\n.model gx " ++
        "g\n.model sm s\n.verilog \"b.v\"\n.verilog " ++
        "\"g.v\"\n.verilog \"s.sv\"\n.end\n"));
    for ([_][]const u8{
        "/",
        ".hdl",
        "d_cosim",
        "[ ",
        "tr=",
        "model=",
    }) |no| try testing.expect(absent(es, no));
    const ng = try common.text(&pr, 4, .ngspice);
    defer gpa.free(ng);
    try testing.expect(has(
        ng,
        "\nAU3 [ a ] [ s ] sm\n",
    ) and has(ng, "d_cosim") and absent(ng, ".verilog"));
    for ([_]@import("../netlist.zig").Dialect{ .xyce, .cdl }) |d| {
        var x = try common.elaborate(&pr, 4, d);
        defer x.deinit(gpa);
        const errs = try common.blocking(&x);
        defer gpa.free(errs);
        try testing.expectEqual(@as(usize, 4), common.count(errs, "\n"));
        try testing.expectEqual(@as(usize, 4), common.count(errs, "E013"));
    }
}

test "espice verilog-a lines carry instance params and mfactor" {
    const va = "schemify 1 shprim\n\npin p inout 0 -30\npin n inout 0 30\n\nparam model gain_m\n" ++
        "  kind string\nparam a 10\nparam m 1\nparam k 2\n\nimpl va veriloga\n  file gain.va\n";
    const fin = "schemify 1 shprim\n\npin d inout 0 -30\npin g in -20 0\npin s inout " ++
        "0 30\npin b " ++
        "in 20 0\n\nparam nfin 1\nparam m 1\n\nimpl osdi veriloga\n  format spice \"N{name} " ++
        "{d} {g} {s} {b} nch nfin={nfin} m={m}\"\n  format espice \"N{name} {d} {g} {s} {b} " ++
        "0 nch nfin={nfin} mfactor={m}\"\n  file fin.va\n";
    const bench = "schemify 1 shbench\n\ninst 0a0001 ./gain\n  at 0 0 R0\n  name G1\n" ++
        "  a 4\n  m 2\n" ++
        "  model gain_x\ninst 0a0002 ./gain\n  at 100 0 R0\n  name G2\ninst 0a0003 ./fin\n" ++
        "  at 200 0 R0\n  name M1\n  nfin 3\n\nlabel 0n0001 0 -30 R0 in\nlabel 0n0002 0 30 " ++
        "R0 out\nlabel 0n0003 100 -30 R0 in\nlabel 0n0004 100 30 R0 0\nlabel 0n0005 200 -30 " ++
        "R0 out\nlabel 0n0006 180 0 R0 in\nlabel 0n0007 200 30 R0 0\nlabel 0n0008 220 0 R0 " ++
        "0\n";
    var pr = try common.Proj.init(&.{
        .{ "gain.shprim", va },
        .{ "fin.shprim", fin },
        .{ "tb.shbench", bench },
    });
    defer pr.deinit();
    const es = try common.text(&pr, 2, .espice);
    defer gpa.free(es);
    try testing.expect(has(es, "\nNG1 in out gain_x a=4 mfactor=2\n"));
    try testing.expect(has(es, "\nNG2 in 0 gain_m\n"));
    try testing.expect(has(es, "\nNM1 out in 0 0 0 nch nfin=3 mfactor=1\n"));
    try testing.expect(absent(es, " m="));
    const ng = try common.text(&pr, 2, .ngspice);
    defer gpa.free(ng);
    try testing.expect(has(ng, "\nNG1 in out gain_x\n") and has(ng, "\nNG2 in 0 gain_m\n"));
    try testing.expect(has(ng, "\nNM1 out in 0 0 nch nfin=3 m=1\n"));
}
