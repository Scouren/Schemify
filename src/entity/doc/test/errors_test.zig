//! Error codes: every code from its trigger (a rejected transaction changes nothing); every failing
//! op listed with its index; refusals for stale handles, stages and states; op text error indices.

const std = @import("std");
const format = @import("../../format/format.zig");
const doc = @import("../doc.zig");
const common = @import("common.zig");
const gpa = common.gpa;
const Op = doc.Op;
const Code = doc.Code;
const OpError = doc.OpError;
const RecordBuf = doc.RecordBuf;
const Outcome = doc.requests.Outcome;

const CELL =
    \\schemify 1 shcomp
    \\  default sch
    \\
    \\pin A in 0 0
    \\pin B out 10 0
    \\
    \\param W 1
    \\
    \\impl sch schematic
    \\impl beh spice
    \\
    \\line 0 0 1 1
    \\
    \\rect 0 0 2 2
    \\
    \\inst 0gsrp0 ./x
    \\  at 0 0 R0
    \\  name X1
    \\
    \\wire 0d2k1m 0 0 10 0
    \\
    \\waive 1aaaaa 0gsrp0 W
    \\  reason ok
    \\
    \\var g 1
    \\
    \\body beh
    \\  | .subckt x
    \\
;

fn rejected(f: *common.Fixture, ops: []const Op) ![]OpError {
    const before = try f.canon();
    const out = try f.run(try common.tx(f.ar(), ops));
    try std.testing.expectEqualStrings(before, try f.canon());
    return out.rejected;
}

fn first(f: *common.Fixture, ops: []const Op) !Code {
    return (try rejected(f, ops))[0].code;
}

fn t(kind: format.RecordKind, key: []const u8) doc.Target {
    return .{ .kind = kind, .key = key };
}

fn wire(ar: std.mem.Allocator, id: []const u8, c: [4][]const u8) !RecordBuf {
    return common.rec(ar, .wire, &.{ id, c[0], c[1], c[2], c[3] });
}

fn ins(r: RecordBuf) Op {
    return .{ .insert = .{ .rec = r } };
}

fn sf(target: doc.Target, index: u32, value: []const u8) Op {
    return .{ .set_field = .{ .target = target, .index = index, .value = value } };
}

test "every code from its trigger" {
    var f = try common.Fixture.open(CELL, "x.shcomp");
    defer f.deinit();
    const ar = f.ar();
    const expectEqual = std.testing.expectEqual;
    try expectEqual(Code.E022, try first(&f, &.{sf(t(.wire, "0d2k1m"), 1, "0.0005")}));
    try expectEqual(
        Code.E024,
        try first(&f, &.{ins(try common.rec(ar, .pin, &.{ "A", "in", "5", "5" }))}),
    );
    try expectEqual(Code.E024, try first(&f, &.{sf(t(.pin, "B"), 0, "A")}));
    var twice = try common.rec(ar, .inst, &.{ "2bbbbb", "./x" });
    twice = try twice.attr(ar, "at", &.{ "1", "1", "R0" });
    twice = try twice.attr(ar, "name", &.{"X2"});
    twice = try twice.attr(ar, "W", &.{"1"});
    twice = try twice.attr(ar, "W", &.{"2"});
    try expectEqual(Code.E024, try first(&f, &.{ins(twice)}));
    const del_sch: Op = .{ .delete = t(.impl, "sch") };
    var saw = false;
    for (try rejected(&f, &.{del_sch})) |e| saw = saw or e.code == .E025;
    try std.testing.expect(saw);
    try expectEqual(
        Code.E025,
        try first(&f, &.{ins(try common.rec(ar, .impl, &.{ "sch2", "schematic" }))}),
    );
    try std.testing.expect(try f.run(try common.tx(
        ar,
        &.{ del_sch, ins(try common.rec(ar, .impl, &.{ "sch", "schematic" })) },
    )) == .committed);
    try expectEqual(
        Code.E026,
        try first(&f, &.{ins(try wire(ar, "3ccccc", .{ "5", "5", "5", "5" }))}),
    );
    try std.testing.expect(try f.run(try common.tx(
        ar,
        &.{ sf(t(.wire, "0d2k1m"), 3, "0"), sf(t(.wire, "0d2k1m"), 4, "7") },
    )) == .committed);
    try expectEqual(Code.E027, try first(&f, &.{ins(try common.rec(ar, .corner, &.{"tt"}))}));
    try expectEqual(
        Code.E028,
        try first(
            &f,
            &.{.{ .set_attr = .{ .target = t(.inst, "0gsrp0"), .key = "2W", .values = &.{} } }},
        ),
    );
    try expectEqual(
        Code.E028,
        try first(
            &f,
            &.{ins(try (try wire(ar, "4ddddd", .{ "0", "0", "1", "0" })).comment(ar, "trailing "))},
        ),
    );
    try expectEqual(
        Code.E029,
        try first(&f, &.{.{ .remove_attr = .{ .target = t(.inst, "0gsrp0"), .key = "at" } }}),
    );
    try expectEqual(Code.E029, try first(&f, &.{sf(t(.pin, "A"), 1, "sideways")}));
    try expectEqual(
        Code.E029,
        try first(&f, &.{.{ .remove_attr = .{ .target = t(.waive, "1aaaaa"), .key = "reason" } }}),
    );
    try expectEqual(Code.E040, try first(&f, &.{.{ .delete = t(.wire, "zzzzzz") }}));
    try expectEqual(Code.E040, try first(&f, &.{.{ .delete = t(.line, "7") }}));
    try expectEqual(Code.E040, try first(&f, &.{.{ .delete = t(.line, "1") }}));
    try expectEqual(
        Code.E040,
        try first(&f, &.{.{ .remove_attr = .{ .target = t(.inst, "0gsrp0"), .key = "L" } }}),
    );
    try expectEqual(
        Code.E041,
        try first(&f, &.{ins(try wire(ar, "0gsrp0", .{ "0", "0", "1", "0" }))}),
    );
    try expectEqual(Code.E042, try first(&f, &.{.{ .delete = t(.inst, "0gsrp0") }}));
    var orphan = try common.rec(ar, .waive, &.{ "5eeeee", "zzzzzz", "W" });
    orphan = try orphan.attr(ar, "reason", &.{"x"});
    try expectEqual(Code.E042, try first(&f, &.{ins(orphan)}));
    try expectEqual(Code.E042, try first(&f, &.{.{ .delete = t(.impl, "beh") }}));
    const rename = sf(t(.impl, "beh"), 0, "beh2");
    try expectEqual(Code.E042, try first(&f, &.{rename}));
    const fix_default: Op = .{ .set_attr = .{
        .target = .header,
        .key = "default",
        .values = try doc.record.dupeTexts(ar, &.{"sch"}),
    } };
    try std.testing.expect(try f.run(try common.tx(
        ar,
        &.{ rename, sf(t(.body, "beh"), 0, "beh2"), fix_default },
    )) == .committed);
    try expectEqual(Code.E043, try first(&f, &.{sf(t(.wire, "0d2k1m"), 0, "9fffff")}));
    try expectEqual(
        Code.E043,
        try first(&f, &.{.{ .reorder = .{ .target = t(.wire, "0d2k1m"), .to = 0 } }}),
    );
    try expectEqual(
        Code.E043,
        try first(
            &f,
            &.{.{ .insert = .{ .rec = try wire(ar, "6ggggg", .{ "0", "0", "1", "0" }), .at = 0 } }},
        ),
    );
    try expectEqual(Code.E043, try first(&f, &.{.{ .delete = .header }}));
    try expectEqual(Code.E043, try first(&f, &.{ins(RecordBuf.init(.header))}));
    try expectEqual(
        Code.E043,
        try first(&f, &.{.{ .reorder = .{ .target = t(.pin, "A"), .to = 2 } }}),
    );
    try expectEqual(
        Code.E043,
        try first(
            &f,
            &.{.{ .put = .{
                .target = t(.wire, "0d2k1m"),
                .rec = try wire(ar, "7hhhhh", .{ "0", "0", "1", "0" }),
            } }},
        ),
    );
    try expectEqual(Code.E043, try first(&f, &.{sf(t(.@"var", "g"), 2, "x")}));
}

test "errors list every failing op with its index" {
    var f = try common.Fixture.open(CELL, "x.shcomp");
    defer f.deinit();
    const ar = f.ar();
    const e = try rejected(&f, &.{
        .{ .delete = t(.wire, "zzzzzz") },
        ins(try wire(ar, "8jjjjj", .{ "0", "0", "1", "0" })),
        .{ .reorder = .{ .target = t(.wire, "0d2k1m"), .to = 0 } },
        ins(try wire(ar, "8jjjjj", .{ "0", "0", "2", "0" })),
    });
    try std.testing.expectEqualSlices(
        OpError,
        &.{ .{ .op = 0, .code = .E040 }, .{ .op = 2, .code = .E043 }, .{ .op = 3, .code = .E041 } },
        e,
    );
}

test "refusals for stale handles stages and states" {
    var f = try common.Fixture.open(CELL, "x.shcomp");
    defer f.deinit();
    const ar = f.ar();
    try std.testing.expectEqual(Outcome{ .refused = .E040 }, try f.run(.{ .accept = 9 }));
    try std.testing.expectEqual(Outcome{ .refused = .E040 }, try f.run(.{ .reject = 9 }));
    try std.testing.expectEqual(Outcome.nothing, try f.run(.undo));
    const h = f.h;
    _ = try f.p.close(gpa, h);
    try std.testing.expectEqual(Outcome{ .refused = .E040 }, try f.run(.undo));
    try std.testing.expectError(error.E040, f.p.save(gpa, h));
    try std.testing.expectEqual(null, f.p.doc(h));
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    const o2 = try f.p.open(gpa, "", "x.shcomp", CELL, null, &diags);
    gpa.free(o2.diags);
    const h2 = o2.handle;
    try std.testing.expectEqual(h.index, h2.index);
    try std.testing.expect(h.generation != h2.generation);
    for (0..257) |i| {
        const v = try std.fmt.allocPrint(ar, "{d}", .{i});
        const op: Op = .{ .set_attr = .{
            .target = .header,
            .key = "doc",
            .values = try doc.record.dupeTexts(ar, &.{v}),
        } };
        const e: doc.requests.Edit = .{ .tx = .{
            .label = v,
            .mode = .stage,
            .ops = try doc.ops.cloneOps(ar, &.{op}),
        } };
        const out = try common.runOn(&f.p, ar, h2, e);
        if (i < 256) try std.testing.expect(out == .staged) else try std.testing.expectEqual(
            Outcome{ .refused = .E043 },
            out,
        );
    }
    const c2 = try f.p.doc(h2).?.canonical(gpa);
    defer gpa.free(c2);
    try std.testing.expectEqualStrings(CELL, c2);
    const c = try f.p.create(gpa, "", "new.shprim", .shprim);
    try std.testing.expect(!f.p.isDirty(c)); // nobody touched it
    try std.testing.expectError(error.E025, f.p.save(gpa, c));
    const sch = try f.p.create(gpa, "", "new.shcomp", .shcomp);
    const text = try f.p.doc(sch).?.canonical(gpa);
    defer gpa.free(text);
    _ = try format.parse(ar, text, &diags);
    const saved = (try f.p.save(gpa, sch)).?;
    gpa.free(saved);
    try std.testing.expectError(error.E027, f.p.create(gpa, "", "x.project", .project));
}

test "op text errors carry op indices" {
    var a = std.heap.ArenaAllocator.init(gpa);
    defer a.deinit();
    const e = (try doc.optext.opsFromText(
        a.allocator(),
        "delete wire 0d2k1m\nfrob x y\n",
        .shcomp,
    )).err;
    try std.testing.expectEqualSlices(OpError, &.{.{ .op = 1, .code = .E027 }}, e);
    const l = (try doc.optext.opsFromText(a.allocator(), "delete wire \"0d2k1m\n", .shcomp)).err;
    try std.testing.expectEqual(Code.E028, l[0].code);
}
