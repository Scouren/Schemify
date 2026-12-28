//! What an editor completes `init.lua` from (assets/lua/config.lua) says what the config takes: its
//! options are written from `OPTIONS` by this test with SCHEMIFY_BLESS=1 and compared without, and
//! every function of the prelude is declared.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks

const std = @import("std");
const OPTIONS = @import("../option_rows.zig").OPTIONS;

const t = std.testing;
const FILE = "assets/lua/config.lua";
const FROM = "(SCHEMIFY_BLESS=1)\n";
const TO = "-- end of options\n";

fn fields(a: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (OPTIONS) |o| {
        try out.print(a, "---@field {s} ", .{o.key});
        switch (o.kind) {
            .bool => try out.appendSlice(a, "boolean"),
            .number => |n| try out.appendSlice(a, if (n.scale == 1) "integer" else "number"),
            .word => |w| {
                for (w.words, 0..) |x, i| {
                    try out.print(a, "{s}\"{s}\"", .{ if (i > 0) "|" else "", x });
                }
                if (w.unset) try out.appendSlice(a, "|nil");
            },
            .name, .url => try out.appendSlice(a, "string"),
            .colors => try out.appendSlice(a, "table<integer, string>"),
        }
        try out.print(a, " {s}\n", .{o.doc});
    }
    return out.items;
}

test "the options an editor completes are the config's" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const text = try cwd.readFileAlloc(t.io, FILE, a, .limited(1 << 20));
    const from = std.mem.indexOf(u8, text, FROM).? + FROM.len;
    const to = std.mem.indexOfPos(u8, text, from, TO).?;
    const want = try fields(a);
    if (t.environ.getPosix("SCHEMIFY_BLESS") != null) {
        const new = try std.mem.concat(a, u8, &.{ text[0..from], want, text[to..] });
        return cwd.writeFile(t.io, .{ .sub_path = FILE, .data = new });
    }
    try t.expectEqualStrings(want, text[from..to]);
}

test "every function of the config is declared" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const text = try cwd.readFileAlloc(t.io, FILE, a, .limited(1 << 20));
    const code = "src/entity/config/prelude.lua";
    const prelude = try cwd.readFileAlloc(t.io, code, a, .limited(1 << 20));
    var group: []const u8 = "schemify";
    var lines = std.mem.splitScalar(u8, prelude, '\n');
    var seen: usize = 0;
    while (lines.next()) |l| {
        const cut = std.mem.indexOf(u8, l, " = ") orelse continue;
        const own = std.mem.startsWith(u8, l, "schemify.");
        if (own and std.mem.endsWith(u8, l, " = {")) group = l[0..cut];
        const inner = std.mem.startsWith(u8, l, "  ") and l[2] != ' ';
        if (!own and !inner) continue;
        if (!std.mem.startsWith(u8, l[cut + 3 ..], "function(")) continue;
        const key = l[if (own) 0 else 2..cut];
        const name = if (own) key else try std.fmt.allocPrint(a, "{s}.{s}", .{ group, key });
        if (std.mem.indexOf(u8, name, "__") != null) continue;
        const want = try std.fmt.allocPrint(a, "function {s}(", .{name});
        if (std.mem.indexOf(u8, text, want) == null) std.debug.print("{s}\n", .{want});
        try t.expect(std.mem.indexOf(u8, text, want) != null);
        seen += 1;
    }
    try t.expect(seen >= 18);
}
