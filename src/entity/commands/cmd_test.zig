//! The command table: what `Cmd` answers, written back as text, is commands.tsv byte for byte.

const std = @import("std");
const assert = std.debug.assert;
const cmd = @import("cmd.zig");
const Cmd = cmd.Cmd;

fn camel(out: *std.Io.Writer, snake: []const u8) !void {
    assert(snake.len > 0);
    var up = true;
    for (snake) |ch| {
        if (ch == '_') {
            up = true;
            continue;
        }
        try out.writeByte(if (up) std.ascii.toUpper(ch) else ch);
        up = false;
    }
}

fn kindsText(out: *std.Io.Writer, k: cmd.Kinds) !void {
    if (k.isAny()) return out.writeAll("-");
    var sep: []const u8 = "";
    inline for (.{ "shcomp", "shprim", "shbench" }) |n| {
        if (@field(k, n)) {
            try out.print("{s}{s}", .{ sep, n });
            sep = ",";
        }
    }
}

fn rebuild(out: *std.Io.Writer) !void {
    try out.writeAll("name\tvariant\tneeds_user\ttakes_suffix\twrites_settings\tfile_kinds" ++
        "\teffect\ttext_tab\tdoc\n");
    for (std.enums.values(Cmd)) |c| {
        try out.print("{s}\t", .{c.name()});
        try camel(out, @tagName(c));
        const b = [2][]const u8{ "0", "1" };
        try out.print("\t{s}\t{s}\t{s}\t", .{
            b[@intFromBool(c.needsUser())],
            b[@intFromBool(c.takesSuffix())],
            b[@intFromBool(c.writesSettings())],
        });
        try kindsText(out, c.fileKinds());
        try out.writeByte('\t');
        try camel(out, @tagName(c.effect()));
        try out.print("\t{s}\t{s}\n", .{ b[@intFromBool(c.textTab())], c.doc() });
    }
}

test "the accessors give the table back" {
    var got: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer got.deinit();
    try rebuild(&got.writer);
    try std.testing.expectEqualStrings(@embedFile("commands.tsv"), got.written());
}

test "core table is sorted and names round trip" {
    const all = std.enums.values(Cmd);
    for (all, 0..) |c, i| {
        if (i > 0) try std.testing.expect(std.mem.order(u8, all[i - 1].name(), c.name()) == .lt);
        try std.testing.expectEqual(@as(?Cmd, c), cmd.lookup(c.name()));
        try std.testing.expect(std.ascii.isLower(c.name()[0]));
    }
    try std.testing.expectEqual(@as(?Cmd, null), cmd.lookup("no.such_command"));
    try std.testing.expectEqual(@as(?Cmd, null), cmd.lookup(""));
    try std.testing.expectEqual(@as(?Cmd, .undo), cmd.lookup("edit.undo"));
}

test "file kinds: a bench command refuses a schematic" {
    try std.testing.expect(Cmd.simulate.accepts(.shbench));
    try std.testing.expect(!Cmd.simulate.accepts(.shcomp));
    try std.testing.expect(Cmd.undo.accepts(.shprim));
    try std.testing.expect(Cmd.new_bench.accepts(.shprim));
    try std.testing.expect(!Cmd.new_bench.accepts(.shbench));
}
