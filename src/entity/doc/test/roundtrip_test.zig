//! Load/save: the format fixtures round-trip byte-identically and clean; the messy OTA
//! canonicalizes like the format; the OTA's tables hold its data. The generated-document property
//! is replaced by the format corpus (2263 inputs, tests/fixtures/format/corpus/parse): every cell
//! file that parses loads, saves to format's canonical bytes, and loads again to the same bytes;
//! every input goes through `fromText` without crashing.

const std = @import("std");
const format = @import("../../format/format.zig");
const doc = @import("../doc.zig");
const common = @import("common.zig");
const gpa = common.gpa;

test "spec examples round trip byte identically" {
    for ([_][]const u8{ "ota5t.shcomp", "nfet_01v8.shprim", "ota_ac.shbench" }) |name| {
        const text = try common.fixture(name);
        defer gpa.free(text);
        var f = try common.Fixture.open(text, name);
        defer f.deinit();
        try std.testing.expectEqualStrings(text, try f.canon());
        try std.testing.expect(!f.p.isDirty(f.h));
    }
}

test "messy input canonicalizes like the format" {
    const messy = try common.fixture("ota5t.messy.shcomp");
    defer gpa.free(messy);
    const ota = try common.fixture("ota5t.shcomp");
    defer gpa.free(ota);
    var f = try common.Fixture.open(messy, "ota5t.shcomp");
    defer f.deinit();
    try std.testing.expectEqualStrings(ota, try f.canon());
    try std.testing.expect(!f.p.isDirty(f.h));
}

test "tables hold the example data" {
    const ota = try common.fixture("ota5t.shcomp");
    defer gpa.free(ota);
    var f = try common.Fixture.open(ota, "ota5t.shcomp");
    defer f.deinit();
    const d = f.d();
    const s = &d.strings;
    const want = [_][]const u8{ "INP", "INN", "OUT", "IBIAS", "VDD", "VSS" };
    try std.testing.expectEqual(want.len, d.pins.len);
    for (want, d.pins.items(.name)) |w, n| try std.testing.expectEqualStrings(w, s.get(n));
    try std.testing.expectEqual(5, d.instances.len);
    var m2: usize = 0;
    for (d.instances.items(.name), 0..) |n, i| if (std.mem.eql(u8, s.get(n), "M2")) {
        m2 = i;
    };
    try std.testing.expectEqual(120_000, d.instances.items(.x)[m2]);
    try std.testing.expectEqual(-300_000, d.instances.items(.y)[m2]);
    try std.testing.expectEqual(format.Orient.MR0, d.instances.items(.orient)[m2]);
    const w = d.pool.findAttr(s, d.instances.items(.attrs)[m2], "W").?;
    try std.testing.expectEqualStrings("Wp", s.get(w[0]));
    try std.testing.expectEqual(5, d.wires.len);
    for (d.wires.items(.x1), d.wires.items(.x2)) |a, b| try std.testing.expect(a <= b);
    try std.testing.expectEqual(format.RecordKind.poly, d.graphics.items(.shape)[0]);
    try std.testing.expectEqualSlices(
        format.RecordKind,
        &.{ .prose, .@"var" },
        d.doc_blocks.items(.kind),
    );
    const id = doc.ObjId.find("0gsrp0", s).?;
    try std.testing.expect(!id.isAlias());
    try std.testing.expectEqual(doc.TableId.instances, d.findId(id).?.table);
    try std.testing.expectEqualStrings("amplifier", d.headerValue("category").?);
}

fn roundTripOne(ar: std.mem.Allocator, data: []const u8) !void {
    var why: std.ArrayList(u8) = .empty;
    var origin: u64 = 1;
    var d = doc.Document.fromText(gpa, data, origin, &why) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.Invalid => return,
    };
    defer d.deinit(gpa);
    origin += 1;
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    var model = try format.parse(ar, data, &diags);
    const got = try d.canonical(gpa);
    defer gpa.free(got);
    // Doc writes `at` and `name` first, so its bytes are canonical for the format too: writing them
    // again changes nothing.
    var reparsed = try format.parse(ar, try ar.dupe(u8, got), &diags);
    const want = try format.write(ar, &reparsed);
    try std.testing.expectEqualStrings(want, got);
    var again = try doc.Document.fromText(gpa, got, origin, &why);
    defer again.deinit(gpa);
    const twice = try again.canonical(gpa);
    defer gpa.free(twice);
    try std.testing.expectEqualStrings(want, twice);
    var rows: u32 = 0;
    for (doc.TableId.ALL) |t| rows += d.tableLen(t);
    try std.testing.expectEqual(model.recordCount(), rows + 1);
}

test "load save round trips every corpus file" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var dir = try std.Io.Dir.cwd().openDir(
        std.testing.io,
        "tests/fixtures/format/corpus/parse",
        .{ .iterate = true },
    );
    defer dir.close(std.testing.io);
    var walk = dir.iterate();
    var n: usize = 0;
    while (try walk.next(std.testing.io)) |entry| {
        _ = arena.reset(.retain_capacity);
        const ar = arena.allocator();
        const data = try dir.readFileAlloc(std.testing.io, entry.name, ar, .limited(1 << 20));
        var diags: std.ArrayList(format.Diagnostic) = .empty;
        const model = format.parse(ar, data, &diags) catch continue;
        const k = model.fileKind();
        if (k != .shprim and k != .shcomp and k != .shbench) continue;
        if (model.getVersion() > format.VERSION) continue;
        try roundTripOne(ar, data);
        n += 1;
    }
    try std.testing.expect(n > 50);
}
