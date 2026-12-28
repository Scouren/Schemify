//! Geometry edits: connectivity patched per touched net, against a fresh build.
// tidy: allow-file(missing-assertion) test generators and dumps: expect* are the checks
// tidy: allow-file(function-too-long) generators mirror the test helpers draw for draw
// tidy: allow-file(print-in-loop) a failing case prints its inputs once, then fails
// tidy: allow-file(large-generic-function) test-only helpers, one instantiation each

// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures and oracles: built once
// per test, their sizes depend on the fixture

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const doc = @import("../../doc/doc.zig");
const format = @import("../../format/format.zig");
const common = @import("common.zig");
const inc = @import("incremental.zig");
const state = @import("../state.zig");
const names_mod = @import("../names.zig");
const violations = @import("../violations.zig");
const gpa = common.gpa;
const Mix = common.Mix;
const CellState = state.CellState;
const Op = doc.Op;

const NET_NAMES = [_][]const u8{ "a", "b", "d[1:0]", "d[1]", "d[0]", "vdd!", "0", "P", "2*a", "Q" };
const ORIENTS = [_][]const u8{ "R0", "R90", "R180", "R270", "MR0", "MR90", "MR180", "MR270" };

fn grid(rng: *Mix) i64 {
    return rng.range(-6, 6) * 10_000;
}

fn geoCell(ar: Allocator, rng: *Mix) ![]const u8 {
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(
        ar,
        "schemify 1 shcomp\n\npin P inout 0 0\npin B[1:0] inout 0 20\n\nimpl sch schematic\n\n",
    );
    for (0..5) |i| {
        const o = ORIENTS[@intCast(rng.below(8))];
        const x = grid(rng);
        const y = grid(rng);
        try s.print(
            ar,
            "inst {s} ./dev\n  at {s} {s} {s}\n  name X{d}\n",
            .{ &common.id(100 + i), try common.c(ar, x), try common.c(ar, y), o, i },
        );
    }
    for (0..12) |k| {
        const x = grid(rng);
        const y = grid(rng);
        const len = rng.range(1, 4) * 10_000;
        const horiz = rng.chance(50);
        const x2 = if (horiz) x + len else x;
        const y2 = if (horiz) y else y + len;
        try s.print(
            ar,
            "wire {s} {s} {s} {s} {s}\n",
            .{
                &common.id(200 + k),
                try common.c(ar, x),
                try common.c(ar, y),
                try common.c(ar, x2),
                try common.c(ar, y2),
            },
        );
    }
    for (0..3) |k| {
        const nm = NET_NAMES[@intCast(rng.below(7))];
        const x = try common.c(ar, grid(rng));
        const y = try common.c(ar, grid(rng));
        try s.print(ar, "label {s} {s} {s} R0 {s}\n", .{ &common.id(300 + k), x, y, nm });
    }
    var xs: [6][]const u8 = undefined;
    for (&xs) |*x| x.* = try common.c(ar, grid(rng));
    try s.print(
        ar,
        "port {s} {s} {s} R0 P\nport {s} {s} {s} R0 B[1:0]\nnoconn {s} {s} {s}\n",
        .{
            &common.id(400),
            xs[0],
            xs[1],
            &common.id(401),
            xs[2],
            xs[3],
            &common.id(402),
            xs[4],
            xs[5],
        },
    );
    return s.items;
}

fn pick(ar: Allocator, rng: *Mix, d: *const doc.Document, kind: format.RecordKind) !?[]const u8 {
    const ids = switch (kind) {
        .wire => d.wires.items(.id),
        .label => d.labels.items(.id),
        .port => d.ports.items(.id),
        .noconn => d.noconns.items(.id),
        else => d.instances.items(.id),
    };
    if (ids.len == 0) return null;
    return try ids[@intCast(rng.below(ids.len))].dupe(ar, &d.strings);
}

fn rec(ar: Allocator, kind: format.RecordKind, fields: []const []const u8) !doc.RecordBuf {
    var r = doc.RecordBuf.init(kind);
    for (fields) |f| r = try r.field(ar, f);
    return r;
}

fn setF(kind: format.RecordKind, key: []const u8, index: u32, value: []const u8) Op {
    return .{
        .set_field = .{ .target = .{ .kind = kind, .key = key }, .index = index, .value = value },
    };
}

fn del(kind: format.RecordKind, key: []const u8) Op {
    return .{ .delete = .{ .kind = kind, .key = key } };
}

fn vals(ar: Allocator, xs: []const []const u8) ![][]const u8 {
    return ar.dupe([]const u8, xs);
}

/// One random geometry op.
fn geoOp(ar: Allocator, rng: *Mix, d: *const doc.Document) !?Op {
    const nm = NET_NAMES[@intCast(rng.below(NET_NAMES.len))];
    return switch (rng.below(16)) {
        0...2 => blk: {
            const x = grid(rng);
            const y = grid(rng);
            var dx: i64 = 0;
            var dy: i64 = 0;
            switch (rng.below(5)) {
                0 => {
                    dx = rng.range(-3, 3) * 10_000;
                    dy = rng.range(-3, 3) * 10_000;
                },
                1, 2 => dx = rng.range(1, 4) * 10_000,
                else => dy = rng.range(1, 4) * 10_000,
            }
            break :blk .{
                .insert = .{
                    .rec = try rec(
                        ar,
                        .wire,
                        &.{
                            "-",
                            try common.c(ar, x),
                            try common.c(ar, y),
                            try common.c(ar, x + dx),
                            try common.c(ar, y + dy),
                        },
                    ),
                },
            };
        },
        3, 4 => if (try pick(ar, rng, d, .wire)) |k| del(.wire, k) else null,
        5 => if (try pick(ar, rng, d, .wire)) |k| blk: {
            const index: u32 = @intCast(1 + rng.below(4));
            break :blk setF(.wire, k, index, try common.c(ar, grid(rng)));
        } else null,
        6, 7 => blk: {
            const x = try common.c(ar, grid(rng));
            const y = try common.c(ar, grid(rng));
            break :blk .{ .insert = .{ .rec = try rec(ar, .label, &.{ "-", x, y, "R0", nm }) } };
        },
        8 => if (try pick(ar, rng, d, .label)) |k| setF(.label, k, 4, nm) else null,
        9 => if (try pick(ar, rng, d, .label)) |k| blk: {
            const index: u32 = @intCast(1 + rng.below(2));
            break :blk setF(.label, k, index, try common.c(ar, grid(rng)));
        } else null,
        10 => if (try pick(ar, rng, d, .label)) |k| del(.label, k) else null,
        11 => blk: {
            if (try pick(ar, rng, d, .noconn)) |k| if (rng.chance(50)) break :blk del(.noconn, k);
            const x = try common.c(ar, grid(rng));
            const y = try common.c(ar, grid(rng));
            break :blk .{ .insert = .{ .rec = try rec(ar, .noconn, &.{ "-", x, y }) } };
        },
        12 => blk: {
            const texts = [_][]const u8{ "P", "B[1:0]", "Q" };
            const text = texts[@intCast(rng.below(3))];
            const k = try pick(ar, rng, d, .port) orelse break :blk null;
            if (rng.chance(30)) break :blk del(.port, k);
            if (rng.chance(50)) break :blk setF(.port, k, 4, text);
            break :blk setF(.port, k, 1, try common.c(ar, grid(rng)));
        },
        13, 14 => |r| blk: {
            if (r == 13 and rng.chance(50)) {
                const k = try pick(ar, rng, d, .inst) orelse break :blk null;
                const ns = [_][]const u8{ "X0", "X9", "Y[1:0]", "X1" };
                break :blk .{
                    .set_attr = .{
                        .target = .{ .kind = .inst, .key = k },
                        .key = "name",
                        .values = try vals(ar, &.{ns[@intCast(rng.below(4))]}),
                    },
                };
            }
            const k = try pick(ar, rng, d, .inst) orelse break :blk null;
            const os = [_][]const u8{ "R0", "R90", "R180", "MR270" };
            const o = os[@intCast(rng.below(4))];
            const x = try common.c(ar, grid(rng));
            const y = try common.c(ar, grid(rng));
            break :blk .{
                .set_attr = .{
                    .target = .{ .kind = .inst, .key = k },
                    .key = "at",
                    .values = try vals(ar, &.{ x, y, o }),
                },
            };
        },
        else => blk: {
            const k = try pick(ar, rng, d, .label) orelse break :blk null;
            const target: doc.Target = .{ .kind = .label, .key = k };
            if (rng.chance(
                50,
            )) break :blk .{
                .set_attr = .{
                    .target = target,
                    .key = "global",
                    .values = try vals(ar, &.{"true"}),
                },
            };
            const x = try common.c(ar, grid(rng));
            const y = try common.c(ar, grid(rng));
            break :blk .{
                .put = .{ .target = target, .rec = try rec(ar, .label, &.{ k, x, y, "R0", nm }) },
            };
        },
    };
}

/// Everything connectivity derives, as sorted text keyed by object id (handles canonicalized): the
/// `nets_view`.
fn netsView(ar: Allocator, st: *const CellState, d: *const doc.Document) ![]const u8 {
    const n = &st.nets;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(ar, try common.canon(ar, &try common.realPartition(ar, d, n)));
    const tables = [_]struct { []const u8, []const doc.ObjId, []const u32 }{
        .{ "w", d.wires.items(.id), n.wire_net.items },
        .{ "l", d.labels.items(.id), n.label_net.items },
        .{ "p", d.ports.items(.id), n.port_net.items },
    };
    for (tables) |t| for (t[2], 0..) |c, r| {
        try out.print(ar, "{s}:{s} ", .{ t[0], try t[1][r].dupe(ar, &d.strings) });
        try net(ar, st, c, &out);
    };
    for (0..d.instances.len) |i| for (n.pins(i), 0..) |c, k| {
        try out.print(ar, "i:{s}:{d} ", .{ try d.instances.items(.id)[i].dupe(ar, &d.strings), k });
        try net(ar, st, c, &out);
    };
    for (n.conns.items, 0..) |b, k| {
        if (b == std.math.maxInt(
            u32,
        )) try out.print(
            ar,
            "conn {d} -\n",
            .{k},
        ) else try out.print(
            ar,
            "conn {d} {s} {d}\n",
            .{ k, st.names.get(n.bit_name.items[b]), n.bit_conns.items[b] },
        );
    }
    for ([_][]const u32{ n.port_bits.items, n.inh_bits.items }) |l| for (l) |b| try out.print(
        ar,
        "port bit {s}\n",
        .{st.names.get(n.bit_name.items[b])},
    );
    var live: std.ArrayList([]const u8) = .empty;
    for (0..n.net_name.items.len) |c| {
        if (n.net_width.items[c] == 0) continue;
        var l: std.ArrayList(u8) = .empty;
        try l.appendSlice(ar, "net ");
        try net(ar, st, @intCast(c), &l);
        try live.append(ar, l.items);
    }
    for (n.bit_name.items, 0..) |bn, b| {
        if (bn == names_mod.NONE) continue;
        try live.append(
            ar,
            try std.fmt.allocPrint(
                ar,
                "bit {s} g{d} c{d}\n",
                .{ st.names.get(bn), n.bit_global.items[b], n.bit_conns.items[b] },
            ),
        );
    }
    for (n.by_name.items) |r| try live.append(
        ar,
        try std.fmt.allocPrint(
            ar,
            "by_name {s} {s}\n",
            .{ st.names.get(r.name), st.names.get(n.bit_name.items[r.bit]) },
        ),
    );
    std.mem.sort([]const u8, live.items, {}, common.lessStr);
    for (live.items) |l| try out.appendSlice(ar, l);
    return out.items;
}

fn net(ar: Allocator, st: *const CellState, c: u32, out: *std.ArrayList(u8)) !void {
    const n = &st.nets;
    try out.print(
        ar,
        "{s} w{d} g{d} p{d} [",
        .{
            st.names.get(n.net_name.items[c]),
            n.net_width.items[c],
            n.net_global.items[c],
            n.net_pins.items[c],
        },
    );
    for (n.bitsOf(c)) |b| try out.print(ar, "{s},", .{st.names.get(n.bit_name.items[b])});
    try out.appendSlice(ar, "]\n");
}

/// Random geometry edit sequences with undo and redo: after every step the patched state
/// equals a fresh build and the delta chains. Returns how many steps were patched.
fn geometryRun(seed: u64, steps: usize) !usize {
    var rng: Mix = .{ .s = seed };
    var ca: std.heap.ArenaAllocator = .init(gpa);
    defer ca.deinit();
    var s = try inc.Session.init(
        &.{ .{ "dev.shprim", common.DEV }, .{ "cell.shcomp", try geoCell(ca.allocator(), &rng) } },
    );
    defer s.deinit();
    var st = try s.build();
    defer st.deinit(gpa);
    var patched: usize = 0;
    for (0..steps) |_| {
        _ = s.arena.reset(.retain_capacity);
        var applied: []const Op = undefined;
        if (rng.chance(20)) {
            applied = try s.revert(&rng) orelse continue;
        } else {
            var ops: std.ArrayList(Op) = .empty;
            for (0..1 + rng.below(2)) |_| if (try geoOp(
                s.ar(),
                &rng,
                s.d(),
            )) |op| try ops.append(s.ar(), op);
            applied = try s.commit(ops.items) orelse continue;
        }
        const before = try gpa.dupe(violations.Violation, st.violations.rows.items);
        defer gpa.free(before);
        const pass = st.pass;
        const done = try st.recompute(gpa, s.src(), applied);
        patched += @intFromBool(done.nets == .patched);
        var fresh = try s.build();
        defer fresh.deinit(gpa);
        var va: std.heap.ArenaAllocator = .init(gpa);
        defer va.deinit();
        try testing.expectEqualStrings(
            try netsView(va.allocator(), &fresh, s.d()),
            try netsView(va.allocator(), &st, s.d()),
        );
        try inc.expectFresh(&s, &st, before, pass);
    }
    return patched;
}

test "patched connectivity equals a full build after random geometry edits" {
    var patched: usize = 0;
    const seeds = if (builtin.mode == .debug) 8 else 64;
    for (0..seeds) |seed| patched += try geometryRun(seed, 60);
    try testing.expect(patched > 23 * seeds);
}

test "geometry edits patch like a full build" {
    const regressions = [_]u64{ 9114768308697810084, 11344658584150661570, 14784991667930105923 };
    for (regressions) |seed| _ = try geometryRun(seed, 30);
    var seeds: Mix = .{ .s = 0xfeed };
    const runs = if (builtin.mode == .debug) 4 else 32;
    for (0..runs) |_| _ = try geometryRun(seeds.next(), 30);
}

test "an edit far away keeps every other net" {
    var ca: std.heap.ArenaAllocator = .init(gpa);
    defer ca.deinit();
    const a = ca.allocator();
    var s0: std.ArrayList(u8) = .empty;
    try s0.appendSlice(a, "schemify 1 shcomp\n\npin P inout 0 0\n\nimpl sch schematic\n\n");
    for ([_]i64{ 0, 1_000_000 }) |side| {
        var k: i64 = 0;
        while (k < 20) : (k += 1) {
            const x = side + k * 20_000;
            try s0.print(
                a,
                "wire {s} {s} 0 {s} {s}\n",
                .{
                    &common.id(@intCast(@divTrunc(side, 1000) + k + 10)),
                    try common.c(a, x),
                    try common.c(a, x),
                    try common.c(a, 10_000),
                },
            );
            if (@mod(
                k,
                4,
            ) == 0) try s0.print(
                a,
                "label {s} {s} 0 R0 n{d}\n",
                .{ &common.id(@intCast(@divTrunc(side, 1000) + k + 5000)), try common.c(a, x), k },
            );
        }
    }
    try s0.print(a, "port {s} {s} 0 R0 P\n", .{ &common.id(9_999), try common.c(a, -100_000) });
    var s = try inc.Session.init(&.{ .{ "dev.shprim", common.DEV }, .{ "cell.shcomp", s0.items } });
    defer s.deinit();
    var st = try s.build();
    defer st.deinit(gpa);
    const before = try left(a, &st, s.d());
    const wire = try rec(
        a,
        .wire,
        &.{
            "-",
            try common.c(a, 1_000_000),
            try common.c(a, 10_000),
            try common.c(a, 1_040_000),
            try common.c(a, 10_000),
        },
    );
    const edits = [_]Op{
        .{ .insert = .{ .rec = wire } },
        setF(.label, &common.id(1_000 + 4 + 5000), 4, "n0"),
        del(.wire, &common.id(1_000 + 7 + 10)),
    };
    for (edits) |op| {
        const applied = (try s.commit(&.{op})).?;
        const done = try st.recompute(gpa, s.src(), applied);
        try testing.expectEqual(state.NetChange.patched, done.nets);
        try testing.expectEqualStrings(before, try left(a, &st, s.d()));
        var fresh = try s.build();
        defer fresh.deinit(gpa);
        try testing.expectEqualStrings(try netsView(a, &fresh, s.d()), try netsView(a, &st, s.d()));
    }
}

fn hasDetail(st: *const CellState, part: []const u8) bool {
    for (st.violations.rows.items) |v| {
        if (std.mem.indexOf(u8, st.names.get(v.detail), part) != null) return true;
    }
    return false;
}

test "findings the patcher and the full pass share read the same after edits" {
    var ca: std.heap.ArenaAllocator = .init(gpa);
    defer ca.deinit();
    const a = ca.allocator();
    const cell_text = try std.fmt.allocPrint(
        a,
        "schemify 1 shcomp\n\npin P inout 0 0\n\nimpl sch schematic\n\n" ++
            "inst {s} ./dev\n  at 0 0 R0\n  name X0\n" ++
            "inst {s} ./dev\n  at 100 0 R0\n  name X1\n" ++
            "wire {s} 0 0 20 0\n\nport {s} -100 0 R0 P\n",
        .{ &common.id(1), &common.id(2), &common.id(10), &common.id(3) },
    );
    const files = [_]common.File{ .{ "dev.shprim", common.DEV }, .{ "cell.shcomp", cell_text } };
    var s = try inc.Session.init(&files);
    defer s.deinit();
    var st = try s.build();
    defer st.deinit(gpa);
    // W004 counts the pins alone on their net. common.DEV has A (0,0), B (20,0), C (0,30) at
    // R0, so the wire (0,0)-(20,0) joins X0's A and B only: lone are X0.C and X1's A, B, C.
    try testing.expectEqual(@as(usize, 4), st.violations.count(.W004));
    const wire = try rec(a, .wire, &.{ "-", "0", "0", "20", "0" });
    const low = try rec(a, .label, &.{ "-", "0", "0", "R0", "d[0]" });
    const high = try rec(a, .label, &.{ "-", "20", "0", "R0", "d[1:0]" });
    const wide = try rec(a, .label, &.{ "-", "100", "0", "R0", "70000*a" });
    const edits = [_]Op{
        del(.wire, &common.id(10)),
        .{ .insert = .{ .rec = wire } },
        .{ .insert = .{ .rec = low } },
        .{ .insert = .{ .rec = high } },
        .{ .insert = .{ .rec = wide } },
    };
    for (edits, 0..) |op, step| {
        const applied = (try s.commit(&.{op})).?;
        const before = try gpa.dupe(violations.Violation, st.violations.rows.items);
        defer gpa.free(before);
        const pass = st.pass;
        const done = try st.recompute(gpa, s.src(), applied);
        // Wire and label inserts and deletes are geometry ops; none is a global label or
        // shorts two names (E003), so `update` takes each (live_patch.update's `false` exits).
        try testing.expectEqual(state.NetChange.patched, done.nets);
        try inc.expectFresh(&s, &st, before, pass);
        switch (step) {
            // The wire is gone: X0.A and X0.B are alone too.
            0 => try testing.expectEqual(@as(usize, 6), st.violations.count(.W004)),
            // A new wire joins them again.
            1 => try testing.expectEqual(@as(usize, 4), st.violations.count(.W004)),
            3 => try testing.expect(hasDetail(&st, "name one net")),
            4 => try testing.expect(hasDetail(&st, "is wider than 65535 bits")),
            else => {},
        }
    }
}

/// The left cluster's nets: handle, name and bits per wire.
fn left(a: Allocator, st: *const CellState, d: *const doc.Document) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..d.wires.len) |w| {
        if (d.wires.items(.x1)[w] >= 500_000) continue;
        const c = st.nets.wire_net.items[w];
        try out.print(
            a,
            "{d} {s} {any}\n",
            .{ c, st.names.get(st.nets.net_name.items[c]), st.nets.bitsOf(c) },
        );
    }
    return out.items;
}
