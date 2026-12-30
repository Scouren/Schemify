//! For the tests: the files of the plugins that ship with the app, in the bundle `zig build test`
//! installed (`SCHEMIFY_SPRACK`). Their sources are repositories of their own (build.zig.zon).

const std = @import("std");

/// The path of `file` in the bundle (`checks_plugin/config/tools.lua`), in `a`. Without a bundle
/// the test is skipped.
pub fn path(a: std.mem.Allocator, file: []const u8) ![]const u8 {
    const root = std.testing.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    return std.fs.path.join(a, &.{ root, file });
}
