//! Smoke tests on whole designs: the hand-written fixtures (inverter, a two-level OTA hierarchy, a
//! bus array). The `corpus_smoke` reads `$SCHEMIFY_CORPUS` from the environment; here the same
//! no-panic and determinism check runs over every fixture document as top (entity code reads no
//! environment).
// tidy: allow-file(missing-reserve) test output text, built once per check

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const common = @import("common.zig");
const elab = @import("../elaborate.zig");
const tables = @import("../tables.zig");
const values = @import("../values.zig");
const names_mod = @import("../names.zig");
const gpa = common.gpa;

const NAMES = [_][]const u8{
    "buffer.shcomp", "bus_tb.shbench", "cap.shprim",       "inv.shcomp",  "inv_tb.shbench",
    "nmos.shprim",   "opamp.shcomp",   "opamp_tb.shbench", "pmos.shprim", "vsource.shprim",
};

/// The fixtures, indexed and opened (one library, the project's own).
const Fixtures = struct {
    pr: common.Proj,
    texts: [NAMES.len][]u8,

    fn init() !Fixtures {
        var texts: [NAMES.len][]u8 = undefined;
        var files: [NAMES.len]common.File = undefined;
        var buf: [64]u8 = undefined;
        for (NAMES, &texts, &files) |n, *t, *f| {
            t.* = try common.readFixture(try std.fmt.bufPrint(&buf, "elab/fixtures/{s}", .{n}));
            f.* = .{ n, t.* };
        }
        return .{ .pr = try common.Proj.init(&files), .texts = texts };
    }

    fn deinit(f: *Fixtures) void {
        f.pr.deinit();
        for (f.texts) |t| gpa.free(t);
    }

    fn run(f: *Fixtures, name: []const u8) !tables.Elab {
        const k = for (NAMES, 0..) |n, i| {
            if (std.mem.eql(u8, n, name)) break i;
        } else unreachable;
        return elab.elaborate(gpa, &f.pr.p, f.pr.hs.items[k], .{}, values.no_funcs);
    }
};

fn row(e: *const tables.Elab, d: u32, name: []const u8) usize {
    const r = e.instsOf(d);
    for (r[0]..r[1]) |x| if (std.mem.eql(u8, e.names.get(e.insts.name.items[x]), name)) return x;
    unreachable;
}

fn conns(a: Allocator, e: *const tables.Elab, r: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (e.conns(r), 0..) |n, k| {
        if (k > 0) try out.append(a, ' ');
        try out.appendSlice(a, if (n == names_mod.NONE) "-" else e.names.get(n));
    }
    return out.items;
}

test "inverter bench" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var f = try Fixtures.init();
    defer f.deinit();
    var e = try f.run("inv_tb.shbench");
    defer e.deinit(gpa);
    try testing.expect(!e.violations.blocking());
    const x1 = row(&e, e.top, "X1");
    try testing.expectEqualStrings("in out", try conns(a, &e, x1));
    const inv = e.insts.target.items[x1].def;
    try testing.expectEqualStrings("Y A 0 0", try conns(a, &e, row(&e, inv, "MN")));
    try testing.expectEqualStrings("vdd! A Y vdd!", try conns(a, &e, row(&e, inv, "MP")));
    try testing.expectEqual(@as(usize, 1), e.bench.var_text.items.len);
    try testing.expectEqualStrings("1.8", e.names.get(e.bench.var_text.items[0]));
    try testing.expect(std.mem.startsWith(u8, e.names.get(e.defs.name.items[inv]), "inv__"));
}

test "opamp hierarchy specializes per size" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var f = try Fixtures.init();
    defer f.deinit();
    var e = try f.run("opamp_tb.shbench");
    defer e.deinit(gpa);
    try testing.expect(!e.violations.blocking());
    var names: [5][]const u8 = undefined;
    try testing.expectEqual(@as(usize, 5), e.defs.name.items.len);
    for (&names, e.defs.name.items) |*n, d| n.* = e.names.get(d);
    std.mem.sort([]const u8, &names, {}, common.lessStr);
    try testing.expectEqualStrings("buffer", names[0]);
    try testing.expect(std.mem.startsWith(u8, names[1], "buffer__"));
    try testing.expectEqualStrings("opamp", names[2]);
    try testing.expect(std.mem.startsWith(u8, names[3], "opamp__"));
    try testing.expectEqual(@as(u64, 3 * 9 + 2), try e.flatLeaves(gpa, e.top));
    const b1 = row(&e, e.top, "B1");
    const b3 = row(&e, e.top, "B3");
    try testing.expectEqual(e.insts.target.items[b1], e.insts.target.items[b3]);
    const buf = e.insts.target.items[b1].def;
    try testing.expectEqualStrings("IN OUT OUT IB", try conns(a, &e, row(&e, buf, "X1")));
    const amp = e.insts.target.items[row(&e, buf, "X1")].def;
    try testing.expectEqualStrings("vdd! n2 OUT vdd!", try conns(a, &e, row(&e, amp, "M6")));
    var it = std.mem.tokenizeScalar(u8, try conns(a, &e, row(&e, amp, "M2")), ' ');
    _ = it.next();
    _ = it.next();
    try testing.expectEqualStrings("tail", it.next().?);
}

test "bus array slices per element" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var f = try Fixtures.init();
    defer f.deinit();
    var e = try f.run("bus_tb.shbench");
    defer e.deinit(gpa);
    try testing.expect(!e.violations.blocking());
    try testing.expectEqualStrings("din[3] dout[0]", try conns(a, &e, row(&e, e.top, "X[3]")));
    try testing.expectEqualStrings("din[0] dout[3]", try conns(a, &e, row(&e, e.top, "X[0]")));
    try testing.expectEqual(@as(usize, 8), e.violations.count(.W016));
}

test "every fixture as top elaborates deterministically" {
    var f = try Fixtures.init();
    defer f.deinit();
    for (NAMES) |n| {
        var e1 = try f.run(n);
        defer e1.deinit(gpa);
        var e2 = try f.run(n);
        defer e2.deinit(gpa);
        try testing.expectEqual(e1.defs.cell.items.len, e2.defs.cell.items.len);
        try testing.expectEqual(e1.insts.name.items.len, e2.insts.name.items.len);
        try testing.expectEqual(e1.violations.rows.items.len, e2.violations.rows.items.len);
        for (e1.insts.conn.items, e2.insts.conn.items) |x, y| {
            try testing.expectEqual(x == names_mod.NONE, y == names_mod.NONE);
            if (x != names_mod.NONE) try testing.expectEqualStrings(
                e1.names.get(x),
                e2.names.get(y),
            );
        }
        for (e1.violations.rows.items, e2.violations.rows.items) |x, y| {
            try testing.expectEqualStrings(e1.names.get(x.detail), e2.names.get(y.detail));
        }
    }
}
