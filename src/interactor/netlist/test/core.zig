//! The bundled `core` library under the simulation dialects: a bench with every core device in
//! ngspice and spectre against the snapshots; the cells Spectre cannot express are `E013`; a source
//! spec Spectre has no form for fails its own line only and gets no name-map row.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(function-too-long) test bodies mirror the tests assert for assert
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures, built once per test

const std = @import("std");
const testing = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const common = @import("common.zig");
const netlist = @import("../netlist.zig");
const gpa = common.gpa;
const has = common.has;

const P = [2][]const u8;
pub const Row = struct {
    cell: []const u8,
    name: []const u8,
    params: []const P,
    nets: []const []const u8,
};

pub const devices = [_]Row{
    .{
        .cell = "vsource",
        .name = "VDD",
        .params = &.{.{ "value", "1.8" }},
        .nets = &.{ "vdd", "0" },
    },
    .{
        .cell = "vsource",
        .name = "VIN",
        .params = &.{.{ "value", "\"dc 0.9 ac 1 0\"" }},
        .nets = &.{ "in", "0" },
    },
    .{
        .cell = "vsource",
        .name = "VCLK",
        .params = &.{.{ "value", "\"pulse(0 1.8 1n 10p 10p 5n 10n)\"" }},
        .nets = &.{ "clk", "0" },
    },
    .{
        .cell = "vsource",
        .name = "VPWL",
        .params = &.{.{ "value", "\"pwl(0 0 1n 1.8 2n 0)\"" }},
        .nets = &.{ "ramp", "0" },
    },
    .{
        .cell = "isource",
        .name = "IB",
        .params = &.{.{ "value", "\"dc 10u sin(10u 1u 1meg)\"" }},
        .nets = &.{ "vdd", "bias" },
    },
    .{
        .cell = "isource",
        .name = "IX",
        .params = &.{.{ "value", "\"exp(0 1m 1n 2n 5n 1n)\"" }},
        .nets = &.{ "x", "0" },
    },
    .{ .cell = "ammeter", .name = "VM1", .params = &.{}, .nets = &.{ "out", "outm" } },
    .{
        .cell = "vcvs",
        .name = "E1",
        .params = &.{.{ "value", "10" }},
        .nets = &.{ "e", "0", "in", "0" },
    },
    .{
        .cell = "vccs",
        .name = "G1",
        .params = &.{.{ "value", "1m" }},
        .nets = &.{ "g", "0", "in", "0" },
    },
    .{
        .cell = "ccvs",
        .name = "H1",
        .params = &.{ .{ "vnam", "VM1" }, .{ "value", "1k" } },
        .nets = &.{ "h", "0" },
    },
    .{
        .cell = "cccs",
        .name = "F1",
        .params = &.{ .{ "vnam", "VM1" }, .{ "value", "2" } },
        .nets = &.{ "f", "0" },
    },
    .{ .cell = "diode", .name = "D1", .params = &.{.{ "model", "dmod" }}, .nets = &.{ "in", "0" } },
    .{
        .cell = "res",
        .name = "R1",
        .params = &.{.{ "value", "2.2meg" }},
        .nets = &.{ "outm", "0" },
    },
    .{ .cell = "cap", .name = "C1", .params = &.{.{ "value", "1p" }}, .nets = &.{ "out", "0" } },
    .{ .cell = "ind", .name = "L1", .params = &.{.{ "value", "10n" }}, .nets = &.{ "in", "l" } },
    .{
        .cell = "parax_cap",
        .name = "CP1",
        .params = &.{.{ "value", "4f" }},
        .nets = &.{ "out", "0" },
    },
    .{
        .cell = "nmos4",
        .name = "M1",
        .params = &.{ .{ "model", "nch" }, .{ "w", "2u" }, .{ "l", "0.15u" } },
        .nets = &.{ "out", "in", "0", "0" },
    },
    .{
        .cell = "pmos4",
        .name = "M2",
        .params = &.{ .{ "model", "pch" }, .{ "w", "4u" }, .{ "l", "0.15u" } },
        .nets = &.{ "out", "in", "vdd", "vdd" },
    },
    .{
        .cell = "npn",
        .name = "Q1",
        .params = &.{.{ "model", "qn" }},
        .nets = &.{ "c1", "bias", "0" },
    },
    .{
        .cell = "pnp",
        .name = "Q2",
        .params = &.{.{ "model", "qp" }},
        .nets = &.{ "c2", "bias", "vdd" },
    },
    .{ .cell = "tline", .name = "T1", .params = &.{}, .nets = &.{ "clk", "0", "tout", "0" } },
    .{ .cell = "probe", .name = "P1", .params = &.{}, .nets = &.{"out"} },
};

/// A bench of `rows`, each instance on its own column with a label on every pin (caller
/// frees). Pin coordinates are read from the core cell's `pin` lines.
pub fn bench(rows: []const Row) ![]u8 {
    var s: std.ArrayList(u8) = .empty;
    errdefer s.deinit(gpa);
    var labels: std.ArrayList(u8) = .empty;
    defer labels.deinit(gpa);
    try s.appendSlice(gpa, "schemify 1 shbench\n\n");
    for (rows, 0..) |r, k| {
        const x: i64 = 1000 * @as(i64, @intCast(k));
        const iid = common.id(k);
        try s.print(
            gpa,
            "inst {s} core:{s}\n  at {d} 0 R0\n  name {s}\n",
            .{ &iid, r.cell, x, r.name },
        );
        for (r.params) |p| try s.print(gpa, "  {s} {s}\n", .{ p[0], p[1] });
        var it = std.mem.splitScalar(u8, doc.core_lib.coreFile(r.cell).?, '\n');
        var j: usize = 0;
        while (it.next()) |l| {
            if (!std.mem.startsWith(u8, l, "pin ")) continue;
            var f = std.mem.tokenizeScalar(u8, l[4..], ' ');
            _ = f.next();
            _ = f.next();
            const px = try std.fmt.parseFloat(f64, f.next().?);
            const py = f.next().?;
            // Rust prints `x + px` (an f64) with `{}`: shortest form, `.0`-less integers.
            const sum = @as(f64, @floatFromInt(x)) + px;
            const lid = common.id(10_000 + 16 * k + j);
            try labels.print(gpa, "label {s} {d} {s} R0 {s}\n", .{ &lid, sum, py, r.nets[j] });
            j += 1;
        }
        try testing.expectEqual(r.nets.len, j);
    }
    try s.append(gpa, '\n');
    try s.appendSlice(gpa, labels.items);
    return s.toOwnedSlice(gpa);
}

pub fn project(text: []const u8) !common.Proj {
    var pr = try common.Proj.empty();
    errdefer pr.deinit();
    var core: std.ArrayList(common.File) = .empty;
    defer core.deinit(gpa);
    for (doc.core_lib.coreLibrary()) |f| try core.append(gpa, .{ f.name, f.bytes });
    try pr.add("core", core.items);
    try pr.add("", &.{.{ "tb.shbench", text }});
    return pr;
}

pub fn top(pr: *const common.Proj) usize {
    return pr.hs.items.len - 1;
}

test "every core device netlists for spice and spectre" {
    const b = try bench(&devices);
    defer gpa.free(b);
    var pr = try project(b);
    defer pr.deinit();
    for ([_]netlist.Dialect{ .ngspice, .spectre }) |d| {
        var e = try common.elaborate(&pr, top(&pr), d);
        defer e.deinit(gpa);
        const errs = try common.blocking(&e);
        defer gpa.free(errs);
        try testing.expectEqualStrings("", errs);
        var o = try common.emit(&e, d);
        defer o.deinit();
        try testing.expect(std.mem.indexOf(u8, o.text.items, "error in") == null);
        var buf: [64]u8 = undefined;
        const want = try common.readFixture(try std.fmt.bufPrint(
            &buf,
            "fixtures/core_tb.{s}",
            .{d.asStr()},
        ));
        defer gpa.free(want);
        try testing.expectEqualStrings(want, o.text.items);
        if (d != .spectre) continue;
        // Spectre numbers are canonical, never a SPICE suffix (`meg`).
        try testing.expect(std.mem.indexOf(u8, o.text.items, "meg") == null);
        try testing.expect(has(o.text.items, "R1 (outm 0) resistor r=2200000 m=1\n"));
        try testing.expect(has(o.text.items, "VM1 (out outm) vsource dc=0\n"));
        try testing.expect(has(o.text.items, "F1 (f 0) cccs probe=VM1 gain=2\n"));
        try testing.expect(std.mem.indexOf(u8, o.text.items, "save") == null);
        try testing.expect(std.mem.indexOf(u8, o.text.items, "\nP1") == null);
    }
}

test "cells spectre cannot express are refused" {
    const cases = [_]Row{
        .{ .cell = "bsource", .name = "U1", .params = &.{}, .nets = &.{ "a", "0" } },
        .{ .cell = "switch", .name = "U1", .params = &.{}, .nets = &.{ "a", "0" } },
        .{ .cell = "vswitch", .name = "U1", .params = &.{}, .nets = &.{ "a", "0", "c", "0" } },
    };
    for (cases) |c| {
        const b = try bench(&.{c});
        defer gpa.free(b);
        var pr = try project(b);
        defer pr.deinit();
        var e = try common.elaborate(&pr, top(&pr), .spectre);
        defer e.deinit(gpa);
        const errs = try common.blocking(&e);
        defer gpa.free(errs);
        try testing.expect(std.mem.startsWith(u8, errs, "E013") and has(
            errs,
            "no format for spectre",
        ));
        var n = try common.elaborate(&pr, top(&pr), .ngspice);
        defer n.deinit(gpa);
        try testing.expect(!n.violations.blocking());
    }
}

test "a source spec spectre cannot say fails its line only" {
    const rows = [_]Row{
        .{
            .cell = "vsource",
            .name = "VFM",
            .params = &.{.{ "value", "\"sffm(0 1 1k 5 100)\"" }},
            .nets = &.{ "a", "0" },
        },
        .{
            .cell = "res",
            .name = "RX",
            .params = &.{.{ "value", "\"1k tc1=0.01\"" }},
            .nets = &.{ "a", "0" },
        },
        .{ .cell = "res", .name = "R1", .params = &.{}, .nets = &.{ "a", "0" } },
    };
    const b = try bench(&rows);
    defer gpa.free(b);
    var pr = try project(b);
    defer pr.deinit();
    var e = try common.elaborate(&pr, top(&pr), .spectre);
    defer e.deinit(gpa);
    try testing.expect(!e.violations.blocking());
    var o = try common.emit(&e, .spectre);
    defer o.deinit();
    const t = o.text.items;
    try testing.expect(has(t, "// error in VFM: X009") and has(t, "sffm"));
    try testing.expect(has(t, "// error in RX: X001"));
    try testing.expect(has(t, "R1 (a 0) resistor r=1000 m=1\n"));
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try testing.expectEqual(@as(?[]const u8, null), try o.instName(&buf, "/VFM"));
    try testing.expectEqualStrings("R1", (try o.instName(&buf, "/R1")).?);
}
