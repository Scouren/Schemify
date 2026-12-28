//! `W040`: a model's ports against the instance line of its cell. One table per rule, the shipped
//! models that must stay silent, a model a bench picks, and a body edited while the cell is open.

// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures: built once per case

const std = @import("std");
const testing = std.testing;
const doc = @import("../../doc/doc.zig");
const common = @import("common.zig");
const state = @import("../state.zig");
const values = @import("../values.zig");
const el = @import("elaborate.zig");
const incremental = @import("incremental.zig");
const gpa = common.gpa;

const Case = struct {
    /// `name dir` each, in symbol order; a `~` in front makes the pin inherited.
    pins: []const []const u8,
    /// The `impl` record's lines, its body, and what `W040` says after "model `m`: " (null: none).
    impl: []const u8,
    body: []const u8,
    want: ?[]const u8 = null,
};

fn cellText(a: std.mem.Allocator, c: Case) ![]const u8 {
    var t: std.ArrayList(u8) = .empty;
    try t.appendSlice(a, "schemify 1 shprim\n\n");
    for (c.pins, 0..) |p, k| {
        const inherited = p[0] == '~';
        try t.print(a, "pin {s} {d} 0\n", .{ p[@intFromBool(inherited)..], k * 20 });
        if (inherited) try t.appendSlice(a, "  inherit vsub!\n");
    }
    try t.print(a, "\nimpl m {s}\n\nbody m\n", .{c.impl});
    var lines = std.mem.splitScalar(u8, c.body, '\n');
    while (lines.next()) |l| try t.print(a, "  | {s}\n", .{l});
    return t.items;
}

/// What the open cell's checks say about its models, one line each.
fn said(a: std.mem.Allocator, path: []const u8, text: []const u8) ![]const u8 {
    var pr = try common.Proj.init(&.{.{ path, text }});
    defer pr.deinit();
    var passes: state.Passes = .{};
    const src: state.Src = .{
        .project = &pr.p,
        .h = pr.last(),
        .funcs = values.no_funcs,
        .passes = &passes,
    };
    var st = (try state.CellState.build(gpa, src)).?;
    defer st.deinit(gpa);
    return w040(a, st.violations.rows.items, &st.names);
}

fn w040(a: std.mem.Allocator, rows: anytype, names: anytype) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (rows) |v| {
        if (v.code == .W040) try out.print(a, "{s}\n", .{names.get(v.detail)});
    }
    return out.items;
}

fn expectCases(cases: []const Case) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for (cases) |c| {
        const got = try said(a, "x.shprim", try cellText(a, c));
        const want = if (c.want) |w| try std.fmt.allocPrint(a, "model `m`: {s}\n", .{w}) else "";
        try testing.expectEqualStrings(want, got);
    }
}

const AB = [_][]const u8{ "a in", "b out" };
const N_AB = "veriloga\n  format spice \"N{name} {a} {b} card\"";

test "names: by bit, and an escaped name is the name" {
    const bus = [_][]const u8{ "d[3:0] in", "y out" };
    try expectCases(&.{
        .{
            .pins = &bus,
            .impl = "verilog",
            .body = "module x(input [3:0] d, output y); endmodule",
        },
        .{ .pins = &bus, .impl = "spice", .body = ".subckt x d[3] d[2] d[1] d[0] y\n.ends" },
        .{ .pins = &bus, .impl = "spice", .body = ".subckt x d<3> d<2> d<1> d<0> y\n.ends" },
        .{ .pins = &bus, .impl = "veriloga", .body = "module x(\\d , y);\ninput [3:0] \\d ;\n" ++
            "output y; endmodule" },
        .{
            .pins = &bus,
            .impl = "veriloga",
            .body = "module x(d, y); input [2:0] d; output y; endmodule",
            .want = "line 1: port `d[2:0]` is `d[3:0]` in the symbol",
        },
        .{
            .pins = &bus,
            .impl = "spice",
            .body = ".subckt x d[3] d[2] d[1] y\n.ends",
            .want = "it has no port for `d[0]`",
        },
        .{
            .pins = &bus,
            .impl = "veriloga",
            .body = "module x(d, y); input [0:3] d; output y; endmodule",
            .want = "line 1: port `d[0:3]` stands where the instance line passes `d[3]`",
        },
        .{
            .pins = &AB,
            .impl = "veriloga",
            .body = "module x(a, vout);\nendmodule",
            .want = "line 1: port `vout` stands where the symbol has `b`",
        },
        .{
            .pins = &AB,
            .impl = "veriloga",
            .body = "module x(a);\nendmodule",
            .want = "it has no port for `b`",
        },
        .{
            .pins = &AB,
            .impl = "veriloga",
            .body = "module x(a, b,\n  c, e);\nendmodule",
            .want = "line 2: the instance line passes nothing to port `c` (and 1 more)",
        },
    });
}

test "case: no difference in SPICE and Verilog-A, one in Verilog" {
    try expectCases(&.{
        .{ .pins = &AB, .impl = "veriloga", .body = "module x(A, B); endmodule" },
        .{ .pins = &AB, .impl = "spice", .body = ".SUBCKT X A B\n.ENDS" },
        .{
            .pins = &AB,
            .impl = "verilog",
            .body = "module x(input A, output b); endmodule",
            .want = "line 1: port `A` is `a` in the symbol",
        },
        // Two pins that differ in case alone go to the ports spelled the same way.
        .{ .pins = &.{ "d in", "D in" }, .impl = "spice", .body = ".subckt x d D\n.ends" },
    });
}

test "a range that has to be computed is not compared, nor one nothing states" {
    const bus = [_][]const u8{ "d[3:0] in", "y out" };
    try expectCases(&.{
        .{
            .pins = &bus,
            .impl = "verilog",
            .body = "module x #(parameter W=4) (input [W-1:0] d, output y); endmodule",
        },
        .{
            .pins = &bus,
            .impl = "veriloga",
            .body = "module x(d, y); electrical [3:0] d; endmodule",
        },
        .{
            .pins = &bus,
            .impl = "verilog",
            .body = "module x(input [W-1:0] e, output y); endmodule",
            .want = "line 1: port `e[W-1:0]` stands where the symbol has `d[3]` (and 1 more)",
        },
    });
}

test "order: that of the instance line, default or written" {
    const swap = "line 1: port `b` stands where the instance line passes `a`";
    try expectCases(&.{
        .{ .pins = &AB, .impl = "veriloga", .body = "module x(b, a); endmodule", .want = swap },
        .{ .pins = &AB, .impl = "spice", .body = ".subckt x b a\n.ends", .want = swap },
        .{ .pins = &AB, .impl = N_AB, .body = "module x(b, a); endmodule", .want = swap },
        // The line passes them the other way round, so this order is the right one.
        .{
            .pins = &AB,
            .impl = "veriloga\n  format spice \"N{name} {b} {a} card gm = {1+1}\"",
            .body = "module x(b, a); endmodule",
        },
        .{
            .pins = &AB,
            .impl = "spice\n  format spice \"X{name} {pins} inner r=1k\"",
            .body = ".subckt other b a\n.ends\n.subckt inner a b\n.ends",
        },
        // ngspice joins a Verilog design's inputs, then its outputs.
        .{ .pins = &AB, .impl = "verilog", .body = "module x(output b, input a); endmodule" },
        .{
            .pins = &.{ "a in", "c in", "b out" },
            .impl = "verilog",
            .body = "module x(output b, input c, input a); endmodule",
            .want = "line 1: port `c` stands where the instance line passes `a`",
        },
    });
}

test "supplies and the hidden substrate count when the instance line passes them" {
    const pins = [_][]const u8{ "a in", "~sub inout", "b out" };
    try expectCases(&.{
        .{ .pins = &pins, .impl = "spice", .body = ".subckt x a b sub\n.ends" },
        .{
            .pins = &pins,
            .impl = "spice",
            .body = ".subckt x a b\n.ends",
            .want = "it has no port for `sub`",
        },
        .{ .pins = &pins, .impl = N_AB, .body = "module x(a, b); endmodule" },
        // A net the line states, and a pin it passes twice, go to any port at their place.
        .{
            .pins = &AB,
            .impl = "veriloga\n  format spice \"N{name} {a} {b} {b} 0 card\"",
            .body = "module x(a, b, bulk, heat); endmodule",
        },
    });
}

test "direction: only input against output" {
    try expectCases(&.{
        .{ .pins = &AB, .impl = "veriloga", .body = "module x(a, b); inout a, b; endmodule" },
        .{ .pins = &AB, .impl = "veriloga", .body = "module x(a, b); electrical a, b; endmodule" },
        .{
            .pins = &AB,
            .impl = "veriloga",
            .body = "module x(a, b);\ninput a, b; endmodule",
            .want = "line 1: port `b` is an input, but an output in the symbol",
        },
    });
}

test "the module has the cell's name, and which one is the model" {
    try expectCases(&.{
        .{
            .pins = &AB,
            .impl = "veriloga\n  model y",
            .body = "\nmodule y(a, b); endmodule",
            .want = "line 2: it is named `y`, but the simulator looks for the cell's name, `x`",
        },
        .{
            .pins = &AB,
            .impl = "veriloga",
            .body = "module y(a); endmodule\nmodule z(a); endmodule",
            .want = "none of its modules is named `x`, as the cell",
        },
        .{
            .pins = &AB,
            .impl = "veriloga",
            .body = "module helper(q); endmodule\nmodule x(a, b); endmodule",
        },
        .{
            .pins = &AB,
            .impl = "spice",
            .body = ".subckt y a b\n.ends",
            .want = "line 1: it is named `y`, but the simulator looks for the cell's name, `x`",
        },
        // ngspice runs a Verilog design by its file, whatever the module is called.
        .{ .pins = &AB, .impl = "verilog", .body = "module y(input a, output b); endmodule" },
    });
}

test "nothing to compare: no module, another one's, a file, or a line that names no pin" {
    try expectCases(&.{
        .{ .pins = &AB, .impl = "veriloga", .body = "`include \"x.va\"" },
        .{ .pins = &AB, .impl = "spice", .body = ".model card nmos\n" },
        .{ .pins = &AB, .impl = "veriloga", .body = "module x(b, a" },
        .{ .pins = &AB, .impl = "veriloga\n  file va/x.va", .body = "module x(b, a); endmodule" },
        .{
            .pins = &AB,
            .impl = "spice\n  format spice \"R{name} {a} {b} 1k\"",
            .body = ".subckt unused q\n.ends",
        },
        .{
            .pins = &AB,
            .impl = "spice\n  format spice \"X{name} 1 2 x\"",
            .body = ".subckt x b a\n.ends",
        },
    });
}

test "the models we ship are silent, and their swapped header is found" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "examples/asap7/ota5t.shcomp", "ota5t.shcomp" },
        .{ "tests/fixtures/run/va_opamp/opamp_beh.shprim", "opamp_beh.shprim" },
        .{ "tests/fixtures/run/va_opamp/tb_opamp.shprim", "tb_opamp.shprim" },
        .{ "tests/fixtures/run/va_two/amp.shprim", "amp.shprim" },
        .{ "tests/fixtures/netlist/fixtures/cnt.shprim", "cnt.shprim" },
        .{ "tests/fixtures/netlist/fixtures/rcf.shprim", "rcf.shprim" },
        .{ "tests/fixtures/cli/annotate/golden/dp.magic.shcomp", "dp.shcomp" },
    }) |f| {
        const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, f[0], a, .limited(1 << 20));
        try testing.expectEqualStrings("", try said(a, f[1], text));
        if (!std.mem.eql(u8, f[1], "opamp_beh.shprim")) continue;
        const swapped = try std.mem.replaceOwned(
            u8,
            a,
            text,
            "module opamp_beh(inp, inn,",
            "module opamp_beh(inn, inp,",
        );
        const want = "model `beh`: line 3: port `inn` stands where the instance line passes " ++
            "`inp`\n";
        try testing.expectEqualStrings(want, try said(a, f[1], swapped));
    }
}

const TWO = "schemify 1 shprim\n  default good\n\npin a in 0 0\npin b out 20 0\n\n" ++
    "impl good veriloga\nimpl bad veriloga\n\nbody good\n  | module two(a, b); endmodule\n" ++
    "body bad\n  | module two(b, a); endmodule\n";

test "a bench says it of the model it picks" {
    const bench = "schemify 1 shbench\n\ninst 000001 ./two\n  at 0 0 R0\n  name X1\n" ++
        "label 000002 0 0 R0 p\nlabel 000003 20 0 R0 q\n\nconfig b\n  cell ./two bad\n";
    var pr = try common.Proj.init(&.{ .{ "two.shprim", TWO }, .{ "tb.shbench", bench } });
    defer pr.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for ([_]?[]const u8{ null, "b" }) |config| {
        var e = try el.run(&pr.p, pr.last(), .{ .config = config });
        defer e.deinit(gpa);
        const got = try w040(arena.allocator(), e.violations.rows.items, &e.names);
        const bad = "model `bad`: line 1: port `b` stands where the instance line passes `a`\n";
        try testing.expectEqualStrings(if (config == null) "" else bad, got);
        try testing.expect(!e.violations.blocking());
    }
}

test "an edited body is checked again" {
    var s = try incremental.Session.init(&.{.{ "two.shprim", TWO }});
    defer s.deinit();
    var st = try s.build();
    defer st.deinit(gpa);
    try testing.expectEqual(1, st.violations.count(.W040));
    for ([_]struct { []const u8, usize }{
        .{ "put body bad bad\n  | module two(a, b); endmodule\n", 0 },
        .{ "put body good good\n  | module two(a, c); endmodule\n", 1 },
    }) |step| {
        const ops = (try doc.optext.opsFromText(s.ar(), step[0], .shprim)).ok;
        const applied = (try s.commit(ops)).?;
        _ = try st.recompute(gpa, s.src(), applied);
        try testing.expectEqual(step[1], st.violations.count(.W040));
    }
}
