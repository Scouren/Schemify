//! Tests of `settings.zig`.

const std = @import("std");
const settings = @import("settings.zig");
const options = @import("options.zig");

const OPTIONS = options.OPTIONS;
const Settings = settings.Settings;
const literal = settings.literal;
const value = settings.value;
const quoted = settings.quoted;
const unquote = settings.unquote;
const isPluginKey = settings.isPluginKey;

test "files round trip" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const o: options.Options = .{};
    var s: Settings = .{};
    for (OPTIONS, 0..) |spec, row| {
        const v = o.get(row);
        var lit: std.ArrayList(u8) = .empty;
        try literal(arena, v, spec.kind, &lit);
        try std.testing.expect(value(lit.items, spec.kind, .release).?.eql(v));
        try std.testing.expectEqual(null, try s.set(arena, spec.key, lit.items, .release));
    }
    var cs: options.Colors = @splat(null);
    cs[3] = 0xff8000;
    cs[21] = 0x123456;
    var lit: std.ArrayList(u8) = .empty;
    try literal(arena, .{ .colors = cs }, .colors, &lit);
    try std.testing.expectEqualStrings("{ [3] = \"ff8000\", [21] = \"123456\" }", lit.items);
    try std.testing.expectEqual(null, try s.set(arena, "layer_colors", lit.items, .release));
    try std.testing.expectEqual(
        null,
        try s.set(arena, "gmid.lut_dir", try quoted(arena, "C:\\luts \"x\"\t"), .release),
    );
    try std.testing.expectEqual(null, try s.set(arena, "gmid.points", "-2.5e3", .release));
    try std.testing.expectEqual(null, try s.set(arena, "gmid.on", "true", .release));
    var out: std.ArrayList(u8) = .empty;
    try s.write(arena, &out);
    var warnings: std.ArrayList([]const u8) = .empty;
    const back = try Settings.parse(arena, out.items, .release, &warnings);
    try std.testing.expectEqual(0, warnings.items.len);
    try std.testing.expect(back.eql(&s));
}

test "bad lines are skipped alone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src = "-- c\n\nschemify.opt.snap = 5\nschemify.opt.snap = 0\nschemify.opt.nope = 1\n" ++
        "os.exit()\nschemify.opt.theme_mode = \"dusk\"\nschemify.opt.grid = +5\n" ++
        "schemify.opt[\"core.x\"] = 1\nschemify.opt[\"a.b\"] = io\n" ++
        "schemify.opt.snap = 2.5\nschemify.opt.light = true\n";
    var warnings: std.ArrayList([]const u8) = .empty;
    var s = try Settings.parse(arena, src, .release, &warnings);
    try std.testing.expectEqualStrings("2.5", s.get("snap").?);
    try std.testing.expectEqualStrings("true", s.get("light").?);
    try std.testing.expectEqual(2, s.len());
    const want = [_][]const u8{ "4", "5", "6", "7", "8", "9", "10" };
    try std.testing.expectEqual(want.len, warnings.items.len);
    for (want, warnings.items) |w, e| {
        var it = std.mem.splitScalar(u8, e, ':');
        _ = it.next();
        try std.testing.expectEqualStrings(w, it.next().?);
    }
    try std.testing.expect(
        !isPluginKey("snap") and !isPluginKey("a..b") and isPluginKey("my-p.k_1"),
    );
    var d: Settings = .{};
    try std.testing.expect(try d.set(arena, "gmid.x", "{}", .release) != null);
    try std.testing.expectEqual(null, try unquote(arena, "\"a\\nb\""));
}
