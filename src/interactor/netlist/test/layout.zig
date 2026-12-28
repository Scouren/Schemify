//! The text writer's tests. The writer is the oracle side: it writes the per-dialect decks.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(function-too-long) test bodies mirror the tests assert for assert
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures, built once per test

const std = @import("std");
const testing = std.testing;
const netlist = @import("../netlist.zig");
const layout = netlist.layout;
const gpa = testing.allocator;
const List = std.ArrayList(u8);

fn has(hay: []const u8, needle: []const u8) bool {
    const ok = std.mem.indexOf(u8, hay, needle) != null;
    if (!ok) std.debug.print("missing {s} in:\n{s}\n", .{ needle, hay });
    return ok;
}

fn lines(a: std.mem.Allocator, ls: []const []const u8) !layout.Lines {
    var l: layout.Lines = .{};
    for (ls) |x| try l.push(a, x);
    return l;
}

/// The `deck(&ir())`, its components and instance written as lines in `d`'s spelling.
fn emitFx(d: netlist.Dialect) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const x1: []const u8 = switch (d) {
        .spectre => "1 (in out\\[3\\]) inv",
        .verilog => "inv \\1  (.a(in), .y(\\out[3] ));",
        else => "X1 in out[3] inv",
    };
    const ports = [_]layout.Port{
        .{ .name = "a", .dir = .input },
        .{ .name = "y", .dir = .output },
    };
    const defs = [_]layout.Block{.{
        .name = "inv",
        .ports = &ports,
        .raw = &.{"* own code"},
        .lines = try lines(a, &.{ "M2 y a 0 0 n", "M1 y a vdd! vdd! p" }),
        .nets = &.{"mid"},
    }};
    const deck: layout.Deck = .{
        .title = "tb (test)",
        .globals = &.{ "0", "vdd!" },
        .setup = &.{
            .{ .kind = .lib, .path = "m.lib", .section = "tt" },
            .{ .kind = .temp, .path = "27", .section = "" },
            .{ .kind = .include, .path = "x.inc", .section = "" },
        },
        .code = &.{".op"},
        .top = .{
            .name = "tb",
            .params = &.{.{ .name = "vdd", .value = "1.8" }},
            .lines = try lines(a, &.{ "C1 out 0 1e-12", "V1 vdd! 0 1.8", x1 }),
        },
        .defs = &defs,
        .osdi_loads = &.{"dev.va"},
        .models = &.{.{ .name = "m1", .kind = "dev" }},
        .bodies = &.{".model d1 d\n"},
    };
    var out: List = .empty;
    errdefer out.deinit(gpa);
    try layout.write(gpa, a, &deck, d, &out);
    return out.toOwnedSlice(gpa);
}

test "writer: ngspice layout" {
    const t = try emitFx(.ngspice);
    defer gpa.free(t);
    try testing.expectEqualStrings("* tb (test)\n.global vdd!\n.param vdd=1.8\n.lib m.lib tt\n" ++
        ".temp 27\n.include x.inc\nC1 out 0 1e-12\nV1 vdd! 0 1.8\nX1 in out[3] inv\n.op\n" ++
        ".subckt inv a y\nM1 y a vdd! vdd! p\nM2 y a 0 0 n\n* own code\n.ends inv\n" ++
        ".control\npre_osdi dev.osdi\n.endc\n.model m1 dev\n.model d1 d\n.end\n", t);
}

test "writer: dialect spellings" {
    const x = try emitFx(.xyce);
    defer gpa.free(x);
    try testing.expect(has(x, ".options device temp=27\n"));
    const e = try emitFx(.espice);
    defer gpa.free(e);
    try testing.expect(has(e, ".hdl \"dev.va\"\n") and std.mem.indexOf(u8, e, "pre_osdi") == null);
    const h = try emitFx(.hspice);
    defer gpa.free(h);
    try testing.expect(has(h, ".lib 'm.lib' tt\n.temp 27\n.include 'x.inc'\n"));
    try testing.expect(has(h, ".hdl \"dev.va\"\n"));
    const l = try emitFx(.ltspice);
    defer gpa.free(l);
    try testing.expect(std.mem.startsWith(u8, l, "* tb (test)\n.options plotwinsize=0 " ++
        "numdgt=15\n"));
    try testing.expect(has(l, "* error: ltspice loads no Verilog-A (dev.va)\n"));
    const c = try emitFx(.cdl);
    defer gpa.free(c);
    try testing.expect(std.mem.startsWith(u8, c, "* tb (test)\n.GLOBAL vdd!\n.SUBCKT " ++
        "tb vdd=1.8\n"));
    try testing.expect(has(c, ".SUBCKT inv a y\n*.PININFO a:I y:O\n"));
    try testing.expect(std.mem.endsWith(u8, c, ".END\n"));
    try testing.expect(std.mem.indexOf(u8, c, ".lib") == null and std.mem.indexOf(
        u8,
        c,
        ".param",
    ) == null);
    const s = try emitFx(.spectre);
    defer gpa.free(s);
    try testing.expect(std.mem.startsWith(u8, s, "// tb (test)\nsimulator lang=spectre\n" ++
        "global 0 vdd\\!\nparameters vdd=1.8\n"));
    try testing.expect(has(s, "include \"m.lib\" section=tt\ncorner_temp options temp=27\n"));
    try testing.expect(has(s, "1 (in out\\[3\\]) inv\n") and has(s, "subckt inv (a y)\n"));
    try testing.expect(has(s, "simulator lang=spice\n.model d1 d\nsimulator lang=spectre\n"));
    const v = try emitFx(.verilog);
    defer gpa.free(v);
    try testing.expect(has(v, "module tb ();\n  inv \\1  (.a(in), .y(\\out[3] ));\n  C1 out"));
    try testing.expect(has(v, "module inv (a, y);\n  input a;\n  output y;\n  wire mid;\n"));
}

test "writer: elements sort stably and multi-line elements stay whole" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var d: layout.Deck = .{ .title = "t" };
    d.top.lines = try lines(
        a,
        &.{ "R2 a 0 1", "R1 a 0 1", "R2 b 0 2", "Q1 c d 2\n+ tc=1\n", "B1 x 0 v=1" },
    );
    var out: List = .empty;
    defer out.deinit(gpa);
    try layout.write(gpa, a, &d, .ngspice, &out);
    try testing.expectEqualStrings(
        "* t\nB1 x 0 v=1\nQ1 c d 2\n+ tc=1\nR1 a 0 1\nR2 a 0 1\nR2 b 0 2\n.end\n",
        out.items,
    );
}
