//! The visual diff: diff(a, a) is empty; the ops of diff(a, b) applied to a give b; `since` equals
//! `of` on a stage; add/remove/modify/move classification; accept/reject one object of a stage; the
//! changeset.

const std = @import("std");
const format = @import("../../format/format.zig");
const doc = @import("../doc.zig");
const common = @import("common.zig");
const gpa = common.gpa;
const DocDiff = doc.docdiff.DocDiff;
const Op = doc.Op;
const Allocator = std.mem.Allocator;

fn diffEql(a: *const DocDiff, b: *const DocDiff) bool {
    if (a.len() != b.len()) return false;
    for (0..a.len()) |i| {
        if (a.change[i] != b.change[i] or a.kind[i] != b.kind[i]) return false;
        if (!std.mem.eql(u8, a.key[i], b.key[i])) return false;
        if (!std.mem.eql(u32, &a.row[i], &b.row[i])) return false;
        if (!std.mem.eql(
            i32,
            &a.from[i],
            &b.from[i],
        ) or !std.mem.eql(i32, &a.to[i], &b.to[i])) return false;
        if ((a.old[i] == null) != (b.old[i] == null)) return false;
        if ((a.new[i] == null) != (b.new[i] == null)) return false;
        if (a.old[i]) |*o| if (!o.eql(&b.old[i].?)) return false;
        if (a.new[i]) |*o| if (!o.eql(&b.new[i].?)) return false;
        const pa = a.props(i);
        const pb = b.props(i);
        if (pa.len != pb.len) return false;
        for (pa, pb) |x, y| {
            if (!std.mem.eql(
                u8,
                x.name,
                y.name,
            ) or !std.mem.eql(u8, x.old, y.old) or !std.mem.eql(u8, x.new, y.new)) return false;
        }
    }
    return true;
}

fn edited(text: []const u8, edits: []const []const u8) !common.Fixture {
    var f = try common.Fixture.open(text, "cell.shcomp");
    errdefer f.deinit();
    for (edits) |e| {
        const ops = (try doc.optext.opsFromText(f.ar(), e, .shcomp)).ok;
        try std.testing.expect(try f.run(try common.tx(f.ar(), ops)) == .committed);
    }
    return f;
}

fn applyAll(old: []const u8, d: *const DocDiff) ![]u8 {
    var f = try common.Fixture.open(old, "cell.shcomp");
    defer f.deinit();
    const pick = try f.ar().alloc(bool, d.len());
    @memset(pick, true);
    const ops = try d.ops(f.ar(), pick);
    if (ops.len > 0) try std.testing.expect(try f.run(try common.tx(f.ar(), ops)) == .committed);
    return f.d().canonical(gpa);
}

fn fromText(text: []const u8) !doc.Document {
    var why: std.ArrayList(u8) = .empty;
    defer why.deinit(gpa);
    return doc.Document.fromText(gpa, text, 1 << 40, &why);
}

test "a document has no diff with itself" {
    for ([_][2][]const u8{
        .{ "ota5t.shcomp", "cell.shcomp" },
        .{ "nfet_01v8.shprim", "p.shprim" },
        .{ "ota_ac.shbench", "b.shbench" },
    }) |c| {
        const text = try common.fixture(c[0]);
        defer gpa.free(text);
        var f = try common.Fixture.open(text, c[1]);
        defer f.deinit();
        var d = try DocDiff.of(gpa, f.d(), f.d());
        defer d.deinit(gpa);
        try std.testing.expectEqual(0, d.len());
        var re = try fromText(try f.canon());
        defer re.deinit(gpa);
        var d2 = try DocDiff.of(gpa, &re, f.d());
        defer d2.deinit(gpa);
        try std.testing.expectEqual(0, d2.len());
    }
}

test "applying the diff gives the new version" {
    for (0..60) |seed| {
        var m: common.Mix = .{ .s = seed };
        var f = try common.Fixture.open(common.SEED_DOC, "cell.shcomp");
        defer f.deinit();
        const ar = f.ar();
        for (0..40) |_| _ = try f.run(try common.tx(ar, &.{try common.genOp(ar, &m, f.d())}));
        const old = try f.canon();
        for (0..30) |_| {
            const op = try common.genOp(ar, &m, f.d());
            if (op == .reorder) continue;
            const k = if (op == .insert) op.insert.rec.kind else .header;
            if (op == .insert and op.insert.at != null and (k == .line or k == .rect)) continue;
            _ = try f.run(try common.tx(ar, &.{op}));
        }
        const new = try f.canon();
        var q = try common.Fixture.open(old, "cell.shcomp");
        defer q.deinit();
        var d = try DocDiff.of(gpa, q.d(), f.d());
        defer d.deinit(gpa);
        try std.testing.expectEqual(std.mem.eql(u8, old, new), d.len() == 0);
        const got = try applyAll(old, &d);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(new, got);
        var od = try fromText(old);
        defer od.deinit(gpa);
        var t = try DocDiff.of(gpa, &od, f.d());
        defer t.deinit(gpa);
        try std.testing.expect(diffEql(&t, &d));
    }
}

test "a stage diff from its writes equals the full diff" {
    var checked: u32 = 0;
    for (0..40) |seed| {
        var m: common.Mix = .{ .s = seed };
        var f = try common.Fixture.open(common.SEED_DOC, "cell.shcomp");
        defer f.deinit();
        const ar = f.ar();
        for (0..40) |_| _ = try f.run(try common.tx(ar, &.{try common.genOp(ar, &m, f.d())}));
        for (0..10) |_| {
            const ops = try ar.alloc(Op, 3);
            for (ops) |*o| o.* = try common.genOp(ar, &m, f.d());
            const out = try f.run(.{ .tx = .{ .label = "s", .mode = .stage, .ops = ops } });
            if (out != .staged) continue;
            var pd = (try f.p.previewDiff(gpa, ar, f.h, out.staged)).ok;
            defer pd.doc.deinit(gpa);
            defer pd.diff.deinit(gpa);
            var full = try DocDiff.of(gpa, f.d(), &pd.doc);
            defer full.deinit(gpa);
            try std.testing.expect(diffEql(&pd.diff, &full));
            _ = try f.run(.{ .reject = out.staged });
            checked += 1;
        }
    }
    try std.testing.expect(checked > 100);
}

const THREE =
    \\schemify 1 shcomp
    \\
    \\impl sch schematic
    \\
    \\inst r00001 core:res
    \\  at 0 0 R0
    \\  name R1
    \\  W 1u
    \\inst r00002 core:res
    \\  at 40 0 R0
    \\  name R2
    \\  W 1u
    \\inst r00003 core:res
    \\  at 80 0 R0
    \\  name R3
    \\  W 1u
    \\
;

test "adds removes modifies and moves are classified" {
    var f0 = try common.Fixture.open(THREE, "cell.shcomp");
    defer f0.deinit();
    var f1 = try edited(
        THREE,
        &.{
            "delete inst r00001",
            "set_attr inst r00002 W 9u",
            "set_attr inst r00003 at 1000 2000 R0",
            "insert wire n3wwww 0 0 10 0",
        },
    );
    defer f1.deinit();
    var d = try DocDiff.of(gpa, f0.d(), f1.d());
    defer d.deinit(gpa);
    try std.testing.expectEqual(4, d.len());
    try std.testing.expect(d.change[d.find(.inst, "r00001").?] == .removed);
    const m = d.find(.inst, "r00002").?;
    try std.testing.expect(d.change[m] == .modified);
    var w: ?doc.docdiff.Prop = null;
    for (d.props(m)) |p| if (std.mem.eql(u8, p.name, "W")) {
        w = p;
    };
    try std.testing.expectEqualStrings("9u", w.?.new);
    try std.testing.expect(!std.mem.eql(u8, w.?.old, "9u"));
    const mv = d.find(.inst, "r00003").?;
    try std.testing.expect(d.change[mv] == .moved);
    try std.testing.expectEqual([2]i32{ 1_000_000, 2_000_000 }, d.to[mv]);
    try std.testing.expect(!std.mem.eql(i32, &d.from[mv], &d.to[mv]));
    const add = d.find(.wire, "n3wwww").?;
    try std.testing.expect(d.change[add] == .added);
    try std.testing.expectEqual([2]i32{ 5_000, 0 }, d.to[add]);
    try std.testing.expectEqual(0, d.props(add).len);
    try std.testing.expect(d.old[add] == null);
    var f2 = try edited(common.SEED_DOC, &.{"insert label n4kkkk 0 0 R0 a"});
    defer f2.deinit();
    var f3 = try edited(try f2.canon(), &.{"set_field label n4kkkk 4 b"});
    defer f3.deinit();
    var d2 = try DocDiff.of(gpa, f2.d(), f3.d());
    defer d2.deinit(gpa);
    try std.testing.expectEqualSlices(doc.docdiff.ObjChange, &.{.modified}, d2.change);
    try std.testing.expectEqualStrings("value", d2.props(0)[0].name);
    var f4 = try edited(common.SEED_DOC, &.{"insert wire n6aaaa 0 0 10 0"});
    defer f4.deinit();
    const wire = try f4.canon();
    var f5 = try edited(wire, &.{"set_field wire n6aaaa 3 20"});
    defer f5.deinit();
    var d3 = try DocDiff.of(gpa, f4.d(), f5.d());
    defer d3.deinit(gpa);
    try std.testing.expectEqualSlices(doc.docdiff.ObjChange, &.{.modified}, d3.change);
    var f6 = try edited(wire, &.{ "set_field wire n6aaaa 1 5", "set_field wire n6aaaa 3 15" });
    defer f6.deinit();
    var d4 = try DocDiff.of(gpa, f4.d(), f6.d());
    defer d4.deinit(gpa);
    try std.testing.expectEqualSlices(doc.docdiff.ObjChange, &.{.moved}, d4.change);
    try std.testing.expectEqual([2]i32{ 5_000, 0 }, d4.from[0]);
    try std.testing.expectEqual([2]i32{ 10_000, 0 }, d4.to[0]);
}

test "accept and reject one object of a stage" {
    var f = try common.Fixture.open(common.SEED_DOC, "cell.shcomp");
    defer f.deinit();
    const ar = f.ar();
    const ops = (try doc.optext.opsFromText(
        ar,
        "insert wire n5aaaa 0 0 10 0\ninsert wire n5bbbb 0 10 10 10\n",
        .shcomp,
    )).ok;
    const id = (try f.run(.{ .tx = .{ .label = "two", .mode = .stage, .ops = ops } })).staged;
    const P = struct {
        fn pick(a: Allocator, k: []const u8) ![]doc.Target {
            return a.dupe(doc.Target, &.{.{ .kind = .wire, .key = k }});
        }
    };
    try std.testing.expectEqual(
        doc.requests.Outcome{ .refused = .E040 },
        try f.run(.{ .accept_part = .{ .id = id, .picked = try P.pick(ar, "zzzzzz") } }),
    );
    try std.testing.expect(try f.run(.{ .accept_part = .{
        .id = id,
        .picked = try P.pick(ar, "n5aaaa"),
    } }) == .committed);
    try std.testing.expect(std.mem.indexOf(u8, try f.canon(), "wire n5aaaa") != null);
    try std.testing.expect(std.mem.indexOf(u8, try f.canon(), "n5bbbb") == null);
    try std.testing.expectEqual(1, f.p.stages(f.h).len);
    try std.testing.expectEqual(id, f.p.stages(f.h)[0].id);
    try std.testing.expectEqual(1, f.p.stages(f.h)[0].ops.len);
    try std.testing.expect(try f.run(.{ .reject_part = .{
        .id = id,
        .picked = try P.pick(ar, "n5bbbb"),
    } }) == .dropped);
    try std.testing.expectEqual(0, f.p.stages(f.h).len);
    try std.testing.expect(std.mem.indexOf(u8, try f.canon(), "n5bbbb") == null);
}

test "the changeset lists every staged document" {
    var f = try common.Fixture.open(common.SEED_DOC, "a.shcomp");
    defer f.deinit();
    const ar = f.ar();
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    const ob = try f.p.open(gpa, "", "b.shcomp", common.SEED_DOC, null, &diags);
    gpa.free(ob.diags);
    const oc = try f.p.open(gpa, "", "c.shcomp", common.SEED_DOC, null, &diags);
    gpa.free(oc.diags);
    const a = f.h;
    const b = ob.handle;
    for (
        [_]doc.open.DocHandle{ a, b },
        [_][]const u8{ "insert wire n7aaaa 0 0 10 0", "insert wire n7bbbb 0 0 0 10" },
    ) |h, t| {
        const ops = (try doc.optext.opsFromText(ar, t, .shcomp)).ok;
        try std.testing.expect(try common.runOn(
            &f.p,
            ar,
            h,
            .{ .tx = .{ .label = "s", .mode = .stage, .ops = ops } },
        ) == .staged);
    }
    var c = try f.p.changeset(gpa, ar);
    defer c.deinit(gpa);
    try std.testing.expectEqual(2, c.doc.items.len);
    try std.testing.expect(c.doc.items[0].eql(a));
    try std.testing.expect(c.doc.items[1].eql(b));
    for (c.diff.items) |d| {
        try std.testing.expectEqual(1, d.len());
        try std.testing.expect(d.change[0] == .added);
    }
    try std.testing.expectEqualStrings("n7bbbb", c.diff.items[1].key[0]);
}
