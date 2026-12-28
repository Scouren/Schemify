//! Undo/redo history: `applied` forgets cleared entries and stale handles; undo-all/redo-all reach
//! the recorded states; a commit clears redo and history is per document; the undo cap and the byte
//! budget drop the oldest entries and keep the saved depth; replaced shape coordinates count as
//! garbage.

const std = @import("std");
const builtin = @import("builtin");
const format = @import("../../format/format.zig");
const doc = @import("../doc.zig");
const common = @import("common.zig");
const gpa = common.gpa;
const Op = doc.Op;
const Outcome = doc.requests.Outcome;

fn commitOne(f: *common.Fixture, m: *common.Mix) !Outcome {
    // Until a generated op commits (most do; the generator is seeded).
    while (true) {
        const op = try common.genOp(f.ar(), m, f.d());
        const o = try f.run(try common.tx(f.ar(), &.{op}));
        if (o == .committed) return o;
    }
}

test "applied forgets cleared entries and stale handles" {
    var f = try common.Fixture.open(common.SEED_DOC, "cell.shcomp");
    defer f.deinit();
    var m: common.Mix = .{ .s = 7 };
    const committed = try commitOne(&f, &m);
    const undone = try f.run(.undo);
    try std.testing.expect(f.p.applied(f.h, undone).?.len > 0);
    try std.testing.expectEqual(null, f.p.applied(f.h, committed));
    const again = try commitOne(&f, &m);
    try std.testing.expect(f.p.applied(f.h, again) != null);
    try std.testing.expectEqual(null, f.p.applied(f.h, undone));
    try std.testing.expectEqual(null, f.p.applied(f.h, .nothing));
    _ = try f.p.close(gpa, f.h);
    try std.testing.expectEqual(null, f.p.applied(f.h, .{ .committed = 0 }));
}

test "undo all returns to the original and redo all to the forward state" {
    for (0..16) |seed| {
        var m: common.Mix = .{ .s = seed };
        var f = try common.Fixture.open(common.SEED_DOC, "cell.shcomp");
        defer f.deinit();
        const original = try f.canon();
        var commits: usize = 0;
        for (0..60) |_| {
            const op = try common.genOp(f.ar(), &m, f.d());
            if (try f.run(try common.tx(f.ar(), &.{op})) == .committed) commits += 1;
        }
        const forward = try f.canon();
        for (0..commits) |_| try std.testing.expect(try f.run(.undo) == .undone);
        try std.testing.expect(try f.run(.undo) == .nothing);
        try std.testing.expectEqualStrings(original, try f.canon());
        try std.testing.expect(!f.p.isDirty(f.h));
        for (0..commits) |_| try std.testing.expect(try f.run(.redo) == .redone);
        try std.testing.expectEqualStrings(forward, try f.canon());
    }
}

fn insWire(ar: std.mem.Allocator, id: []const u8) !doc.requests.Edit {
    const r = try common.rec(ar, .wire, &.{ id, "0", "0", "10", "0" });
    return common.tx(ar, &.{.{ .insert = .{ .rec = r } }});
}

test "a new commit clears redo and history is per document" {
    var f = try common.Fixture.open(common.SEED_DOC, "a.shcomp");
    defer f.deinit();
    const ar = f.ar();
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    const ob = try f.p.open(gpa, "", "b.shcomp", common.SEED_DOC, null, &diags);
    gpa.free(ob.diags);
    const a = f.h;
    const b = ob.handle;
    try std.testing.expect(try common.runOn(&f.p, ar, a, try insWire(ar, "aaaaaa")) == .committed);
    try std.testing.expect(try common.runOn(&f.p, ar, b, try insWire(ar, "bbbbbb")) == .committed);
    try std.testing.expect(try common.runOn(&f.p, ar, a, .undo) == .undone);
    try std.testing.expectEqual([2]usize{ 0, 1 }, f.p.historyLen(a));
    try std.testing.expectEqual([2]usize{ 1, 0 }, f.p.historyLen(b));
    try std.testing.expect(try common.runOn(&f.p, ar, a, try insWire(ar, "cccccc")) == .committed);
    try std.testing.expectEqual([2]usize{ 1, 0 }, f.p.historyLen(a));
    try std.testing.expect(try common.runOn(&f.p, ar, a, .redo) == .nothing);
}

const Toggle = struct {
    x2: u32 = 10,
    fn edit(t: *Toggle, f: *common.Fixture) !void {
        t.x2 = if (t.x2 == 10) 20 else 10;
        const v = try std.fmt.allocPrint(f.ar(), "{d}", .{t.x2});
        const op: Op = .{ .set_field = .{
            .target = .{ .kind = .wire, .key = "0d2k1m" },
            .index = 3,
            .value = v,
        } };
        try std.testing.expect(try f.run(try common.tx(f.ar(), &.{op})) == .committed);
    }
};

fn saveNow(f: *common.Fixture) !void {
    const bytes = (try f.p.save(gpa, f.h)).?;
    defer gpa.free(bytes);
    try f.p.saved(gpa, f.h, bytes);
}

test "the undo cap drops the oldest entry and keeps the saved depth" {
    if (builtin.mode == .debug) return error.SkipZigTest; // 2 x 65,536 commits; the ReleaseSafe run has it
    const SAVED = 10;
    const MAX = doc.open.UNDO_MAX;
    var f = try common.Fixture.open("schemify 1 shbench\n\nwire 0d2k1m 0 0 10 0\n", "b.shbench");
    defer f.deinit();
    var t: Toggle = .{};
    for (0..SAVED) |_| try t.edit(&f);
    try saveNow(&f);
    for (0..MAX - SAVED + 1) |_| {
        try t.edit(&f);
        _ = f.arena.reset(.retain_capacity);
    }
    try std.testing.expectEqual([2]usize{ MAX, 0 }, f.p.historyLen(f.h));
    for (0..MAX - SAVED + 1) |_| {
        try std.testing.expect(f.p.isDirty(f.h));
        try std.testing.expect(try f.run(.undo) == .undone);
    }
    try std.testing.expect(!f.p.isDirty(f.h));
    try std.testing.expect(try f.run(.undo) == .undone);
    try std.testing.expect(f.p.isDirty(f.h));
}

test "the undo budget drops the oldest entries and never the newest" {
    var f = try common.Fixture.open("schemify 1 shbench\n\nwire 0d2k1m 0 0 10 0\n", "b.shbench");
    defer f.deinit();
    var t: Toggle = .{};
    for (0..40) |_| try t.edit(&f);
    try std.testing.expectEqual([2]usize{ 40, 0 }, f.p.historyLen(f.h));
    try saveNow(&f);
    try std.testing.expect(f.p.setUndoBudget(gpa, f.h, std.math.maxInt(usize) / 2));
    try std.testing.expectEqual([2]usize{ 40, 0 }, f.p.historyLen(f.h));
    try std.testing.expect(f.p.setUndoBudget(gpa, f.h, 1));
    try std.testing.expectEqual([2]usize{ 1, 0 }, f.p.historyLen(f.h));
    for (0..5) |_| {
        try t.edit(&f);
        try std.testing.expectEqual([2]usize{ 1, 0 }, f.p.historyLen(f.h));
    }
    try std.testing.expect(try f.run(.undo) == .undone);
    try std.testing.expect(try f.run(.undo) == .nothing);
    try std.testing.expect(try f.run(.redo) == .redone);
    try std.testing.expect(f.p.setUndoBudget(gpa, f.h, 10 * 400));
    for (0..40) |_| try t.edit(&f);
    const depth = f.p.historyLen(f.h)[0];
    try std.testing.expect(depth >= 2 and depth < 40);
    _ = try f.p.close(gpa, f.h);
    try std.testing.expect(!f.p.setUndoBudget(gpa, f.h, 1));
}

test "replaced shape coordinates count as garbage" {
    const text = common.SEED_DOC ++ "shape 0abcde line 0 0 10 10\n";
    var f = try common.Fixture.open(text, "a.shcomp");
    defer f.deinit();
    try std.testing.expectEqual(0, f.d().pool.dead);
    for (1..21) |k| {
        const v = try std.fmt.allocPrint(f.ar(), "{d}", .{10 + k});
        const op: Op = .{ .set_field = .{
            .target = .{ .kind = .shape, .key = "0abcde" },
            .index = 4,
            .value = v,
        } };
        try std.testing.expect(try f.run(try common.tx(f.ar(), &.{op})) == .committed);
        try std.testing.expectEqual(4 * k, f.d().pool.dead);
    }
    const del: Op = .{ .delete = .{ .kind = .shape, .key = "0abcde" } };
    try std.testing.expect(try f.run(try common.tx(f.ar(), &.{del})) == .committed);
    try std.testing.expectEqual(4 * 21, f.d().pool.dead);
    try std.testing.expectEqual(0, f.d().shapes.len);
}
