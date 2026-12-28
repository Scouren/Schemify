//! Name maps on the fixtures and on small projects: netlist names to hierarchical paths and back
//! per dialect, ignored instances unnamed, nets resolved upward through ports, case folding exactly
//! where the dialect folds.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(function-too-long) test bodies mirror the tests assert for assert
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures, built once per test

const std = @import("std");
const testing = std.testing;
const common = @import("common.zig");
const netlist = @import("../netlist.zig");
const gpa = common.gpa;
const List = std.ArrayList(u8);

fn eq(want: ?[]const u8, got: ?[]const u8) !void {
    if (want == null) return testing.expectEqual(@as(?[]const u8, null), got);
    try testing.expectEqualStrings(want.?, got orelse return error.TestExpectedEqual);
}

/// The fixture project's `bench` emitted in `d`.
fn fixtureOut(fp: *const common.Proj, bench: []const u8, d: netlist.Dialect) !common.Out {
    var e = try common.elaborate(fp, common.fixtureIndex(bench), d);
    defer e.deinit(gpa);
    return common.emit(&e, d);
}

test "tb name map round trips" {
    var files = try common.fixtures();
    defer common.freeFixtures(&files);
    var fp = try common.Proj.init(&files);
    defer fp.deinit();
    var o = try fixtureOut(&fp, "tb.shbench", .ngspice);
    defer o.deinit();
    var b: List = .empty;
    defer b.deinit(gpa);
    const pairs = [_][2][]const u8{
        .{ "/X1", "X1" },      .{ "/X1/X2", "X1.X2" }, .{ "/X2/X1/MN", "X2.X1.MMN" },
        .{ "/C[0]", "CC[0]" }, .{ "/F1", "XF1" },
    };
    for (pairs) |p| {
        try eq(p[1], try o.instName(&b, p[0]));
        try eq(p[0], try o.instPath(&b, p[1]));
        const low = try std.ascii.allocLowerString(gpa, p[1]);
        defer gpa.free(low);
        try eq(p[0], try o.instPath(&b, low));
    }
    // Ignored instances are not emitted, so they have no name.
    for ([_][]const u8{ "/RIG", "/RSH", "/X9" }) |p| try eq(null, try o.instName(&b, p));
    try eq(null, try o.instPath(&b, "X1.X9"));
    // Nets: ports resolve upward, globals are bare, internal nets get the path.
    try eq("out", try o.netName(&b, "/out"));
    try eq("out", try o.netName(&b, "/X1/OUT"));
    const y = try gpa.dupe(u8, (try o.netName(&b, "/X1/X1/Y")).?);
    defer gpa.free(y);
    try eq(y, try o.netName(&b, "/X1/X2/A"));
    try eq("vdd!", try o.netName(&b, "/X2/X1/VDD"));
    try eq("0", try o.netName(&b, "/X1/X1/0"));
    try eq(null, try o.netName(&b, "/X1/nope"));
    try testing.expect(std.mem.startsWith(u8, y, "X1.net_"));
    const want = try std.fmt.allocPrint(gpa, "/X1/{s}", .{y[3..]});
    defer gpa.free(want);
    try eq(want, try o.netPath(&b, y));
    try eq("/vdd!", try o.netPath(&b, "VDD!"));
    try eq("/filt", try o.netPath(&b, "filt"));
    // `ignore short` merged out2 and outs into the smaller name.
    try eq(null, try o.netName(&b, "/outs"));
    try testing.expect(common.has(o.text.items, "CCOUT out2 0 1e-14"));
    // Leaves: every emitted leaf once, each mapping back to a path; bounded by `max`.
    var ls: netlist.Lines = .{};
    defer {
        ls.text.deinit(gpa);
        ls.ends.deinit(gpa);
    }
    try o.map.leaves(gpa, std.math.maxInt(usize), &ls);
    var found = false;
    for (0..ls.len()) |i| {
        const l = ls.get(i);
        found = found or std.mem.eql(u8, l, "X2.X1.MMN");
        try testing.expect(!std.mem.eql(u8, l, "X1") and !std.mem.eql(u8, l, "X2"));
        try testing.expect((try o.instPath(&b, l)) != null);
        for (0..i) |j| try testing.expect(!std.mem.eql(u8, ls.get(j), l)); // no leaf twice
    }
    try testing.expect(found);
    for ([_]usize{ 1, 0 }) |max| {
        var one: netlist.Lines = .{};
        defer {
            one.text.deinit(gpa);
            one.ends.deinit(gpa);
        }
        try o.map.leaves(gpa, max, &one);
        try testing.expectEqual(max, one.len());
    }
}

test "name map lookups follow the dialect" {
    var files = try common.fixtures();
    defer common.freeFixtures(&files);
    var fp = try common.Proj.init(&files);
    defer fp.deinit();
    var b: List = .empty;
    defer b.deinit(gpa);
    {
        var o = try fixtureOut(&fp, "tb.shbench", .spectre);
        defer o.deinit();
        try eq("C\\[0\\]", try o.instName(&b, "/C[0]"));
        try eq("/C[0]", try o.instPath(&b, "C\\[0\\]"));
        try eq(null, try o.instPath(&b, "c\\[0\\]")); // no case folding
        try eq("ld\\[0\\]", try o.netName(&b, "/ld[0]"));
        for ([_][]const u8{ "ld\\[0\\]", "ld[0]" }) |n| try eq("/ld[0]", try o.netPath(&b, n));
        try eq(null, try o.netPath(&b, "LD\\[0\\]"));
        try eq("/vdd!", try o.netPath(&b, "vdd\\!"));
        try eq(null, try o.instName(&b, "/X1/X1/MN/deeper"));
        try eq(null, try o.netName(&b, "/X1/X1/MN/deeper"));
    }
    var o = try fixtureOut(&fp, "dig_tb.shbench", .verilog);
    defer o.deinit();
    try eq("/UX", try o.instPath(&b, "UX"));
    try eq(null, try o.instPath(&b, "ux")); // no case folding
    try eq("/B[0]", try o.instPath(&b, "\\B[0]"));
    try eq("\\d[0] ", try o.netName(&b, "/d[0]"));
    for ([_][]const u8{ "\\d[0] ", "d[0]", "\\B[1].net_0w0001" }) |n| {
        try testing.expect((try o.netPath(&b, n)) != null);
    }
    try eq(null, try o.netPath(&b, "\\D[0] "));
}

test "spice reverse lookups prefer the exact spelling" {
    const res = "schemify 1 shprim\n\npin p inout 0 -30\npin n inout 0 30\n\nimpl s spice\n" ++
        "  format " ++
        "spice \"{name} {p} {n} 1k\"\n";
    const bench = "schemify 1 shbench\n\ninst 0a0001 ./res\n  at 0 0 R0\n  name R1\ninst " ++
        "0a0002 ./res\n" ++
        "  at 100 0 R0\n  name r1\n\nlabel 0n0001 0 -30 R0 ab\nlabel 0n0002 0 30 R0 0\nlabel " ++
        "0n0003 100 -30 R0 AB\nlabel 0n0004 100 30 R0 0\n";
    var pr = try common.Proj.init(&.{ .{ "res.shprim", res }, .{ "tb.shbench", bench } });
    defer pr.deinit();
    var e = try common.elaborate(&pr, 1, .ngspice);
    defer e.deinit(gpa);
    var o = try common.emit(&e, .ngspice);
    defer o.deinit();
    var b: List = .empty;
    defer b.deinit(gpa);
    try eq("/R1", try o.instPath(&b, "R1"));
    try eq("/r1", try o.instPath(&b, "r1"));
    try eq("/ab", try o.netPath(&b, "ab"));
    try eq("/AB", try o.netPath(&b, "AB"));
    try testing.expect((try o.netPath(&b, "Ab")) != null);
}

test "spice device names for op()" {
    var files = try common.fixtures();
    defer common.freeFixtures(&files);
    var fp = try common.Proj.init(&files);
    defer fp.deinit();
    var o = try fixtureOut(&fp, "tb.shbench", .ngspice);
    defer o.deinit();
    var b: List = .empty;
    defer b.deinit(gpa);
    try o.map.spiceDevice(gpa, "/X2/X1/MN", &b);
    try testing.expectEqualStrings("m.x2.x1.mmn", b.items);
    b.clearRetainingCapacity();
    try testing.expectError(error.NotADevice, o.map.spiceDevice(gpa, "/X1", &b));
    try testing.expectEqualStrings("`/X1` is a subcircuit instance, not a device", b.items);
    b.clearRetainingCapacity();
    try testing.expectError(error.NoInstance, o.map.spiceDevice(gpa, "/X1/Q", &b));
    try testing.expectEqualStrings("no instance `Q` on the path `/X1/Q`", b.items);
    b.clearRetainingCapacity();
    try testing.expectError(error.NotAPath, o.map.spiceDevice(gpa, "a//b", &b));
    try testing.expectEqualStrings("`a//b` is not an instance path", b.items);
}
