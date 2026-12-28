//! Cached write-backs and the presenters' change logs, against a fresh build.
// tidy: allow-file(missing-assertion) test helpers: expect* are the checks

const std = @import("std");
const testing = std.testing;
const doc = @import("../../doc/doc.zig");
const common = @import("common.zig");
const inc = @import("incremental.zig");
const state = @import("../state.zig");
const values = @import("../values.zig");
const gpa = common.gpa;
const CellState = state.CellState;
const Op = doc.Op;
const Session = inc.Session;
const DEV = inc.DEV;
const cell = inc.cell;
const expectFresh = inc.expectFresh;

fn tgt(kind: @import("../../format/format.zig").RecordKind, key: []const u8) doc.Target {
    return .{ .kind = kind, .key = key };
}

fn gVal(st: *const CellState) struct { values.Val, bool } {
    for (st.graph.var_name.items, 0..) |n, v| {
        if (std.mem.eql(u8, st.names.get(n), "g")) {
            const node = st.graph.params + v;
            return .{ st.graph.vals.items[node], st.graph.unverified.items[node] };
        }
    }
    unreachable;
}

fn gmidW(ctx: ?*anyopaque, nm: []const u8, args: []const @import("../../expr/expr.zig").Value) ?values.FuncResult {
    _ = ctx;
    if (!std.mem.eql(u8, nm, "gmid.w")) return null;
    return .{ .value = switch (args[0]) {
        .int => |i| .{ .num = @as(f64, @floatFromInt(i)) * 10.0 },
        else => .{ .num = -1.0 },
    } };
}

test "cached attribute edits refresh without a rebuild" {
    var ca: std.heap.ArenaAllocator = .init(gpa);
    defer ca.deinit();
    const base = try cell(ca.allocator(), 8);
    const replaced = try std.mem.replaceOwned(u8, ca.allocator(), base, "  w a+k2\n", "  w g\n");
    const src_text = try std.fmt.allocPrint(
        ca.allocator(),
        "{s}var g \"gmid.w(a)\"\n  cached 2 00aa\n",
        .{replaced},
    );
    var s = try Session.init(&.{ .{ "dev.shprim", DEV }, .{ "cell.shcomp", src_text } });
    defer s.deinit();
    {
        var st = try s.build();
        defer st.deinit(gpa);
        try testing.expect(gVal(&st)[0].eql(.{ .int = 2 }));
        try testing.expect(gVal(&st)[1]);
        const m0_w = st.graph.instParam(0, 0).?;
        try testing.expect(st.graph.unverified.items[m0_w]);
        const two = @constCast(&[_][]const u8{ "3.5", "00bb" });
        const ops = [_]Op{
            .{ .set_attr = .{ .target = tgt(.@"var", "g"), .key = "cached", .values = two } },
            .{ .remove_attr = .{ .target = tgt(.@"var", "g"), .key = "cached" } },
        };
        for (ops, 0..) |op, k| {
            const applied = (try s.commit(&.{op})).?;
            const done = try st.recompute(gpa, s.src(), applied);
            try testing.expect(!done.graph);
            try testing.expectEqual(state.NetChange.unchanged, done.nets);
            try expectFresh(&s, &st, null, 0);
            if (k == 0) {
                try testing.expect(gVal(&st)[0].eql(.{ .num = 3.5 }));
                try testing.expect(gVal(&st)[1]);
                try testing.expect(st.graph.vals.items[m0_w].eql(.{ .num = 3.5 }));
            } else try testing.expectEqual(@import("../../expr/expr.zig").Code.X006, gVal(&st)[0].err.code);
        }
    }
    s.funcs = .{ .callFn = gmidW };
    var st = try s.build();
    defer st.deinit(gpa);
    try testing.expect(gVal(&st)[0].eql(.{ .num = 10.0 }));
    try testing.expect(!gVal(&st)[1]);
    const op: Op = .{
        .set_attr = .{
            .target = tgt(.@"var", "g"),
            .key = "cached",
            .values = @constCast(&[_][]const u8{ "10", "00cc" }),
        },
    };
    const applied = (try s.commit(&.{op})).?;
    const done = try st.recompute(gpa, s.src(), applied);
    try testing.expect(!done.graph);
    try testing.expectEqual(@as(usize, 0), done.evaluated);
    try testing.expect(gVal(&st)[0].eql(.{ .num = 10.0 }));
}

test "cached param edits refresh without a rebuild" {
    var ca: std.heap.ArenaAllocator = .init(gpa);
    defer ca.deinit();
    const a = ca.allocator();
    const t1 = try std.mem.replaceOwned(
        u8,
        a,
        try cell(a, 8),
        "param p 3\n",
        "param p 3\nparam q \"gmid.w(p)\"\n  cached 4 00aa\n",
    );
    const t2 = try std.mem.replaceOwned(u8, a, t1, "  l p+a\n", "  l q\n");
    var s = try Session.init(&.{ .{ "dev.shprim", DEV }, .{ "cell.shcomp", t2 } });
    defer s.deinit();
    var st = try s.build();
    defer st.deinit(gpa);
    try testing.expect(st.graph.vals.items[1].eql(.{ .int = 4 }));
    try testing.expect(st.graph.unverified.items[1]);
    const m2_l = st.graph.instParam(2, 1).?;
    try testing.expect(st.graph.vals.items[m2_l].eql(.{ .int = 4 }));
    const ops = [_]Op{
        .{
            .set_attr = .{
                .target = tgt(.param, "q"),
                .key = "cached",
                .values = @constCast(&[_][]const u8{ "2.5", "00bb" }),
            },
        },
        .{ .remove_attr = .{ .target = tgt(.param, "q"), .key = "cached" } },
    };
    for (ops, 0..) |op, k| {
        const applied = (try s.commit(&.{op})).?;
        const done = try st.recompute(gpa, s.src(), applied);
        try testing.expect(!done.graph);
        try testing.expectEqual(state.NetChange.unchanged, done.nets);
        try expectFresh(&s, &st, null, 0);
        if (k == 0) {
            try testing.expect(st.graph.vals.items[1].eql(.{ .num = 2.5 }));
            try testing.expect(st.graph.unverified.items[1]);
        } else try testing.expectEqual(@import("../../expr/expr.zig").Code.X006, st.graph.vals.items[1].err.code);
    }
}

test "change logs: an unchanged epoch means no rows changed" {
    var ca: std.heap.ArenaAllocator = .init(gpa);
    defer ca.deinit();
    var s = try Session.init(
        &.{ .{ "dev.shprim", DEV }, .{ "cell.shcomp", try cell(ca.allocator(), 8) } },
    );
    defer s.deinit();
    var st = try s.build();
    defer st.deinit(gpa);
    try testing.expect(st.violationsSince(st.pass) == .current);
    try testing.expect(st.netsSince(st.nets_epoch) == .current);
    try testing.expect(st.violationsSince(0) == .all);
    const pass = st.pass;
    const epoch = st.nets_epoch;
    const one = try s.ar().alloc([]const u8, 3);
    one[0] = "40";
    one[1] = "0";
    one[2] = "R0";
    const op: Op = .{
        .set_attr = .{
            .target = .{ .kind = .inst, .key = &common.id(1) },
            .key = "at",
            .values = one,
        },
    };
    const applied = (try s.commit(&.{op})).?;
    const done = try st.recompute(gpa, s.src(), applied);
    try testing.expectEqual(state.NetChange.patched, done.nets);
    try testing.expect(st.netsSince(epoch) == .delta);
    try testing.expect(st.netsSince(epoch).delta.len > 0);
    try testing.expect(st.violationsSince(pass) == .delta);
}
