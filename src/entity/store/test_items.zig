//! The tests, same inputs: the search ranks name over summary and filters by tab and category;
//! hand-written specs win and updates come from the index; built-ins are on when named and not
//! turned off.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const items_mod = @import("items.zig");
const Item = items_mod.Item;

fn item(name: []const u8, kind: @import("store.zig").Kind, summary: []const u8, cats: []const []const u8) Item {
    return .{
        .name = name,
        .publisher = "openfat",
        .kind = kind,
        .summary = summary,
        .license = "MIT",
        .categories = cats,
        .latest = "1.0.0",
    };
}

fn expectRank(list: []const Item, tab: items_mod.Tab, cat: ?[]const u8, q: []const u8, want: []const u32) !void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try t.expectEqualSlices(u32, want, try items_mod.rank(arena.allocator(), list, tab, cat, q));
}

test "search ranks name over summary and filters tab and category" {
    const list = [_]Item{
        item("netlist-import", .plugin, "Draw schematics from SPICE netlists", &.{"interop"}),
        item("gmid", .plugin, "gm/Id lookup tables and sizing", &.{"sizing"}),
        item("gmid-extra", .plugin, "More gmid curves", &.{"sizing"}),
        item("paper", .theme, "Light canvas for printing", &.{"light"}),
        item("sizer", .plugin, "Transistor sizing helper", &.{"sizing"}),
        item("themes", .plugin, "Fifteen of them", &.{ "dark", "light" }),
    };
    try expectRank(&list, .plugin, null, "", &.{ 0, 1, 2, 3, 4, 5 }); // themes are among them
    try expectRank(&list, .plugin, items_mod.THEMES, "", &.{ 3, 5 });
    try expectRank(&list, .theme, null, "", &.{ 3, 5 }); // what brings some is listed with them
    try expectRank(&list, .plugin, null, "GMID", &.{ 1, 2 });
    try expectRank(&list, .plugin, null, "siz", &.{ 4, 1, 2 });
    try expectRank(&list, .plugin, "interop", "", &.{0});
    try expectRank(&list, .plugin, null, "gmid curves", &.{2});
    try expectRank(&list, .plugin, null, "zzz", &.{});
}

test "a bundled theme is found by the name it is shown with" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const got = try items_mod.items(arena.allocator(), .{ .bundled = &.{ "modern", "xschem" } });
    try expectRank(got, .plugin, null, "xschem classic", &.{1});
}

test "hand-written specs win and updates come from the index" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const got = try items_mod.items(arena.allocator(), .{
        .packs = &.{
            .{ .name = "old", .have = .{ .store = "0.9.0" } },
            .{ .name = "mine", .have = .{ .hand = "path" }, .theme = "mine-dark" },
        },
        .bundled = &.{ "mine-dark", "modern" },
    });
    const modern = items_mod.byNameIn(got, "modern").?;
    try t.expectEqual(.theme, modern.kind);
    try t.expect(modern.have == .builtin and modern.have.builtin);
    try t.expectEqualStrings("modern", modern.theme.?);
    try t.expectEqualStrings(items_mod.FIRST_PARTY, modern.publisher);
    try t.expect(items_mod.byNameIn(got, "mine-dark") == null); // the package's item
    const mine = items_mod.byNameIn(got, "mine").?;
    try t.expectEqualStrings("path", mine.have.hand);
    try t.expectEqual(.theme, mine.kind);
    try t.expectEqualStrings("mine-dark", mine.theme.?);
    try t.expectEqualStrings("0.9.0", items_mod.byNameIn(got, "old").?.have.store);
    try t.expect(items_mod.newer("0.10.0", "0.9.0"));
    try t.expect(!items_mod.newer("0.9.0", "0.9.0") and !items_mod.newer("x", "0.1.0"));
}

fn haveOf(packs: []const items_mod.Pack, off: []const []const u8, name: []const u8) !items_mod.Have {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const got = try items_mod.items(arena.allocator(), .{
        .packs = packs,
        .off = off,
        .bundled = &.{"xschem"},
        .builtins = &.{
            .{ .name = "gmid", .summary = "gm/Id" },
            .{ .name = "interop", .summary = "Interop" },
        },
    });
    return items_mod.byNameIn(got, name).?.have;
}

test "built-ins are on when named and not turned off" {
    const on: items_mod.Have = .{ .builtin = true };
    const offh: items_mod.Have = .{ .builtin = false };
    try t.expectEqual(offh, try haveOf(&.{}, &.{}, "gmid")); // named by nothing
    const user = [_]items_mod.Pack{.{ .name = "gmid", .have = on, .builtin = "gmid" }};
    try t.expectEqual(on, try haveOf(&user, &.{}, "gmid"));
    try t.expectEqual(offh, try haveOf(&user, &.{"gmid"}, "gmid"));
    const project = [_]items_mod.Pack{.{ .name = "gmid", .have = on, .builtin = "gmid", .project = true }};
    try t.expectEqual(on, try haveOf(&project, &.{}, "gmid"));
    try t.expectEqual(offh, try haveOf(&project, &.{"gmid"}, "gmid"));
    try t.expectEqual(offh, try haveOf(&project, &.{"gmid"}, "interop"));
    try t.expectEqual(on, try haveOf(&.{}, &.{}, "xschem"));
    try t.expectEqual(offh, try haveOf(&.{}, &.{"xschem"}, "xschem"));
}
