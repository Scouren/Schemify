//! Listings and the preview: the fixture entries get the verdicts the
//! `fixtures/store/entries/EXPECT` records, a preview reads only keyed 0, and the compiled preview
//! round-trips through `body`, `entryText` and `entryFile`.

const std = @import("std");
const testing = std.testing;
const store = @import("store.zig");
const t = @import("test_index.zig");

test "fixture entries get their recorded verdicts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const expect = try t.fixture(a, "entries/EXPECT");
    var got: std.ArrayList(u8) = .empty;
    var lines = store.lines(expect);
    var ok: u32 = 0;
    while (lines.next()) |line| {
        const name = line[0..std.mem.indexOfScalar(u8, line, ' ').?];
        const text = try t.fixture(a, try std.fs.path.join(a, &.{ "entries", name }));
        var out: store.Error = undefined;
        if (store.entryFile(a, text, &out)) |e| {
            try testing.expectEqualStrings(text, try store.entryTextAlloc(a, &e));
            try got.print(a, "{s} ok\n", .{name});
            ok += 1;
        } else |err| {
            try testing.expectEqual(error.Refused, err);
            try got.print(a, "{s} {d}\n", .{ name, out.malformed.line });
        }
    }
    try testing.expectEqualStrings(expect, got.items);
    try testing.expect(ok > 0 and ok < std.mem.count(u8, expect, "\n"));
    var dir = try std.Io.Dir.cwd().openDir(testing.io, "tests/fixtures/cli/store/entries", .{
        .iterate = true,
    });
    defer dir.close(testing.io);
    var it = dir.iterate();
    var files: usize = 0;
    while (try it.next(testing.io)) |_| files += 1;
    try testing.expectEqual(std.mem.count(u8, expect, "\n") + 1, files);
}

test "preview reads only unsigned previews" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: store.Error = undefined;
    const entry = try store.entryFile(a, try t.fixture(a, "entries/good-plugin"), &out);
    const preview = try store.previewText(a, &.{entry});
    const back = try store.readPreview(a, preview, &out);
    try testing.expectEqualDeep(&[_]store.Entry{entry}, back.entries);
    const keyed = try std.mem.replaceOwned(u8, a, preview, "\nkey 0\n", "\nkey 1\n");
    try testing.expectError(error.Refused, store.readPreview(a, keyed, &out));
    try testing.expectEqual(store.Error{ .unknown_key = 1 }, out);
    try testing.expectError(error.Refused, store.verify(a, preview, &.{}, 0, &out));
}

test "an index keyed as a preview never verifies" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: store.Error = undefined;
    const text = @embedFile("sample.index");
    try testing.expectError(
        error.Refused,
        store.verify(arena.allocator(), text, &.{t.key(9)}, 0, &out),
    );
}

test "index text round-trips and truncations refuse" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = @embedFile("sample.index");
    var out: store.Error = undefined;
    const index = try store.readPreview(a, text, &out);
    var w: std.Io.Writer.Allocating = .init(a);
    try store.body(&index, &w.writer);
    try w.writer.print("signature {s}\n", .{&@as([128]u8, @splat('0'))});
    try testing.expectEqualStrings(text, w.written());
    try testing.expectEqualDeep(index, try store.readPreview(a, w.written(), &out));
    for (index.entries) |*e| {
        const back = try store.entryFile(a, try store.entryTextAlloc(a, e), &out);
        try testing.expectEqualDeep(e.*, back);
    }
    var cuts: usize = 0;
    for (text, 0..) |c, i| {
        if (c != '\n' or i + 1 == text.len) continue;
        cuts += 1;
        const short = text[0 .. i + 1];
        try testing.expectError(error.Refused, store.verify(a, short, &.{}, 0, &out));
        try testing.expectError(error.Refused, store.readPreview(a, short, &out));
        try testing.expect(out == .malformed);
    }
    try testing.expect(cuts > 10);
    try testing.expectError(error.Refused, store.verify(a, text, &.{}, 0, &out));
}

test "fact refusals" {
    try testing.expect(store.factRefusal("grid", "0.005 um") == null);
    try testing.expect(store.factRefusal("corners", "tt ss") == null);
    try testing.expectEqualStrings(
        "not a fact key (node grid metals lmin wmin supply devices corners)",
        store.factRefusal("pitch", "1 um").?,
    );
    try testing.expectEqualStrings(
        "a value of 1 to 512 printable ASCII bytes",
        store.factRefusal("node", "").?,
    );
    try testing.expectEqualStrings(
        "a value with its number and unit",
        store.factRefusal("node", "small").?,
    );
}
