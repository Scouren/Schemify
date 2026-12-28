//! Every command of the table through the editor's frame (`frame.step`), as the person's
//! routed request, on one fixture of each file kind (a command answers a guard's refusal on
//! the kinds it does not take). A name that does not resolve fails.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const commands = @import("../../../entity/commands/cmd.zig");
const frame = @import("../frame.zig");
const dispatch_test = @import("dispatch_test.zig");
const gpa = t.allocator;

const FILES = [_][]const u8{ "ota5t.shcomp", "nfet_01v8.shprim", "ota_ac.shbench" };

/// Whether `name` resolves on every file kind.
fn resolves(texts: []const []u8, name: []const u8) !bool {
    for (texts, FILES) |text, file| {
        var e = try dispatch_test.open(text, file);
        defer e.deinit();
        // The node is the request's own name: the buttons answer only themselves.
        const req: [1]@import("../dispatch.zig").Request = .{.{ .command = name, .node = name }};
        _ = try frame.step(&e, .{ .routed = &req }, 1);
        if (std.mem.endsWith(u8, e.status(), ": not available yet")) return false;
    }
    return true;
}

test "every command runs through the frame" {
    var texts: [FILES.len][]u8 = undefined;
    for (&texts, FILES) |*x, f| x.* = try dispatch_test.fixture(f);
    defer for (texts) |x| gpa.free(x);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var unresolved: usize = 0;
    for (commands.ROWS) |row| {
        // A suffix command takes `<name>.<word>`: row 1 of the list it addresses.
        const name = if (row.flags.takes_suffix)
            try std.fmt.allocPrint(arena.allocator(), "{s}.1", .{row.name})
        else
            row.name;
        if (try resolves(&texts, name)) continue;
        std.debug.print("all commands: `{s}` does not resolve\n", .{name});
        unresolved += 1;
    }
    try t.expectEqual(@as(usize, 0), unresolved);
}
