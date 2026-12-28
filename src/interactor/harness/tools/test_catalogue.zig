//! The catalogue the model sees, pinned: its bytes in `tests/fixtures/harness/catalogue.golden` and
//! its hash in `catalogue.hash`. The frozen catalogue is the prompt-cache prefix, so any change to
//! an essential row's name, doc, fields, example or effect must show up here as a deliberate edit:
//! `SCHEMIFY_BLESS=1 zig build test -- interactor.harness.` rewrites both files.

const std = @import("std");
const t = std.testing;
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");

const GOLDEN = "tests/fixtures/harness/catalogue.golden";
const HASH = "tests/fixtures/harness/catalogue.hash";

fn read(path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(t.io, path, t.allocator, .limited(1 << 22));
}

test "the catalogue bytes and hash are the frozen ones" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t.allocator);
    try toolcenter.catalogue.catalogue(t.allocator, &out);
    var hex: [16]u8 = undefined;
    _ = try std.fmt.bufPrint(&hex, "{x:0>16}", .{toolcenter.catalogue.hash(out.items)});
    if (t.environ.getPosix("SCHEMIFY_BLESS") != null) {
        try std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = GOLDEN, .data = out.items });
        try std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = HASH, .data = &hex });
        return;
    }
    const want = try read(GOLDEN);
    defer t.allocator.free(want);
    const same = std.mem.eql(u8, want, out.items);
    const at = std.mem.indexOfDiff(u8, want, out.items) orelse @min(want.len, out.items.len);
    const from = at -| 60;
    if (!same) std.debug.print("catalogue differs at byte {d}:\n  golden: {s}\n  now:    {s}\n", .{
        at, want[from..@min(want.len, at + 60)], out.items[from..@min(out.items.len, at + 60)],
    });
    try t.expect(same);
    const frozen = try read(HASH);
    defer t.allocator.free(frozen);
    try t.expectEqualStrings(std.mem.trim(u8, frozen, " \n"), &hex);
}

test "the catalogue holds the 60 essential rows, each with the four wire keys" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t.allocator);
    try toolcenter.catalogue.catalogue(t.allocator, &out);
    try t.expectEqual(@as(usize, 60), toolcenter.table.essentialCount());
    try t.expectEqual(@as(usize, 60), std.mem.count(u8, out.items, "{\"name\":\""));
    try t.expectEqual(@as(usize, 60), std.mem.count(u8, out.items, ",\"risk\":\""));
}
