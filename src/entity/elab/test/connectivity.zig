//! Connectivity against its oracles: the naive O(n^2) reference on random schematics, metamorphic
//! sheet transforms, and the tables of naming, bus, bundle and iterated-instance cases.
// tidy: allow-file(missing-assertion) test generators and dumps: expect* are the checks
// tidy: allow-file(function-too-long) generators mirror the test helpers draw for draw
// tidy: allow-file(print-in-loop) a failing case prints its inputs once, then fails
// tidy: allow-file(large-generic-function) test-only helpers, one instantiation each

// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures and oracles: built once
// per test, their sizes depend on the fixture

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const assert = std.debug.assert;
const doc = @import("../../doc/doc.zig");
const format = @import("../../format/format.zig");
const common = @import("common.zig");
const nets = @import("../nets.zig");
const gpa = common.gpa;
const Mix = common.Mix;
const state = @import("../state.zig");
const values = @import("../values.zig");
const St = state.CellState;

var passes: state.Passes = .{};

fn build(p: *const doc.project.Project, h: doc.open.DocHandle) !St {
    return (try St.build(
        gpa,
        .{ .project = p, .h = h, .funcs = values.no_funcs, .passes = &passes },
    )).?;
}

const PINS = [_][2]i64{ .{ 0, 0 }, .{ 20_000, 0 }, .{ 0, 30_000 } };

pub const Bench = struct {
    pr: common.Proj,
    st: St,
    arena: std.heap.ArenaAllocator,

    pub fn init(bench: []const u8, cells: []const common.File) !Bench {
        var files: std.ArrayList(common.File) = .empty;
        defer files.deinit(gpa);
        try files.appendSlice(gpa, cells);
        try files.append(gpa, .{ "tb.shbench", bench });
        var pr = try common.Proj.init(files.items);
        errdefer pr.deinit();
        const st = try build(&pr.p, pr.last());
        return .{ .pr = pr, .st = st, .arena = .init(gpa) };
    }

    pub fn deinit(b: *Bench) void {
        b.st.deinit(gpa);
        b.pr.deinit();
        b.arena.deinit();
    }

    fn d(b: *const Bench) *const doc.Document {
        return b.pr.p.doc(b.pr.last()).?;
    }

    fn row(b: *const Bench, name: []const u8) usize {
        const dd = b.d();
        for (dd.instances.items(.name), 0..) |n, i| {
            if (std.mem.eql(u8, dd.strings.get(n), name)) return i;
        }
        unreachable;
    }

    /// Net names of every connection of instance `name`, element by element, as
    /// `a b c|d e f` (elements split by `|`, `-` unconnected).
    pub fn conns(b: *Bench, name: []const u8) ![]const u8 {
        const ar = b.arena.allocator();
        const i = b.row(name);
        const st = &b.st;
        const f = &st.ifaces.items[st.inst_iface.items[i]];
        const w = f.bits_total;
        const start = st.nets.conn_start.items[i];
        var out: std.ArrayList(u8) = .empty;
        for (0..st.nets.elems(i).len) |k| {
            if (k > 0) try out.append(ar, '|');
            for (st.nets.conns.items[start + k * w ..][0..w], 0..) |bit, j| {
                if (j > 0) try out.append(ar, ' ');
                const t = if (bit == nets.NO_NET) "-" else st.names.get(
                    st.nets.bit_name.items[bit],
                );
                try out.appendSlice(ar, t);
            }
        }
        return out.items;
    }

    pub fn count(b: *const Bench, code: []const u8) usize {
        var n: usize = 0;
        for (b.st.violations.rows.items) |v| n += @intFromBool(
            std.mem.eql(u8, v.code.asStr(), code),
        );
        return n;
    }

    fn checkOracle(b: *Bench) !void {
        const ar = b.arena.allocator();
        const want = try common.canon(ar, &try common.naivePartition(ar, b.d(), &PINS));
        const got = try common.canon(ar, &try common.realPartition(ar, b.d(), &b.st.nets));
        try testing.expectEqualStrings(want, got);
    }
};

fn checkAgainstOracle(bench: []const u8) !void {
    var b = try Bench.init(bench, &.{.{ "dev.shprim", common.DEV }});
    defer b.deinit();
    b.checkOracle() catch |e| {
        std.debug.print("bench:\n{s}\n", .{bench});
        return e;
    };
}

test "components equal the naive reference" {
    var seeds: Mix = .{ .s = 0xc0ffee };
    var cases: [97][2]u64 = undefined;
    cases[0] = .{ 626388191835905844, 6 }; // the proptest regression
    for (cases[1..]) |*cs| cs.* = .{ seeds.next(), seeds.below(80) };
    for (cases) |cs| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var rng: Mix = .{ .s = cs[0] };
        const bench = try common.randomBench(
            arena.allocator(),
            &rng,
            @intCast(cs[1]),
            (cs[0] % 1000) * 100,
        );
        try checkAgainstOracle(bench);
    }
}

fn turns(orient: []const u8) i64 {
    const o = if (orient[0] == 'M') orient[1..] else orient;
    if (std.mem.eql(u8, o, "R0")) return 0;
    if (std.mem.eql(u8, o, "R90")) return 1;
    if (std.mem.eql(u8, o, "R180")) return 2;
    return 3;
}

fn unId(text: []const u8) u64 {
    for (0..1_000_000) |n| if (std.mem.eql(u8, &common.id(n), text)) return n;
    unreachable;
}

/// A whole-sheet transform: orientation, shift, record order reversed, ids renumbered.
const Xform = struct { orient: []const u8, shift: [2]i64, reverse: bool, reid: bool };

/// Rewrites a bench through a whole-sheet transform.
fn transform(ar: std.mem.Allocator, bench: []const u8, x: Xform) ![]const u8 {
    assert(x.orient.len >= 2);
    var pr = try common.Proj.init(&.{ .{ "dev.shprim", common.DEV }, .{ "tb.shbench", bench } });
    defer pr.deinit();
    const d = pr.docAt(1);
    var recs: std.ArrayList([]const u8) = .empty;
    try instRecs(ar, d, x, &recs);
    try wireRecs(ar, d, x, &recs);
    try markRecs(ar, d, x, &recs);
    assert(recs.items.len == d.instances.len + d.wires.len + d.labels.len + d.noconns.len);
    if (x.reverse) std.mem.reverse([]const u8, recs.items);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(ar, "schemify 1 shbench\n\n");
    for (recs.items) |r| try out.appendSlice(ar, r);
    return out.items;
}

/// The instance records of `d` under `x`.
fn instRecs(
    ar: std.mem.Allocator,
    d: *const doc.Document,
    x: Xform,
    recs: *std.ArrayList([]const u8),
) !void {
    const s = &d.strings;
    const m = x.orient[0] == 'M';
    const t = turns(x.orient);
    const inst = d.instances.slice();
    const before = recs.items.len;
    for (0..inst.len) |i| {
        const p = common.placeRef(inst.items(.x)[i], inst.items(.y)[i], x.orient, x.shift);
        const o = inst.items(.orient)[i];
        const k: i64 = @backingInt(o) % 4;
        const k2 = @mod(t + (if (m) -k else k), 4);
        const m2 = m != (@backingInt(o) >= 4);
        const word = try std.fmt.allocPrint(ar, "{s}R{d}", .{ if (m2) "M" else "", k2 * 90 });
        try recs.append(ar, try std.fmt.allocPrint(
            ar,
            "inst {s} ./dev\n  at {s} {s} {s}\n  name {s}\n",
            .{
                try newId(ar, d, inst.items(.id)[i], x.reid),
                try common.c(ar, p[0]),
                try common.c(ar, p[1]),
                word,
                s.get(inst.items(.name)[i]),
            },
        ));
    }
    assert(recs.items.len - before == inst.len);
}

/// The wire records of `d` under `x`.
fn wireRecs(
    ar: std.mem.Allocator,
    d: *const doc.Document,
    x: Xform,
    recs: *std.ArrayList([]const u8),
) !void {
    const w = d.wires.slice();
    const before = recs.items.len;
    for (0..w.len) |k| {
        const a = common.placeRef(w.items(.x1)[k], w.items(.y1)[k], x.orient, x.shift);
        const b = common.placeRef(w.items(.x2)[k], w.items(.y2)[k], x.orient, x.shift);
        try recs.append(ar, try std.fmt.allocPrint(
            ar,
            "wire {s} {s} {s} {s} {s}\n",
            .{
                try newId(ar, d, w.items(.id)[k], x.reid),
                try common.c(ar, a[0]),
                try common.c(ar, a[1]),
                try common.c(ar, b[0]),
                try common.c(ar, b[1]),
            },
        ));
    }
    assert(recs.items.len - before == w.len);
}

/// The label and noconn records of `d` under `x`.
fn markRecs(
    ar: std.mem.Allocator,
    d: *const doc.Document,
    x: Xform,
    recs: *std.ArrayList([]const u8),
) !void {
    const s = &d.strings;
    const before = recs.items.len;
    for (0..d.labels.len) |k| {
        const p = common.placeRef(d.labels.items(.x)[k], d.labels.items(.y)[k], x.orient, x.shift);
        try recs.append(ar, try std.fmt.allocPrint(
            ar,
            "label {s} {s} {s} R0 {s}\n",
            .{
                try newId(ar, d, d.labels.items(.id)[k], x.reid),
                try common.c(ar, p[0]),
                try common.c(ar, p[1]),
                s.get(d.labels.items(.text)[k]),
            },
        ));
    }
    for (0..d.noconns.len) |k| {
        const nc = d.noconns.slice();
        const p = common.placeRef(nc.items(.x)[k], nc.items(.y)[k], x.orient, x.shift);
        try recs.append(ar, try std.fmt.allocPrint(
            ar,
            "noconn {s} {s} {s}\n",
            .{
                try newId(ar, d, d.noconns.items(.id)[k], x.reid),
                try common.c(ar, p[0]),
                try common.c(ar, p[1]),
            },
        ));
    }
    assert(recs.items.len - before == d.labels.len + d.noconns.len);
}

fn newId(ar: std.mem.Allocator, d: *const doc.Document, oid: doc.ObjId, reid: bool) ![]const u8 {
    const old = try oid.dupe(ar, &d.strings);
    if (!reid) return old;
    return ar.dupe(u8, &common.id(unId(old) + 7_777));
}

/// Partition keyed by the object's id in the original id order (re-id'd copies compare).
fn partitionByIdOrder(ar: std.mem.Allocator, bench: []const u8, reid: bool) ![]const u8 {
    var b = try Bench.init(bench, &.{.{ "dev.shprim", common.DEV }});
    defer b.deinit();
    const part = try common.realPartition(ar, b.d(), &b.st.nets);
    var back: common.Partition = .empty;
    for (part.keys(), part.values()) |k, v| {
        if (!reid) {
            try back.put(ar, k, v);
            continue;
        }
        var it = std.mem.splitScalar(u8, k, ':');
        const kind = it.next().?;
        const oid = it.next().?;
        const rest = it.rest();
        const orig = common.id(unId(oid) - 7_777);
        const key = if (rest.len > 0) try std.fmt.allocPrint(
            ar,
            "{s}:{s}:{s}",
            .{ kind, &orig, rest },
        ) else try std.fmt.allocPrint(ar, "{s}:{s}", .{ kind, &orig });
        try back.put(ar, key, v);
    }
    return common.canon(ar, &back);
}

test "partitions survive every sheet orientation, shift, permutation and re-id" {
    var rng: Mix = .{ .s = 0x5eed };
    const orients = [_][]const u8{ "R0", "R90", "R180", "R270", "MR0", "MR90", "MR180", "MR270" };
    for (0..if (builtin.mode == .debug) 3 else 12) |round| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const ar = arena.allocator();
        const bench = try common.randomBench(ar, &rng, 70, 50_000 + round * 1000);
        const base = try partitionByIdOrder(ar, bench, false);
        for (orients) |o| {
            const shift = [2]i64{ rng.range(-50, 50) * 1000, rng.range(-50, 50) * 1000 };
            const rev = round % 2 == 0;
            const x: Xform = .{ .orient = o, .shift = shift, .reverse = rev, .reid = false };
            const moved = try transform(ar, bench, x);
            try testing.expectEqualStrings(base, try partitionByIdOrder(ar, moved, false));
        }
        const all: Xform = .{ .orient = "R0", .shift = .{ 0, 0 }, .reverse = true, .reid = true };
        const reid = try transform(ar, bench, all);
        try testing.expectEqualStrings(base, try partitionByIdOrder(ar, reid, true));
    }
}

test "the orientation transform matches the spec examples" {
    const place = nets.place;
    try testing.expectEqual([2]i32{ 0, 10 }, place(10, 0, .R90, 0, 0));
    try testing.expectEqual([2]i32{ -10, 0 }, place(10, 0, .R180, 0, 0));
    try testing.expectEqual([2]i32{ 0, -10 }, place(10, 0, .R270, 0, 0));
    try testing.expectEqual([2]i32{ 90, 105 }, place(10, 5, .MR0, 100, 100));
    try testing.expectEqual([2]i32{ -5, -10 }, place(10, 5, .MR90, 0, 0));
    for ([_][]const u8{ "R0", "R90", "R180", "R270", "MR0", "MR90", "MR180", "MR270" }) |o| {
        const got = place(7, 3, try format.Orient.parse(o), 11, 13);
        const want = common.placeRef(7, 3, o, .{ 11, 13 });
        try testing.expectEqual(want[0], got[0]);
        try testing.expectEqual(want[1], got[1]);
    }
    const max = std.math.maxInt(i32);
    try testing.expectEqual(max, place(max, 0, .R0, max, 0)[0]);
}

/// Checks the oracle, then that each group shares a component and each pair does not.
fn assertGroups(
    body: []const u8,
    same: []const []const []const u8,
    apart: []const [2][]const u8,
) !void {
    const bench = try std.fmt.allocPrint(gpa, "schemify 1 shbench\n\n{s}", .{body});
    defer gpa.free(bench);
    try checkAgainstOracle(bench);
    var b = try Bench.init(bench, &.{.{ "dev.shprim", common.DEV }});
    defer b.deinit();
    const part = try common.realPartition(b.arena.allocator(), b.d(), &b.st.nets);
    for (same) |group| for (group[1..]) |k| try testing.expectEqual(
        part.get(group[0]).?,
        part.get(k).?,
    );
    for (apart) |pair| try testing.expect(part.get(pair[0]).? != part.get(pair[1]).?);
}

test "junction rules" {
    try assertGroups(
        "wire 000001 0 0 100 0\nwire 000002 50 0 50 -40\n",
        &.{&.{ "w:000001", "w:000002" }},
        &.{},
    );
    try assertGroups(
        "wire 000001 0 0 100 0\nwire 000002 50 -50 50 50\n",
        &.{},
        &.{.{ "w:000001", "w:000002" }},
    );
    try assertGroups(
        "wire 000001 0 0 100 0\nlabel 000003 30 0 R0 a\ninst 000004 ./dev\n  at 60 0 R0\n" ++
            "  name X1\ninst 000005 ./dev\n  at 80 0 R0\n  name X2\n",
        &.{&.{ "w:000001", "l:000003", "p:000004:0", "p:000004:1", "p:000005:0" }},
        &.{.{ "p:000005:0", "p:000005:2" }},
    );
    try assertGroups(
        "wire 000001 0 0 100 100\nwire 000002 50 50 50 120\nwire 000003 50 49 0 49\n",
        &.{&.{ "w:000001", "w:000002" }},
        &.{.{ "w:000001", "w:000003" }},
    );
    try assertGroups(
        "wire 000001 0 0 0.004 0.002\nlabel 000002 0.002 0.001 R0 a\n" ++
            "label 000003 0.002 0 R0 b\nlabel 000004 0.001 0 R0 c\nlabel 000005 0.003 0.002 R0 d\n",
        &.{&.{ "w:000001", "l:000002" }},
        &.{ .{ "w:000001", "l:000003" }, .{ "w:000001", "l:000004" }, .{ "w:000001", "l:000005" } },
    );
    try assertGroups(
        "wire 000001 0 0 100 0\nwire 000002 100 0 200 0\nwire 000003 200.001 0 300 0\n",
        &.{&.{ "w:000001", "w:000002" }},
        &.{.{ "w:000002", "w:000003" }},
    );
}

pub const ONE = "schemify 1 shprim\n\npin P inout 0 0\n\nimpl spice spice\n";
pub const BUS = "schemify 1 shprim\n\npin D[3:0] inout 0 0\npin Q inout 0 20\n\nimpl spice spice\n";

test "naming rules" {
    {
        var b = try Bench.init(
            "schemify 1 shbench\n\ninst 000001 ./one\n  at 0 0 R0\n  name X1\n" ++
                "inst 000002 ./one\n  at 100 0 R0\n  name X2\ninst 000003 ./one\n" ++
                "  at 200 0 R0\n  name X3\nlabel 000004 0 0 R0 zed\n" ++
                "label 000005 0 0 R0 abc\nlabel 000006 100 0 R0 zed\n",
            &.{.{ "one.shprim", ONE }},
        );
        defer b.deinit();
        try testing.expectEqualStrings("abc", try b.conns("X1"));
        try testing.expectEqualStrings("abc", try b.conns("X2"));
        try testing.expectEqualStrings("net_000003_0", try b.conns("X3"));
        try testing.expectEqual(@as(usize, 1), b.count("E003"));
        try testing.expect(b.count("W004") > 0);
    }
    var b = try Bench.init(
        "schemify 1 shbench\n\ninst 000001 ./one\n  at 0 0 R0\n  name X1\n" ++
            "label 000004 0 0 R0 a\nlabel 000005 0 0 R0 vdd!\ninst 000002 ./one\n" ++
            "  at 50 0 R0\n  name X2\nlabel 000006 50 0 R0 0\n",
        &.{.{ "one.shprim", ONE }},
    );
    defer b.deinit();
    try testing.expectEqualStrings("vdd!", try b.conns("X1"));
    try testing.expectEqualStrings("0", try b.conns("X2"));
    var globals: usize = 0;
    for (b.st.nets.bit_global.items) |g| globals += g;
    try testing.expectEqual(@as(usize, 2), globals);
}

test "ports take precedence and bind interface pins" {
    const cell = "schemify 1 shcomp\n\npin IN in 0 0\npin OUT out 20 0\n" ++
        "pin VDD inout 0 -20\n  inherit vdd!\n\nimpl sch schematic\n\ninst 000001 ./one\n" ++
        "  at 0 0 R0\n  name X1\ninst 000002 ./one\n  at 100 0 R0\n  name X2\n" ++
        "port 000003 0 0 R0 IN\nlabel 000004 0 0 R0 zz\nport 000005 100 0 R0 OUT\n" ++
        "port 000006 300 0 R0 NOPE\nlabel 000007 500 0 R0 VDD\n";
    var pr = try common.Proj.init(&.{ .{ "one.shprim", ONE }, .{ "amp.shcomp", cell } });
    var b: Bench = .{ .st = try build(&pr.p, pr.last()), .pr = pr, .arena = .init(gpa) };
    defer b.deinit();
    try testing.expectEqualStrings("IN", try b.conns("X1"));
    try testing.expect(b.count("E003") > 0);
    try testing.expectEqual(@as(usize, 1), b.count("E012"));
    try testing.expect(b.count("E002") > 0);
    for ([_][]const u8{ "IN", "OUT", "VDD" }, 0..) |want, k| {
        const port = b.st.nets.port(k);
        try testing.expectEqual(@as(usize, 1), port.len);
        try testing.expectEqualStrings(want, b.st.names.get(b.st.nets.bit_name.items[port[0]]));
    }
}
