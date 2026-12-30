//! A package with a folder of themes: each is in the list by its file's name, is read when it is
//! picked, colours the window and its canvas over Modern, and is light or dark by its colours.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const boot = @import("../../app/boot.zig");
const compose = @import("../../app/compose.zig");
const config = @import("../../entity/config/config.zig");
const dialogs = @import("../commands/dialogs.zig");
const editor = @import("../commands/editor.zig");
const packages = @import("../packages/packages.zig");
const setup = @import("../chat/setup.zig");
const World = @import("test_overlay.zig").World;

const NIGHT = "return {\n  chrome = \"#101020\", canvas = \"101020\", text = \"eeeeff\",\n" ++
    "  wire = \"ff8800\",\n}\n";
const DAY = "return {\n  chrome = \"f0f0e0\", canvas = \"fffff0\", wire = \"663300\",\n" ++
    "  { \"style\", \"menubar\", height = 40 },\n}\n";

fn colour(w: *World, class: []const u8, prop: anytype) u32 {
    const s = w.sc();
    return s.tables.styles.lookup(s.tables.styles.row(s.strings.find(class).?), prop).?;
}

test "a folder of themes: listed by name, read when picked, light or dark as their colours are" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    for ([_][2][]const u8{
        .{ "user/init.lua", "schemify.pack.add({ name = \"looks\", path = \"./looks\" })\n" },
        .{ "user/looks/config/plugin.lua", "return { name = \"looks\", theme = \"dark\" }\n" },
        .{ "user/looks/config/themes/night.lua", NIGHT },
        .{ "user/looks/config/themes/day.lua", DAY },
        .{ "user/looks/config/themes/modern.lua", DAY },
        .{ "user/looks/config/themes/broken.lua", "return { wire = \"orange\" }\n" },
        .{ "user/looks/config/themes/notes.txt", "no theme" },
    }) |f| {
        try w.tmp.dir.createDirPath(t.io, std.fs.path.dirname(f[0]).?);
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = f[0], .data = f[1] });
    }
    try w.env.put("XDG_CONFIG_HOME", try w.path("xdgcfg"));
    var reqs: std.ArrayList(config.Request) = .empty;
    const file = try w.path("user/init.lua");
    var cfg = try setup.loadConfig(&w.ctx, a, .dev, .{ .file = file }, &reqs);
    defer cfg.deinit();
    const s = w.sc();
    const e = &s.ed;
    s.ctx = &w.ctx;
    editor.settings_cmd.attach(e, &cfg);
    const root = try w.path("user");
    const paths: packages.Paths = try .project(a, root, "git");
    try boot.loadThemes(s, a, &paths);
    try t.expectEqual(5, e.theme.count()); // the two of the app, and three of the package
    try t.expect(e.theme.has("night") and e.theme.has("day") and e.theme.has("broken"));

    try compose.compose(s);
    const height = colour(&w, "menubar", .height);
    try t.expect(try editor.theme_cmd.pick(e, "night"));
    try compose.compose(s);
    try t.expectEqual(0x101020ff, colour(&w, "menubar", .bg));
    try t.expectEqual(0xff8800ff, s.pal.color[1]);
    try t.expect(!compose.lookOf(s).light and !compose.lookOf(s).sheet);
    try t.expectEqual(height, colour(&w, "menubar", .height)); // the rest is Modern's

    try t.expect(try editor.theme_cmd.pick(e, "day"));
    try compose.compose(s);
    try t.expectEqual(0x663300ff, s.pal.color[1]);
    try t.expectEqual(0xfffff0ff, s.pal.color[0]);
    try t.expect(compose.lookOf(s).light and compose.lookOf(s).sheet);
    try t.expect(height != colour(&w, "menubar", .height));

    // One that is wrong says where, and Modern shows in the mode the person has.
    try t.expect(try editor.theme_cmd.pick(e, "broken"));
    try compose.compose(s);
    try t.expect(std.mem.indexOf(u8, e.status(), "broken.lua: wire: a colour is six hex") != null);
    try t.expect(!compose.lookOf(s).light);

    // The list: typed in, tried on, still open.
    try dialogs.openChooser(e, .theme);
    try dialogs.refill(e, "nig");
    try t.expectEqual(1, e.dialogs.open.choose.picks.len);
    try t.expectEqual(4, e.dialogs.open.choose.picks[0].theme);
}
