//! Golden fixtures and the doctests: each fixture is canonical, so it is a fixed point of parse ->
//! write; the messy variant canonicalizes to its twin. Fixtures are read from
//! tests/fixtures/format/ (tests run from the repo root).

const std = @import("std");
const format = @import("../format.zig");
const common = @import("common.zig");

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn canonical(ar: std.mem.Allocator, t: []const u8) ![]const u8 {
    var doc = try common.parsed(ar, t);
    return common.written(ar, &doc);
}

test "fixtures are canonical fixed points" {
    const fixtures = [_]struct { []const u8, format.FileKind }{
        .{ "ota5t.shcomp", .shcomp },    .{ "nfet_01v8.shprim", .shprim },
        .{ "ota_ac.shbench", .shbench }, .{ "schemify.project", .project },
        .{ "schemify.lock", .lock },     .{ "config", .config },
    };
    for (fixtures) |f| {
        const t = try common.fixture(gpa, f[0]);
        defer gpa.free(t);
        var doc = try common.parsed(gpa, t);
        defer doc.deinit(gpa);
        try expectEqual(f[1], doc.fileKind());
        try expectEqual(@as(usize, 0), doc.getWarnings().len);
        const w = try format.write(gpa, &doc);
        defer gpa.free(w);
        try expectEqualStrings(t, w);
    }
}

test "messy input canonicalizes" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const want = try common.fixture(ar, "ota5t.shcomp");
    const messy = try common.fixture(ar, "ota5t.messy.shcomp");
    try expectEqualStrings(want, try canonical(ar, messy));
    const crlf = try std.mem.replaceOwned(u8, ar, messy, "\n", "\r\n");
    try expectEqualStrings(want, try canonical(ar, crlf));
    try expectEqualStrings(want, try canonical(ar, std.mem.trimEnd(u8, messy, "\n")));
}

fn ofKind(doc: *const format.Document, k: format.RecordKind, buf: []u32) []u32 {
    var n: usize = 0;
    for (0..doc.recordCount()) |r| if (doc.recordKind(@intCast(r)) == k) {
        buf[n] = @intCast(r);
        n += 1;
    };
    return buf[0..n];
}

fn strLess(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

test "ota reads as expected" {
    const t = try common.fixture(gpa, "ota5t.shcomp");
    defer gpa.free(t);
    var doc = try common.parsed(gpa, t);
    defer doc.deinit(gpa);
    var buf: [64]u32 = undefined;
    const want = [_][]const u8{ "INP", "INN", "OUT", "IBIAS", "VDD", "VSS" };
    const pins = ofKind(&doc, .pin, &buf);
    try expectEqual(want.len, pins.len);
    var names: [6][]const u8 = undefined;
    for (pins, want, 0..) |r, w, i| {
        try expectEqualStrings(w, doc.field(r, 0).?);
        names[i] = w;
    }
    var ports: [6][]const u8 = undefined;
    const port_recs = ofKind(&doc, .port, &buf);
    try expectEqual(@as(usize, 6), port_recs.len);
    for (port_recs, 0..) |r, i| ports[i] = doc.field(r, 4).?;
    std.mem.sort([]const u8, &ports, {}, strLess);
    std.mem.sort([]const u8, &names, {}, strLess);
    for (ports, names) |p, n| try expectEqualStrings(n, p);
    var m2: ?u32 = null;
    for (ofKind(&doc, .inst, &buf)) |r| {
        const a = doc.findAttr(r, "name") orelse continue;
        if (std.mem.eql(u8, doc.attrValue(a, 0).?, "M2")) m2 = r;
    }
    const at = doc.findAttr(m2.?, "at").?;
    try expectEqual(@as(i32, 120_000), try format.parseCoord(doc.attrValue(at, 0).?));
    try expectEqualStrings("MR0", doc.attrValue(at, 2).?);
    try expectEqual(@as(usize, 2), doc.commentTexts(1).len());
    const prose = ofKind(&doc, .prose, &buf)[0];
    const vb = doc.verbatimTexts(prose);
    const lines = [_][]const u8{
        "# 5T OTA",
        "",
        "Gain is $g_m r_o / 2$, with $r_o$ from M2 || M4.",
    };
    try expectEqual(lines.len, vb.len());
    for (lines, 0..) |l, i| try expectEqualStrings(l, vb.get(i));
    try expectEqual(@as(usize, 5), ofKind(&doc, .inst, &buf).len);
    try expectEqual(@as(usize, 5), ofKind(&doc, .wire, &buf).len);
}

test "symbol interface reads without the schematic" {
    const t = try common.fixture(gpa, "ota5t.shcomp");
    defer gpa.free(t);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var iface = try format.parsePrefix(gpa, t, 1, &diags);
    defer iface.deinit(gpa);
    var pins: usize = 0;
    var params: usize = 0;
    for (1..iface.recordCount()) |r| {
        const k = iface.recordKind(@intCast(r));
        pins += @intFromBool(k == .pin);
        params += @intFromBool(k == .param);
        try expect(k.rank() <= 1);
    }
    try expectEqual(@as(usize, 6), pins);
    try expectEqual(@as(usize, 2), params);
    try expectEqual(format.RecordKind.impl, iface.recordKind(iface.recordCount() - 1));
    try expectEqual(@as(usize, 1), iface.eofComments().len());
}

test "bench values unescape" {
    const t = try common.fixture(gpa, "ota_ac.shbench");
    defer gpa.free(t);
    var doc = try common.parsed(gpa, t);
    defer doc.deinit(gpa);
    var buf: [128]u32 = undefined;
    const output = ofKind(&doc, .output, &buf)[0];
    try expectEqualStrings("meas(\"ac\", \"when vdb(out)=0\")", doc.field(output, 1).?);
    const code = ofKind(&doc, .code, &buf)[0];
    try expectEqualStrings("  ac dec 20 1 1G", doc.verbatimTexts(code).get(1));
}

test "doctest: lib.rs parse, read, build and write" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const t = "schemify 1 shbench\n  doc \"OTA bench\"\n\ninst 2kq9vd ./ota5t\n" ++
        "  at 0 -12.5 R0\n  name X1\n";
    var doc = try common.parsed(ar, t);
    try expectEqualStrings(t, try common.written(ar, &doc));
    try expectEqual(format.RecordKind.inst, doc.recordKind(1));
    const at = doc.findAttr(1, "at").?;
    try expectEqual(@as(i32, -12_500), try format.parseCoord(doc.attrValue(at, 1).?));
    var out = try format.Document.init(ar, doc.fileKind());
    _ = try out.beginRecord(ar, .wire);
    try out.pushField(ar, "0d2k1m");
    for ([_]i32{ 10_000, 0, 0, 0 }) |m| try out.pushFieldCoord(ar, m);
    _ = try out.beginRecord(ar, .label);
    try out.pushField(ar, "2ma7xe");
    try out.pushFieldCoord(ar, 0);
    try out.pushFieldCoord(ar, 0);
    try out.pushField(ar, format.Orient.R0.asStr());
    try out.pushField(ar, "tail");
    try expectEqualStrings(
        "schemify 1 shbench\n\nwire 0d2k1m 0 0 10 0\n\nlabel 2ma7xe 0 0 R0 tail\n",
        try common.written(ar, &out),
    );
}

test "doctest: record and attribute lines" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    var doc = try common.parsed(
        ar,
        "schemify 1 shbench\n\ninst 0abc ./ota\n  at 0 0 R0\n  name X1\n",
    );
    try expectEqual(@as(u32, 1), doc.recordLine(0));
    try expectEqual(@as(u32, 3), doc.recordLine(1));
    try expectEqual(@as(u32, 5), doc.attrLine(doc.findAttr(1, "name").?));
    var built = try format.Document.init(ar, doc.fileKind());
    _ = try built.beginRecord(ar, .inst);
    try expectEqual(@as(u32, 0), built.recordLine(1));
}

test "doctest: writer quotes, scalar, fnv, diff" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    var doc = try format.Document.init(ar, .config);
    _ = try doc.beginRecord(ar, .set);
    try doc.pushField(ar, "title");
    try doc.pushField(ar, "my bench");
    try expectEqualStrings(
        "schemify 1 config\n\nset title \"my bench\"\n",
        try common.written(ar, &doc),
    );
    try expectEqual(@as(i32, -12_500), try format.parseCoord("-12.5"));
    try std.testing.expectError(error.NotRepresentable, format.parseCoord("0.0005"));
    try std.testing.expectError(error.NotNumber, format.parseCoord("1e3"));
    try expectEqual(@as(u64, 0xaf63_dc4c_8601_ec8c), format.fnv1a64(format.FNV_OFFSET, "a"));
    var a = try common.parsed(
        ar,
        "schemify 1 shbench\nlabel 0abc 0 0 R0 vin\nwire 1abc 0 0 10 0\n",
    );
    var b = try common.parsed(ar, "schemify 1 shbench\nlabel 0abc 0 0 R0 vbias\n");
    var d = try format.diff(ar, &a, &b);
    try expectEqual(@as(usize, 2), d.changes.items.len);
    try expectEqual(format.ChangeKind.removed, d.changes.items[0].kind);
    try expectEqual(format.ChangeKind.changed, d.changes.items[1].kind);
    try expect(d.changes.items[1].parts.contains(format.Parts.FIELDS));
    d.deinit(ar);
    const cell = "schemify 1 shcomp\n\nimpl sch schematic\n\ninst m1 dev:nfet\n  at 0 0 R0\n" ++
        "  name M1\n";
    var old = try common.parsed(ar, cell ++ "  W 4u\n");
    var new = try common.parsed(ar, cell ++ "  W 6u\n");
    var t: std.ArrayList(u8) = .empty;
    try format.diffText(ar, &old, &old, &t);
    try expectEqualStrings("", t.items);
    try format.diffText(ar, &old, &new, &t);
    try expect(std.mem.startsWith(u8, t.items, "~ inst m1"));
    try expect(std.mem.endsWith(u8, t.items, "[attrs: W]\n"));
}
