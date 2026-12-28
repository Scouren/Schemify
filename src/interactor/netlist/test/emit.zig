//! Emission tests: the snapshots of the fixture benches byte for byte, and the small projects of
//! each spec rule with their hand-written lines. The spicecmp comparisons (`tb.expected.*`) are not
//! ported: the goldens pin the same texts byte for byte.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(function-too-long) test bodies mirror the tests assert for assert
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures, built once per test

const std = @import("std");
const testing = std.testing;
const common = @import("common.zig");
const netlist = @import("../netlist.zig");
const gpa = common.gpa;
const has = common.has;
const Dialect = netlist.Dialect;

test "the crate doc example: one resistor" {
    const res = "schemify 1 shprim\n\npin A inout 0 0\npin B inout 0 20\n\nparam R 1k\n" ++
        "\nimpl spice " ++
        "spice\n  format spice \"R{name} {A} {B} {R}\"\n";
    const bench = "schemify 1 shbench\n\ninst 0aaaaa ./res\n  at 0 0 R0\n  name 1\n  " ++
        "R 2k\n\nlabel " ++
        "0bbbbb 0 0 R0 in\nlabel 0ccccc 0 20 R0 0\n";
    var pr = try common.Proj.init(&.{ .{ "res.shprim", res }, .{ "tb.shbench", bench } });
    defer pr.deinit();
    var e = try common.elaborate(&pr, 1, .ngspice);
    defer e.deinit(gpa);
    try testing.expect(!e.violations.blocking());
    var o = try common.emit(&e, .ngspice);
    defer o.deinit();
    try testing.expectEqualStrings("* tb (schemify ngspice)\nR1 in 0 2000\n.end\n", o.text.items);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try testing.expectEqualStrings("R1", (try o.instName(&buf, "/1")).?);
    try testing.expectEqualStrings("/1", (try o.instPath(&buf, "r1")).?);
}

fn snapshot(name: []const u8, text: []const u8) !void {
    var buf: [128]u8 = undefined;
    const want = try common.readFixture(try std.fmt.bufPrint(&buf, "fixtures/{s}", .{name}));
    defer gpa.free(want);
    try testing.expectEqualStrings(want, text);
}

/// Elaborates fixture `bench` in `d`, asserts nothing blocks, returns the text.
fn fixtureText(pr: *const common.Proj, bench: []const u8, d: Dialect) ![]u8 {
    var e = try common.elaborate(pr, common.fixtureIndex(bench), d);
    defer e.deinit(gpa);
    const b = try common.blocking(&e);
    defer gpa.free(b);
    try testing.expectEqualStrings("", b);
    var o = try common.emit(&e, d);
    defer o.map.deinit(gpa);
    return o.text.toOwnedSlice(gpa);
}

test "tb snapshots per dialect" {
    var files = try common.fixtures();
    defer common.freeFixtures(&files);
    var pr = try common.Proj.init(&files);
    defer pr.deinit();
    for ([_]Dialect{ .ngspice, .xyce, .cdl, .spectre }) |d| {
        const t = try fixtureText(&pr, "tb.shbench", d);
        defer gpa.free(t);
        var buf: [32]u8 = undefined;
        try snapshot(try std.fmt.bufPrint(&buf, "tb.{s}", .{d.asStr()}), t);
    }
    // Verilog: leaf impls without `format verilog` are E013: gated.
    var e = try common.elaborate(&pr, common.fixtureIndex("tb.shbench"), .verilog);
    defer e.deinit(gpa);
    const b = try common.blocking(&e);
    defer gpa.free(b);
    var it = std.mem.tokenizeScalar(u8, b, '\n');
    while (it.next()) |l| try testing.expect(std.mem.startsWith(u8, l, "E013"));
}

test "tb hspice and ltspice are the ngspice text respelled" {
    var files = try common.fixtures();
    defer common.freeFixtures(&files);
    var pr = try common.Proj.init(&files);
    defer pr.deinit();
    const ng0 = try fixtureText(&pr, "tb.shbench", .ngspice);
    defer gpa.free(ng0);
    const header = "* tb (schemify ngspice)\n";
    try testing.expect(std.mem.startsWith(u8, ng0, header) and has(ng0, ".lib models.lib tt\n"));
    // The bench's `code … ngspice` block (its `.control`) is ngspice's alone.
    const ng = try common.replace(ng0, ".control\nrun\n.endc\n", "");
    defer gpa.free(ng);
    const h1 = try common.replace(ng, "(schemify ngspice)", "(schemify hspice)");
    defer gpa.free(h1);
    const h2 = try common.replace(h1, ".lib models.lib tt\n", ".lib 'models.lib' tt\n");
    defer gpa.free(h2);
    const hspice = try common.replace(h2, ".include extra.inc\n", ".include 'extra.inc'\n");
    defer gpa.free(hspice);
    const ltspice = try common.replace(
        ng,
        header,
        "* tb (schemify ltspice)\n.options plotwinsize=0 numdgt=15\n",
    );
    defer gpa.free(ltspice);
    for ([_]Dialect{ .hspice, .ltspice }, [_][]const u8{ hspice, ltspice }) |d, want| {
        const t = try fixtureText(&pr, "tb.shbench", d);
        defer gpa.free(t);
        try testing.expectEqualStrings(want, t);
    }
}

test "logic and mixed benches" {
    var files = try common.fixtures();
    defer common.freeFixtures(&files);
    var pr = try common.Proj.init(&files);
    defer pr.deinit();
    const cases = [_]struct { []const u8, []const Dialect }{
        .{ "dig_tb.shbench", &.{ .ngspice, .verilog } },
        .{ "mixed_tb.shbench", &.{.ngspice} },
        .{ "sar_tb.shbench", &.{.espice} },
        .{ "cnt_tb.shbench", &.{.espice} },
    };
    for (cases) |c| for (c[1]) |d| {
        const t = try fixtureText(&pr, c[0], d);
        defer gpa.free(t);
        var buf: [64]u8 = undefined;
        const stem = c[0][0 .. c[0].len - ".shbench".len];
        try snapshot(try std.fmt.bufPrint(&buf, "{s}.{s}", .{ stem, d.asStr() }), t);
    };
    // Veriloga and Verilog leaves have no default template for xyce or cdl (E013).
    for ([_][]const u8{ "mixed_tb.shbench", "sar_tb.shbench", "cnt_tb.shbench" }) |bench| {
        for ([_]Dialect{ .xyce, .cdl }) |d| {
            var e = try common.elaborate(&pr, common.fixtureIndex(bench), d);
            defer e.deinit(gpa);
            const b = try common.blocking(&e);
            defer gpa.free(b);
            var found = false;
            var it = std.mem.tokenizeScalar(u8, b, '\n');
            while (it.next()) |l| {
                found = found or (std.mem.startsWith(u8, l, "E013") and std.mem.indexOf(
                    u8,
                    l,
                    "(verilog)",
                ) != null);
            }
            try testing.expect(found);
        }
    }
}

test "xspice vector bus bits are respelled everywhere" {
    const dbus = "schemify 1 shprim\n\npin A[1:0] in -20 0\n  domain digital\npin Y out " ++
        "20 0\n  domain " ++
        "digital\n\nimpl verilog verilog\n  model dbus\n";
    const res = "schemify 1 shprim\n  prefix R\n\npin p inout 0 -30\npin n inout 0 30\n" ++
        "\nimpl spice " ++
        "spice\n  format spice \"R{name} {p} {n} 1k\"\n";
    const bench = "schemify 1 shbench\n\ninst 0a0001 ./dbus\n  at 0 0 R0\n  name U1\n" ++
        "inst 0r0001 ./res\n" ++
        "  at 100 0 R0\n  name R1\ninst 0r0002 ./res\n  at 200 0 R0\n  name R2\n\nlabel 0n0001 " ++
        "-20 0 R0 d[1:0]\nlabel 0n0002 20 0 R0 y\nlabel 0n0003 100 -30 R0 d[0]\nlabel 0n0004 " ++
        "100 30 R0 0\nlabel 0n0005 200 -30 R0 d_1\nlabel 0n0006 200 30 R0 0\n";
    var pr = try common.Proj.init(&.{
        .{ "dbus.shprim", dbus },
        .{ "res.shprim", res },
        .{ "tb.shbench", bench },
    });
    defer pr.deinit();
    const t = try common.text(&pr, 2, .ngspice);
    defer gpa.free(t);
    try testing.expect(has(t, "AU1 [ d_1_ d_0 ] [ y ] dbus"));
    try testing.expect(has(t, "RR1 d_0 0 1k"));
    try testing.expect(has(t, "RR2 d_1 0 1k"));
    try testing.expect(std.mem.indexOf(u8, t, "d[0]") == null);
    try testing.expect(std.mem.indexOf(u8, t, "d[1]") == null);
    const s = try common.text(&pr, 2, .spectre);
    defer gpa.free(s);
    try testing.expect(std.mem.indexOf(u8, s, "d_0") == null);
}

test "component code is emitted inside every definition" {
    const res = "schemify 1 shprim\n\npin p inout 0 -30\npin n inout 0 30\n\nparam R " ++
        "1k\n\nimpl spice " ++
        "spice\n  format spice \"R{name} {p} {n} {R}\"\n";
    const comp = "schemify 1 shcomp\n\npin A inout -20 0\npin B inout 20 0\n\nparam r " ++
        "1k\n\nimpl sch " ++
        "schematic\n\ninst 0r0001 ./res\n  at 0 0 R0\n  name R1\n  R r\n\nport 0p0001 0 -30 " ++
        "R0 A\nport 0p0002 0 30 R0 B\n\ncode ctl spice\n  | .control\n  | .endc\n\ncode models " ++
        "spice\n  | .model dm d is=1e-14\n";
    const bench = "schemify 1 shbench\n\ninst 0x0001 ./comp\n  at 0 0 R0\n  name X1\n" ++
        "inst 0x0002 ./comp\n" ++
        "  at 100 0 R0\n  name X2\n  r 2k\n\nlabel 0n0001 -20 0 R0 a\nlabel 0n0002 20 0 R0 " ++
        "0\nlabel 0n0003 80 0 R0 a\nlabel 0n0004 120 0 R0 0\n\ncode tran spice\n  | .tran " ++
        "1n 10n\n";
    var pr = try common.Proj.init(&.{
        .{ "res.shprim", res },
        .{ "comp.shcomp", comp },
        .{ "tb.shbench", bench },
    });
    defer pr.deinit();
    const t = try common.text(&pr, 2, .ngspice);
    defer gpa.free(t);
    var blocks = std.mem.splitSequence(u8, t, ".subckt ");
    _ = blocks.next();
    var n: usize = 0;
    while (blocks.next()) |b| : (n += 1) {
        const body = b[0..std.mem.indexOf(u8, b, ".ends").?];
        const i = std.mem.indexOf(u8, body, "\nRR1 ").?;
        const m = std.mem.indexOf(u8, body, "\n.model dm d is=1e-14\n").?;
        try testing.expect(i < m); // code after the instance lines
        try testing.expect(has(body, ".control\n.endc\n.model dm"));
    }
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expectEqual(@as(usize, 2), common.count(t, ".model dm d"));
    try testing.expectEqual(@as(usize, 1), common.count(t, ".tran 1n 10n"));
    try testing.expect(std.mem.indexOf(
        u8,
        t,
        ".tran 1n 10n",
    ).? < std.mem.indexOf(u8, t, ".subckt ").?);
    const cdl = try common.text(&pr, 2, .cdl);
    defer gpa.free(cdl);
    try testing.expect(std.mem.indexOf(u8, cdl, ".model") == null and std.mem.indexOf(
        u8,
        cdl,
        ".control",
    ) == null);
    var x = try common.elaborate(&pr, 2, .xyce);
    defer x.deinit(gpa);
    const xb = try common.blocking(&x);
    defer gpa.free(xb);
    try testing.expect(std.mem.startsWith(u8, xb, "E033") or has(xb, "\nE033"));
    var xo = try common.emit(&x, .xyce);
    defer xo.deinit();
    try testing.expectEqual(@as(usize, 2), common.count(xo.text.items, ".model dm d"));
    try testing.expect(std.mem.indexOf(u8, xo.text.items, ".control") == null);
    // The component as the top: its code sits in the (unwrapped) top block.
    const top = try common.text(&pr, 1, .ngspice);
    defer gpa.free(top);
    try testing.expectEqual(@as(usize, 1), common.count(top, ".model dm d"));
    try testing.expect(std.mem.indexOf(u8, top, ".subckt") == null);
}

test "veriloga bodies are source or precompiled text" {
    const src = "schemify 1 shprim\n\npin p inout 0 -30\npin n inout 0 30\n\nimpl va " ++
        "veriloga\n  " ++
        "model vsrc_m\n\nbody va\n  | `include \"disciplines.vams\"\n  | module vsrc(p, n);\n" ++
        "  |   electrical p, n;\n  |   analog I(p, n) <+ V(p, n) / 1000.0;\n  | endmodule\n";
    const pre = "schemify 1 shprim\n\npin p inout 0 -30\npin n inout 0 30\n\nimpl va " ++
        "veriloga\n  " ++
        "model pre_m\n\nbody va\n  | .control\n  | pre_osdi pre.osdi\n  | .endc\n  | .model " ++
        "pre_m pre\n";
    const bench = "schemify 1 shbench\n\ninst 0a0001 ./vsrc\n  at 0 0 R0\n  name N1\n" ++
        "inst 0a0002 ./pre\n" ++
        "  at 100 0 R0\n  name N2\n\nlabel 0n0001 0 -30 R0 a\nlabel 0n0002 0 30 R0 0\nlabel " ++
        "0n0003 100 -30 R0 a\nlabel 0n0004 100 30 R0 0\n";
    var pr = try common.Proj.init(&.{
        .{ "vsrc.shprim", src },
        .{ "pre.shprim", pre },
        .{ "tb.shbench", bench },
    });
    defer pr.deinit();
    var e = try common.elaborate(&pr, 2, .ngspice);
    defer e.deinit(gpa);
    try testing.expect(!e.violations.blocking());
    var seen: u8 = 0;
    for (0..e.impls.cell.items.len) |l| {
        const cell = e.names.get(e.cells.items[e.impls.cell.items[l]].stem);
        const c = netlist.compiledSource(&e, @intCast(l));
        if (std.mem.eql(u8, cell, "vsrc") and c) seen |= 1;
        if (std.mem.eql(u8, cell, "pre") and !c) seen |= 2;
    }
    try testing.expectEqual(@as(u8, 3), seen);
    var o = try common.emit(&e, .ngspice);
    defer o.deinit();
    const t = o.text.items;
    try testing.expect(has(t, ".control\npre_osdi vsrc.osdi\n.endc\n"));
    try testing.expect(has(t, "\n.model vsrc_m vsrc\n"));
    try testing.expect(std.mem.indexOf(u8, t, "endmodule") == null and std.mem.indexOf(
        u8,
        t,
        "disciplines",
    ) == null);
    try testing.expect(has(t, "\npre_osdi pre.osdi\n.endc\n.model pre_m pre\n"));
    try testing.expect(has(t, "\nN1 a 0 vsrc_m\n") and has(t, "\nN2 a 0 pre_m\n"));
    const cdl = try common.text(&pr, 2, .cdl);
    defer gpa.free(cdl);
    try testing.expect(std.mem.indexOf(u8, cdl, "osdi") == null and std.mem.indexOf(
        u8,
        cdl,
        "endmodule",
    ) == null);
}

/// The instance lines of a leaf prim `u` (spice impl with `attrs` and `format`), as U1
/// (defaults) and U2 (param lines `params2`), in ngspice, newline-joined (caller frees).
fn uLines(attrs: []const u8, fmt: []const u8, params2: []const u8) ![]u8 {
    const u = try std.fmt.allocPrint(gpa, "schemify 1 shprim\n\npin A[1:0] in -20 0\n" ++
        "pin C in -20 20\npin Y out 20 0\npin Z " ++
        "inout 20 20\n\nparam X 0\nparam W 1\nparam P 3\nparam Q 4\nparam ad 0\n  computed " ++
        "W*0.3\n\nimpl s spice\n{s}  format spice \"{s}\"\n", .{ attrs, fmt });
    defer gpa.free(u);
    const bench = try std.fmt.allocPrint(gpa, "schemify 1 shbench\n\ninst 0a0001 ./u\n" ++
        "  at 0 0 R0\n  name U1\ninst 0a0002 ./u\n" ++
        "  at 100 0 R0\n  name U2\n{s}\nlabel 0n0001 -20 0 R0 a[1:0]\nlabel 0n0002 -20 20 " ++
        "R0 c\nlabel 0n0003 20 0 R0 y\nlabel 0n0004 20 20 R0 z\nlabel 0n0005 80 0 R0 b[1:0]\n" ++
        "label 0n0006 80 20 R0 c\nlabel 0n0007 120 0 R0 y\nlabel 0n0008 120 20 R0 z\n", .{params2});
    defer gpa.free(bench);
    var pr = try common.Proj.init(&.{ .{ "u.shprim", u }, .{ "tb.shbench", bench } });
    defer pr.deinit();
    const t = try common.text(&pr, 1, .ngspice);
    defer gpa.free(t);
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, t[std.mem.indexOfScalar(u8, t, '\n').? + 1 ..], '\n');
    while (it.next()) |l| {
        if (l.len == 0 or std.mem.eql(u8, l, ".end")) continue;
        try out.appendSlice(gpa, l);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

const ids = [_][]const u8{
    "name",
    "cell",
    "pins",
    "in_pins",
    "out_pins",
    "params",
    "model",
    "file",
    "A",
    "C",
    "Y",
    "Z",
    "X",
    "W",
    "P",
    "Q",
    "ad",
};

fn joinIds(comptime open: []const u8, comptime close: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (ids, 0..) |i, k| {
        if (k > 0) try out.append(gpa, '|');
        try out.print(gpa, open ++ "{s}" ++ close, .{i});
    }
    return out.toOwnedSlice(gpa);
}

test "template identifiers render their sources" {
    const attrs = "  model mx\n  file lib/u.inc\n";
    const set = "  W 5\n  P 7\n";
    const bare = try joinIds("{{", "}}");
    defer gpa.free(bare);
    const lines = try uLines(attrs, bare, set);
    defer gpa.free(lines);
    try testing.expectEqualStrings(
        "U1|u|a[1] a[0] c y z|a[1] a[0] c|y z||mx|lib/u.inc|a[1] a[0]|c|y|z|0|1|3|4|0.3\n" ++
            "U2|u|b[1] b[0] c y z|b[1] b[0] c|y z|W=5 P=7|mx|lib/u.inc|b[1] b[0]|c|y|z|0|5|" ++
            "7|4|1.5\n",
        lines,
    );
    // The expression path renders the same.
    const wrapped = try joinIds("{{(", ")}}");
    defer gpa.free(wrapped);
    const slow = try uLines(attrs, wrapped, set);
    defer gpa.free(slow);
    try testing.expectEqualStrings(lines, slow);
    // `model` and `file` without the impl attr name nothing (X004).
    for ([_][2][]const u8{ .{ "model", "  file f\n" }, .{ "file", "  model m\n" } }) |c| {
        const f = try std.fmt.allocPrint(gpa, "U{{name}} {{{s}}}", .{c[0]});
        defer gpa.free(f);
        const l = try uLines(c[1], f, "");
        defer gpa.free(l);
        const err = try std.fmt.allocPrint(
            gpa,
            "* error in U1: X004: unknown identifier `{s}`\n",
            .{c[0]},
        );
        defer gpa.free(err);
        try testing.expect(std.mem.startsWith(u8, l, err));
    }
}

test "a cnum param fails its line only" {
    const l = try uLines("", "U{name} {A} {X} {P}", "  P cplx(1,2)\n");
    defer gpa.free(l);
    try testing.expectEqualStrings(
        "* error in U2: X003 at 16..19: a cnum has no text form; use re/im/mag/ph\nUU1 " ++
            "a[1] a[0] 0 3\n",
        l,
    );
}

/// The ngspice line of prim `v` with `fmt` (caller frees).
fn xspiceLine(fmt: []const u8) ![]u8 {
    const v = try std.fmt.allocPrint(gpa, "schemify 1 shprim\n\npin A[1:0] in -20 0\n" ++
        "pin B in -20 20\npin C in -20 40\npin " ++
        "Y out 20 0\n\nimpl s spice\n  format spice \"{s}\"\n", .{fmt});
    defer gpa.free(v);
    const bench = "schemify 1 shbench\n\ninst 0a0001 ./v\n  at 0 0 R0\n  name 1\n\nlabel " ++
        "0n0001 -20 " ++
        "0 R0 d[1:0]\nlabel 0n0002 -20 20 R0 e[0]\nlabel 0n0003 -20 40 R0 f[0]\nlabel 0n0004 " ++
        "20 0 R0 y[0]\n";
    var pr = try common.Proj.init(&.{ .{ "v.shprim", v }, .{ "tb.shbench", bench } });
    defer pr.deinit();
    const t = try common.text(&pr, 1, .ngspice);
    defer gpa.free(t);
    var it = std.mem.splitScalar(u8, t, '\n');
    _ = it.next();
    return gpa.dupe(u8, it.next().?);
}

test "template port vectors respell exactly their nets" {
    const cases = [_][2][]const u8{
        .{ "A{name} {{[}} {B} ] [{A}] [{out_pins}] {C} m", "A1 {[} e_0 ] [d_1 d_0] [y_0] f[0] m" },
        .{ "A{name} [{pins}] m", "A1 [d_1 d_0 e_0 f_0 y_0] m" },
        .{ "A{name} [{in_pins}] {Y} m", "A1 [d_1 d_0 e_0 f_0] y[0] m" },
        .{ "A{name} {A} {pins} m", "A1 d[1] d[0] d[1] d[0] e[0] f[0] y[0] m" },
    };
    for (cases) |c| {
        const l = try xspiceLine(c[0]);
        defer gpa.free(l);
        try testing.expectEqualStrings(c[1], l);
    }
}

test "verilog default template connects ordinary then inherited pins" {
    const g = "schemify 1 shprim\n\npin A in -20 0\n  domain digital\npin A_2 in -20 " ++
        "20\n  alias " ++
        "A\npin B in -20 40\n  domain digital\npin V inout 0 -40\n  inherit vdd\npin Y out " ++
        "20 0\n  domain digital\n\nimpl v verilog\n  model gm\n  file g.v\n";
    const bench = "schemify 1 shbench\n\ninst 0a0001 ./g\n  at 0 0 R0\n  name U1\n\nlabel " ++
        "0n0001 -20 " ++
        "0 R0 a\nlabel 0n0002 -20 40 R0 b\nlabel 0n0003 20 0 R0 y\n";
    var pr = try common.Proj.init(&.{ .{ "g.shprim", g }, .{ "tb.shbench", bench } });
    defer pr.deinit();
    const v = try common.text(&pr, 1, .verilog);
    defer gpa.free(v);
    try testing.expect(has(v, "\n  gm U1 (.A(a), .B(b), .Y(y), .V(vdd));\n"));
    const n = try common.text(&pr, 1, .ngspice);
    defer gpa.free(n);
    try testing.expect(has(n, "\nAU1 [ a b ] [ vdd y ] gm\n"));
}

test "once-only text follows the rows that use it" {
    const va = "schemify 1 shprim\n\npin p inout 0 -30\npin n inout 0 30\n\nparam model " ++
        "m1\n  kind " ++
        "string\n\nimpl va veriloga\n  file va/amp1.va\n";
    const dv = "schemify 1 shprim\n\npin A in -20 0\n  domain digital\npin Y out 20 0\n  domain " ++
        "digital\n\nimpl v verilog\n  model dvm\n  file hdl/dv.v\n";
    const sp = "schemify 1 shprim\n\npin p inout 0 -30\npin n inout 0 30\n\nimpl s spice\n" ++
        "  format " ++
        "spice \"R{name} {p} {n} rm\"\n  format spectre \"{name} ({p} {n}) rm\"\n\nbody s\n" ++
        "  | .model rm r\n";
    const unused = "schemify 1 shprim\n\npin p inout 0 -30\n\nimpl s spice\n  format " ++
        "spice \"Q{name}\"\n" ++
        "\nbody s\n  | .model never r\n";
    const bench = "schemify 1 shbench\n\ninst 0a0001 ./va\n  at 0 0 R0\n  name 1\ninst " ++
        "0a0002 ./va\n" ++
        "  at 100 0 R0\n  name 2\n  model m2\ninst 0a0003 ./va\n  at 200 0 R0\n  name 3\n" ++
        "  model m2\ninst 0a0004 ./dv\n  at 300 0 R0\n  name 4\ninst 0a0005 ./sp\n  at 400 " ++
        "0 R0\n  name 5\n\nlabel 0n0001 0 -30 R0 a\nlabel 0n0002 0 30 R0 0\nlabel 0n0003 " ++
        "100 -30 R0 a\nlabel 0n0004 100 30 R0 0\nlabel 0n0005 200 -30 R0 a\nlabel 0n0006 " ++
        "200 30 R0 0\nlabel 0n0007 280 0 R0 a\nlabel 0n0008 320 0 R0 y\nlabel 0n0009 400 " ++
        "-30 R0 a\nlabel 0n000a 400 30 R0 0\n";
    var pr = try common.Proj.init(&.{
        .{ "va.shprim", va },
        .{ "dv.shprim", dv },
        .{ "sp.shprim", sp },
        .{ "unused.shprim", unused },
        .{ "tb.shbench", bench },
    });
    defer pr.deinit();
    const t = try common.text(&pr, 4, .ngspice);
    defer gpa.free(t);
    try testing.expectEqualStrings(
        ".control\npre_osdi amp1.osdi\n.endc\n.model dvm d_cosim simulation=\"dv.vvp\"\n" ++
            ".model m1 amp1\n.model m2 amp1\n.model rm r\n.end\n",
        t[std.mem.indexOf(u8, t, ".control").?..],
    );
    try testing.expect(has(t, "\nN1 a 0 m1\nN2 a 0 m2\nN3 a 0 m2\n"));
    const s = try common.text(&pr, 4, .spectre);
    defer gpa.free(s);
    try testing.expect(std.mem.endsWith(
        u8,
        s,
        "\n5 (a 0) rm\nsimulator lang=spice\n.model rm r\nsimulator lang=spectre\n",
    ));
}

/// Checks every block of `l`: marked sorted exactly when its element names (first token)
/// are in order; returns which kinds (unsorted, sorted) of block with ≥ 2 lines it saw.
fn checkSorted(l: *const netlist.Deck, seen: *[2]bool) !void {
    for ([_][]const netlist.layout.Block{ &.{l.top}, l.defs }) |bs| for (bs) |b| {
        var sorted = true;
        var prev: []const u8 = "";
        for (0..b.lines.len()) |i| {
            const name = netlist.dialect.elementName(b.lines.get(i), .ngspice);
            sorted = sorted and std.mem.order(u8, prev, name) != .gt;
            prev = name;
        }
        try testing.expectEqual(sorted, b.lines.sorted);
        if (b.lines.len() > 1) seen[@intFromBool(sorted)] = true;
    };
}

test "rows lower to lines marked sorted exactly when in order" {
    const res = "schemify 1 shprim\n\npin p inout 0 -30\npin n inout 0 30\n\nparam P " ++
        "R\n  kind string\n" ++
        "\nimpl s spice\n  format spice \"{P}{name} {p} {n} 1k\"\n";
    // `Za` and `Ab`: out of name order in either row order.
    const bench = "schemify 1 shbench\n\ninst 0a0001 ./res\n  at 0 0 R0\n  name a\n  " ++
        "P Z\ninst 0a0002 " ++
        "./res\n  at 100 0 R0\n  name b\n  P A\n\nlabel 0n0001 0 -30 R0 x\nlabel 0n0002 0 " ++
        "30 R0 0\nlabel 0n0003 100 -30 R0 x\nlabel 0n0004 100 30 R0 0\n";
    var pr = try common.Proj.init(&.{ .{ "res.shprim", res }, .{ "tb.shbench", bench } });
    defer pr.deinit();
    var files = try common.fixtures();
    defer common.freeFixtures(&files);
    var fp = try common.Proj.init(&files);
    defer fp.deinit();
    var seen = [2]bool{ false, false };
    const runs = [_]struct { *const common.Proj, usize, []const Dialect }{
        .{ &pr, 1, &.{.ngspice} },
        .{ &fp, common.fixtureIndex("tb.shbench"), &.{ .ngspice, .xyce, .cdl, .spectre } },
    };
    for (runs) |r| for (r[2]) |d| {
        var e = try common.elaborate(r[0], r[1], d);
        defer e.deinit(gpa);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var map: netlist.NameMap = .{};
        defer map.deinit(gpa);
        const l = try netlist.lower(gpa, &arena, &e, d, &map);
        try checkSorted(&l, &seen);
    };
    try testing.expect(seen[0] and seen[1]);
    const n = try common.text(&pr, 1, .ngspice);
    defer gpa.free(n);
    try testing.expect(has(n, "\nAb x 0 1k\nZa x 0 1k\n"));
}
