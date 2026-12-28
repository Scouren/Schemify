//! The listings: `docs/spec/tools.md` equals `schemify tools --markdown` byte for byte (run from
//! the repository root, as `zig build test -- entity.toolcenter.` does), and the verb's arguments.
//! Regenerate the page with `schemify tools --markdown > docs/spec/tools.md`, or
//! `SCHEMIFY_BLESS=1 zig build test -- entity.toolcenter.`.

const std = @import("std");
const listing = @import("listing.zig");

const gpa = std.testing.allocator;

test "docs/spec/tools.md equals the --markdown output" {
    const want = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "docs/spec/tools.md",
        gpa,
        .limited(1 << 20),
    );
    defer gpa.free(want);
    var got: std.Io.Writer.Allocating = .init(gpa);
    defer got.deinit();
    try listing.markdown(&got.writer, null);
    if (std.testing.environ.getPosix("SCHEMIFY_BLESS") != null) {
        const page = got.written();
        const to: std.Io.Dir.WriteFileOptions = .{ .sub_path = "docs/spec/tools.md", .data = page };
        return std.Io.Dir.cwd().writeFile(std.testing.io, to);
    }
    try std.testing.expectEqualStrings(want, got.written());
}

const Run = struct {
    out: std.Io.Writer.Allocating = .init(gpa),
    err: std.Io.Writer.Allocating = .init(gpa),

    fn cli(r: *Run, argv: []const []const u8) !u8 {
        r.out.clearRetainingCapacity();
        return listing.cli(gpa, argv, null, &.{}, &r.out.writer, &r.err.writer);
    }

    fn has(r: *Run, s: []const u8) bool {
        return std.mem.indexOf(u8, r.out.written(), s) != null;
    }
};

test "schemify tools: listing, one row, usage errors" {
    var r: Run = .{};
    defer r.out.deinit();
    defer r.err.deinit();
    try std.testing.expectEqual(listing.OK, try r.cli(&.{}));
    try std.testing.expect(r.has("netlist.stage"));
    try std.testing.expectEqual(listing.OK, try r.cli(&.{"web.fetch"}));
    try std.testing.expect(r.has("agent: ask (default)"));
    try std.testing.expectEqual(listing.OK, try r.cli(&.{"edit.undo"}));
    try std.testing.expect(r.has("agent: deny (hard)"));
    try std.testing.expectEqual(listing.OK, try r.cli(&.{"fmt"}));
    try std.testing.expect(r.has("a CLI verb"));
    try std.testing.expectEqual(listing.USAGE_ERROR, try r.cli(&.{"no.such"}));
    try std.testing.expectEqual(listing.USAGE_ERROR, try r.cli(&.{"--json"}));
    try std.testing.expectEqual(listing.USAGE_ERROR, try r.cli(&.{ "a", "b" }));
    try std.testing.expect(std.mem.startsWith(u8, r.err.written(), "schemify tools: no tool"));
}
