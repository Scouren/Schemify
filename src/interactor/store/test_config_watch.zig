//! The person's config changed under the open window: applied with a word about it, refused with
//! the file and line of its error, quiet about what the app wrote itself; a plugin file turns its
//! plugin's keys and options on.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const config = @import("../../entity/config/config.zig");
const config_watch = @import("../../app/config_watch.zig");
const editor = @import("../commands/editor.zig");
const setup = @import("../chat/setup.zig");
const World = @import("test_overlay.zig").World;

/// The world with the config of its `user` folder loaded and watched.
fn begin(w: *World, init: []const u8) !*config.Config {
    try w.init();
    const a = w.arena.allocator();
    try w.env.put("XDG_CONFIG_HOME", try w.path("xdgcfg"));
    try write(w, "user/init.lua", init);
    const file = try w.path("user/init.lua");
    var reqs: std.ArrayList(config.Request) = .empty;
    const cfg = try a.create(config.Config);
    cfg.* = try setup.loadConfig(&w.ctx, a, .dev, .{ .file = file }, &reqs);
    const s = w.sc();
    s.ctx = &w.ctx;
    editor.settings_cmd.attach(&s.ed, cfg);
    try config_watch.begin(s, .{ .file = file }, .dev);
    return cfg;
}

fn write(w: *World, path: []const u8, text: []const u8) !void {
    try w.tmp.dir.createDirPath(t.io, std.fs.path.dirname(path).?);
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = text });
}

/// A look `ms` into the session.
fn look(w: *World, ms: u64) !void {
    w.sc().ed.now_ms = ms;
    try config_watch.look(w.sc());
}

test "a changed init file is applied, a broken one is refused with its line and changes nothing" {
    var w: World = undefined;
    const cfg = try begin(&w, "schemify.opt.grid = 40\n");
    defer w.deinit();
    defer cfg.deinit();
    const e = &w.sc().ed;
    try t.expectEqual(40_000, e.opts.grid);
    const keys = cfg.table.keymaps_epoch;
    try look(&w, 1_000);
    try t.expectEqual(0, e.notice.text.items.len);
    try write(&w, "user/init.lua", "schemify.opt.grid = 80\n" ++
        "schemify.keymap.set(\"Ctrl+Alt+Z\", function() schemify.notify(\"hi\") end)\n" ++
        "schemify.notify(\"said at the start only\")\n");
    try look(&w, 1_500); // a second has not passed
    try t.expectEqual(40_000, e.opts.grid);
    try look(&w, 2_000);
    try t.expectEqual(80_000, e.opts.grid);
    try t.expectEqualStrings("init.lua changed: applied", e.notice.text.items);
    try t.expect(cfg.table.keymaps.len == 1 and cfg.table.keymaps_epoch != keys);
    // Good news goes, a complaint stays.
    e.now_ms = 2_000 + editor.notice.SHOWN_MS;
    try t.expect(editor.notice.age(e));
    try write(&w, "user/init.lua", "schemify.opt.grid = 20\nschemify.opt.snap = = 5\n");
    try look(&w, 20_000);
    try t.expectEqual(80_000, e.opts.grid);
    try t.expect(std.mem.startsWith(u8, e.notice.text.items, "init.lua:2: "));
    try t.expect(e.notice.bad and e.notice.left(e.now_ms) == null);
    e.now_ms += 10 * editor.notice.SHOWN_MS;
    try t.expect(!editor.notice.age(e));
    try write(&w, "user/init.lua", "schemify.opt.grid = 20\n");
    try look(&w, 200_000);
    try t.expectEqual(20_000, e.opts.grid);
    try t.expect(!e.notice.bad and cfg.table.keymaps.len == 0);
}

test "a plugin file added by hand is applied; one with an error is named once" {
    var w: World = undefined;
    const cfg = try begin(&w, "schemify.opt[\"eye.points\"] = 7\n");
    defer w.deinit();
    defer cfg.deinit();
    const e = &w.sc().ed;
    const file = "return {\n  path = \"./eye\",\n  keys = { { \"Ctrl+E\", \"eye.open\" } },\n" ++
        "  opts = { points = 40, colour = \"blue\" },\n  event = \"doc_opened\",\n}\n";
    try write(&w, "user/lua/plugins/eye.lua", file);
    try look(&w, 1_000);
    try t.expectEqualStrings("lua/plugins/eye.lua changed: applied", e.notice.text.items);
    const packs = cfg.table.packs.items;
    const spec = for (packs) |p| {
        if (std.mem.eql(u8, p.name, "eye")) break p;
    } else return error.NotThere;
    const shipped = packs.len - 1;
    try t.expectEqualStrings("eye.open", spec.lazy_command[0]);
    try t.expectEqual(.doc_opened, spec.lazy_event[0]);
    try t.expectEqualStrings("Ctrl+E", cfg.table.keymaps.items(.chord)[0]);
    try t.expectEqualStrings("\"blue\"", cfg.table.pluginValue("eye.colour").?[0]);
    try t.expectEqualStrings("7", cfg.table.pluginValue("eye.points").?[0]); // init.lua wins
    try write(&w, "user/lua/plugins/eye.lua", "return {\n  path = = \"./eye\",\n}\n");
    try look(&w, 3_000);
    const said = e.notice.text.items;
    try t.expect(std.mem.startsWith(u8, said, "lua/plugins/eye.lua:2: "));
    try t.expectEqual(1, std.mem.count(u8, said, "eye.lua"));
    try t.expectEqual(shipped + 1, cfg.table.packs.items.len);
    try w.tmp.dir.deleteFile(t.io, "user/lua/plugins/eye.lua");
    try look(&w, 5_000);
    try t.expect(cfg.table.packs.items.len == shipped and cfg.table.keymaps.len == 0);
}

test "what the app writes itself is not announced" {
    var w: World = undefined;
    const cfg = try begin(&w, "");
    defer w.deinit();
    defer cfg.deinit();
    const e = &w.sc().ed;
    e.sim.ctx = &w.ctx;
    defer e.sim.ctx = null;
    e.now_ms = 1_000;
    try editor.settings_cmd.write(e, .user, "grid", "60");
    try t.expect(w.exists("user/lua/settings.lua"));
    try look(&w, 2_000);
    try t.expect(e.notice.text.items.len == 0 and e.opts.grid == 60_000);
    // Later it is somebody else's.
    try write(&w, "user/lua/settings.lua", "schemify.opt.grid = 70\n");
    try look(&w, 30_000);
    try t.expectEqualStrings("lua/settings.lua changed: applied", e.notice.text.items);
    try t.expectEqual(70_000, e.opts.grid);
}
