//! Load-time semantics: deterministic `W001` re-ids, newer versions read-only, `inherit` keyed by
//! pin, `E024`/`E042` load findings, `at`/`name` written first, schematic shapes, the record read
//! API.

const std = @import("std");
const format = @import("../../format/format.zig");
const doc = @import("../doc.zig");
const common = @import("common.zig");
const gpa = common.gpa;
const Project = doc.project.Project;
const Code = doc.Code;

fn openIn(p: *Project, name: []const u8, text: []const u8) !doc.open.Opened {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    return p.open(gpa, "", name, text, null, &diags);
}

fn newProject() !Project {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    return Project.init(gpa, null, null, 1, &diags);
}

fn count(diags: []const doc.Diag, c: Code) usize {
    var n: usize = 0;
    for (diags) |d| n += @intFromBool(d.code == c);
    return n;
}

test "duplicate ids are reassigned deterministically" {
    const text =
        \\schemify 1 shbench
        \\
        \\inst 0gsrp0 ./a
        \\  at 0 0 R0
        \\  name X1
        \\inst 0gsrp0 ./a
        \\  at 10 0 R0
        \\  name X2
        \\
        \\wire 0gsrp0 0 0 10 0
        \\
        \\waive 1aaaaa 0gsrp0 W
        \\  reason ok
        \\
    ;
    var p = try newProject();
    defer p.deinit(gpa);
    const opened = try openIn(&p, "b.shbench", text);
    defer gpa.free(opened.diags);
    try std.testing.expectEqual(2, count(opened.diags, .W001));
    try std.testing.expectEqual(0, count(opened.diags, .E042));
    const h = opened.handle;
    try std.testing.expect(p.isDirty(h));
    const first = try p.doc(h).?.canonical(gpa);
    defer gpa.free(first);
    var f = try common.Fixture.open(text, "b.shbench");
    defer f.deinit();
    try std.testing.expectEqualStrings(first, try f.canon());
    const d = p.doc(h).?;
    var ids: [3]doc.ObjId = undefined;
    for (d.instances.items(.id), 0..) |id, i| ids[i] = id;
    ids[2] = d.wires.items(.id)[0];
    try std.testing.expect(ids[0] != ids[1] and ids[1] != ids[2] and ids[0] != ids[2]);
    var buf: [13]u8 = undefined;
    for (d.instances.items(.name), d.instances.items(.id)) |n, id| {
        if (std.mem.eql(u8, d.strings.get(n), "X1")) try std.testing.expectEqualStrings(
            "0gsrp0",
            id.str(&d.strings, &buf),
        );
    }
    const bytes = (try p.save(gpa, h)).?;
    defer gpa.free(bytes);
    try p.saved(gpa, h, bytes);
    try std.testing.expect(!p.isDirty(h));
}

test "newer versions open read only" {
    const text = "schemify 2 shbench\n\nfrobnicate 0abc 1 2\n  extra x\n\nwire 0d2k1m 0 0 10 0\n";
    var f = try common.Fixture.open(text, "new.shbench");
    defer f.deinit();
    try std.testing.expect(f.d().readOnly());
    try std.testing.expectEqual(1, f.d().wires.len);
    const del = [_]doc.Op{.{ .delete = .{ .kind = .wire, .key = "0d2k1m" } }};
    try std.testing.expectEqual(
        doc.requests.Outcome{ .refused = .E044 },
        try f.run(try common.tx(f.ar(), &del)),
    );
    try std.testing.expectEqual(doc.requests.Outcome{ .refused = .E044 }, try f.run(.undo));
    try std.testing.expectError(error.E044, f.p.save(gpa, f.h));
}

test "inherit is keyed by pin on load" {
    const ok =
        \\schemify 1 shbench
        \\
        \\inst 0gsrp0 ./a
        \\  at 0 0 R0
        \\  name X1
        \\  inherit VPWR vdd
        \\  inherit VGND 0
        \\
    ;
    var p = try newProject();
    defer p.deinit(gpa);
    const a = try openIn(&p, "ok.shbench", ok);
    defer gpa.free(a.diags);
    try std.testing.expectEqual(0, a.diags.len);
    const twice =
        \\schemify 1 shbench
        \\
        \\inst 0gsrp0 ./a
        \\  at 0 0 R0
        \\  name X1
        \\  inherit VPWR vdd
        \\  inherit VPWR vss
        \\
    ;
    const b = try openIn(&p, "twice.shbench", twice);
    defer gpa.free(b.diags);
    try std.testing.expectEqual(1, b.diags.len);
    try std.testing.expectEqual(Code.E024, b.diags[0].code);
}

test "load reports what the format cannot see" {
    const text =
        \\schemify 1 shbench
        \\
        \\inst 0gsrp0 ./a
        \\  at 0 0 R0
        \\  name X1
        \\  W 1
        \\  W 2
        \\
        \\waive 1aaaaa zzzzzz W
        \\  reason ok
        \\
    ;
    var p = try newProject();
    defer p.deinit(gpa);
    const o = try openIn(&p, "b.shbench", text);
    defer gpa.free(o.diags);
    try std.testing.expect(count(o.diags, .E024) > 0);
    try std.testing.expect(count(o.diags, .E042) > 0);
    const c = try p.doc(o.handle).?.canonical(gpa);
    defer gpa.free(c);
    try std.testing.expectEqualStrings(text, c);
}

test "instance at and name are written first" {
    var f = try common.Fixture.open(
        "schemify 1 shbench\n\ninst 0gsrp0 ./a\n  name X1\n  W 1\n  at 0 0 R0\n",
        "b.shbench",
    );
    defer f.deinit();
    try std.testing.expectEqualStrings(
        "schemify 1 shbench\n\ninst 0gsrp0 ./a\n  at 0 0 R0\n  name X1\n  W 1\n",
        try f.canon(),
    );
}

test "schematic shapes load edit and undo" {
    const text =
        \\schemify 1 shbench
        \\
        \\shape 0abc arc 0 0 5 0 90
        \\  layer 7
        \\shape 0abd poly 0 0 10 0 10 10
        \\  closed true
        \\
    ;
    var f = try common.Fixture.open(text, "b.shbench");
    defer f.deinit();
    const ar = f.ar();
    try std.testing.expectEqualStrings(text, try f.canon());
    try std.testing.expectEqualSlices(
        format.RecordKind,
        &.{ .arc, .poly },
        f.d().shapes.items(.form),
    );
    const loc = f.d().findId(doc.ObjId.find("0abc", &f.d().strings).?).?;
    var want = try common.rec(ar, .shape, &.{ "0abc", "arc", "0", "0", "5", "0", "90" });
    want = try want.attr(ar, "layer", &.{"7"});
    try std.testing.expect((try f.d().record(ar, loc)).eql(&want));
    const line = try common.rec(ar, .shape, &.{ "0abe", "line", "0", "0", "20", "0" });
    try std.testing.expect(try f.run(try common.tx(
        ar,
        &.{.{ .insert = .{ .rec = line } }},
    )) == .committed);
    try std.testing.expect(std.mem.indexOf(
        u8,
        try f.canon(),
        "shape 0abe line 0 0 20 0\n",
    ) != null);
    const short = try common.rec(ar, .shape, &.{ "0abf", "line", "0", "0" });
    try std.testing.expect(try f.run(try common.tx(
        ar,
        &.{.{ .insert = .{ .rec = short } }},
    )) == .rejected);
    try std.testing.expect(try f.run(try common.tx(
        ar,
        &.{.{ .delete = .{ .kind = .shape, .key = "0abd" } }},
    )) == .committed);
    try std.testing.expect(std.mem.indexOf(u8, try f.canon(), "0abd") == null);
    _ = try f.run(.undo);
    _ = try f.run(.undo);
    try std.testing.expectEqualStrings(text, try f.canon());
}

test "record read api matches the file" {
    const ota = try common.fixture("ota5t.shcomp");
    defer gpa.free(ota);
    var f = try common.Fixture.open(ota, "ota5t.shcomp");
    defer f.deinit();
    const ar = f.ar();
    const loc = f.d().findId(doc.ObjId.find("9vdm2q", &f.d().strings).?).?;
    var want = try common.rec(ar, .inst, &.{ "9vdm2q", "sky130:nfet_01v8" });
    want = try want.attr(ar, "at", &.{ "30", "-160", "R0" });
    want = try want.attr(ar, "name", &.{"M5"});
    want = try want.attr(ar, "W", &.{"4"});
    want = try want.attr(ar, "L", &.{"1"});
    try std.testing.expect((try f.d().record(ar, loc)).eql(&want));
}

fn fuzzOne(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [1 << 14]u8 = undefined;
    const names = [_][]const u8{ "f.shcomp", "f.shbench", "f.shprim" };
    const name = names[smith.index(names.len)];
    const text = buf[0..smith.slice(&buf)];
    var p = try newProject();
    defer p.deinit(gpa);
    const opened = openIn(&p, name, text) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => return, // refused with its code: the expected outcome for most bytes
    };
    defer gpa.free(opened.diags);
    // What loads writes a canonical text that loads again to the same text.
    const first = try p.doc(opened.handle).?.canonical(gpa);
    defer gpa.free(first);
    var q = try newProject();
    defer q.deinit(gpa);
    const again = try openIn(&q, name, first);
    defer gpa.free(again.diags);
    const second = try q.doc(again.handle).?.canonical(gpa);
    defer gpa.free(second);
    try std.testing.expectEqualStrings(first, second);
}

test "fuzz: loading is total and what loads round-trips" {
    try std.testing.fuzz({}, fuzzOne, .{});
}
