//! Settings files: what is read, what is refused, and every option read back through Lua.
// tidy: allow-file(line-too-long) the Lua inputs and expected texts are test literals

const std = @import("std");
const h = @import("helpers.zig");
const config = h.config;
const t = std.testing;
const settings = config.settings;
const options = config.options;

fn row(key: []const u8) usize {
    return options.find(key).?;
}

test "every option round trips through lua" {
    var buf: [256]u8 = undefined;
    for (options.OPTIONS) |o| {
        const src = try std.fmt.bufPrint(&buf, "local v = schemify.opt.{s}\nschemify.opt.{s} = " ++
            "v\n" ++
            "assert(schemify.opt.{s} == v or type(v) == 'table')", .{ o.key, o.key, o.key });
        var r = try h.run(src);
        defer r.deinit();
        try h.expectNoRequests(r.out.items);
        try t.expect(r.cfg.table.opts.eql(&options.Options{}));
        try t.expect(r.cfg.table.opts_set & (@as(u64, 1) << @intCast(row(o.key))) != 0);
    }
    {
        var r = try h.run(
            "schemify.opt.manhattan = 'vertical'\nschemify.opt.ui_zoom = " ++
                "1.5\nschemify.opt.theme = 'modern'",
        );
        defer r.deinit();
        try h.expectNoRequests(r.out.items);
        const o = &r.cfg.table.opts;
        try t.expectEqual(2, o.manhattan);
        try t.expectEqual(150, o.ui_zoom);
        try t.expectEqualStrings("modern", o.theme);
    }
    for ([_][]const u8{
        "manhattan = 'diagonal'",
        "ui_zoom = 9",
        "theme = 'a b'",
        "fill = 1",
        "nope = 1",
    }) |bad| {
        var r = try h.run(try std.fmt.bufPrint(&buf, "schemify.opt.{s}", .{bad}));
        defer r.deinit();
        try t.expectEqual(1, r.out.items.len);
        try t.expect(r.cfg.table.opts.eql(&options.Options{}));
    }
}

test "a written file runs in lua to the same values" {
    var a_state = std.heap.ArenaAllocator.init(h.gpa);
    defer a_state.deinit();
    const a = a_state.allocator();
    var s: settings.Settings = .{};
    const rows = [_][2][]const u8{
        .{ "snap", "2.5" },         .{ "light", "true" },
        .{
            "theme_mode",
            "\"system\"",
        },
        .{ "theme", "\"modern\"" }, .{ "simulator", "\"auto\"" },
        .{
            "layer_colors",
            "{ [1] = \"ff0000\", [21] = \"00ff00\" }",
        },
        .{ "png_scale", "1.5" },
        .{
            "gmid.lut_dir",
            try settings.quoted(a, "/opt/luts \"v2\""),
        },
        .{ "gmid.points", "120" },  .{ "gmid.fast", "false" },
    };
    for (rows) |kv| try t.expectEqual(null, try s.set(a, kv[0], kv[1], .release));
    var text: std.ArrayList(u8) = .empty;
    try s.write(a, &text);
    var by_lua = try h.run(text.items);
    defer by_lua.deinit();
    try h.expectNoRequests(by_lua.out.items);
    const files = [_]config.File{.{ .path = settings.FILE, .bytes = text.items }};
    var by_reader = try h.runIn("", "/d", &files);
    defer by_reader.deinit();
    try h.expectNoRequests(by_reader.out.items);
    try t.expect(by_reader.cfg.table.opts.eql(&by_lua.cfg.table.opts));
    try t.expectEqual(2_500, by_reader.cfg.table.opts.snap);
    for ([_][]const u8{ "gmid.lut_dir", "gmid.points", "gmid.fast" }) |k| {
        try t.expectEqualStrings(
            by_lua.cfg.table.pluginValue(k).?[0],
            by_reader.cfg.table.pluginValue(k).?[0],
        );
    }
    try t.expectEqual(settings.Layer.user_settings, by_reader.cfg.table.layerOf(row("snap")));
    try t.expectEqual(settings.Layer.user, by_lua.cfg.table.layerOf(row("snap")));
    try t.expectEqual(0, by_reader.cfg.table.opts_set);
}

test "a change of one option leaves every other line of the file" {
    var arena: std.heap.ArenaAllocator = .init(h.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const old = "-- the team's\nschemify.opt.snap = 2.5\nlocal x = 1\nschemify.opt.grid = 20";
    try t.expectEqualStrings(
        "-- the team's\nschemify.opt.snap = 5\nlocal x = 1\nschemify.opt.grid = 20\n",
        try settings.edit(a, a, old, "snap", "5"),
    );
    try t.expectEqualStrings(
        "-- the team's\nlocal x = 1\nschemify.opt.grid = 20\n",
        try settings.edit(a, a, old, "snap", null),
    );
    try t.expectEqualStrings(
        old ++ "\nschemify.opt[\"p.k\"] = 1\n",
        try settings.edit(a, a, old, "p.k", "1"),
    );
    var s: settings.Settings = .{};
    try t.expectEqual(null, try s.set(a, "snap", "5", .release));
    var whole: std.ArrayList(u8) = .empty;
    try s.write(a, &whole);
    try t.expectEqualStrings(whole.items, try settings.edit(a, a, "", "snap", "5"));
}

test "layers override in the spec order" {
    const user_files = [_]config.File{.{ .path = settings.FILE, .bytes = "schemify.opt.snap = 1\nschemify.opt.grid = 1\nschemify.opt.dim = " ++
        "0.1\n" ++
        "schemify.opt.check_app_updates = true\nschemify.opt[\"p.k\"] = 1\n" }};
    const user: config.Sources = .{ .path = "/u/init.lua", .root = "/u", .files = &user_files, .init = "assert(schemify.opt.snap == 1, 'settings load " ++
        "first')\n" ++
        "schemify.opt.grid = 2\nschemify.opt.fill = false\nschemify.opt['p.k'] = 2\n" };
    const proj_files = [_]config.File{.{ .path = settings.FILE, .bytes = "schemify.opt.grid = 3\nschemify.opt.dim = 0.3\nschemify.opt.fill = " ++
        "true\n" ++
        "schemify.opt.check_app_updates = false\nschemify.opt[\"p.k\"] = 3\n" }};
    const proj: config.Sources = .{
        .path = "/p/project.lua",
        .name = "project.lua",
        .root = "/p",
        .files = &proj_files,
        .init = "schemify.opt.dim = 0.4\n",
    };
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const s = arena.allocator();
    var out: std.ArrayList(config.Request) = .empty;
    var cfg = try config.Config.load(h.gpa, .{ .file = "/u/init.lua" }, &user, .{}, s, &out);
    defer cfg.deinit();
    try h.expectNoRequests(out.items);
    try t.expect(cfg.table.opts.check_app_updates);
    out = .empty;
    try cfg.runProject(&proj, s, &out);
    try t.expectEqual(0, (try h.errors(s, out.items)).len);
    try t.expectEqual(1, out.items.len);
    const tb = &cfg.table;
    try t.expect(tb.opts.check_app_updates);
    try t.expectEqual(1_000, tb.opts.snap);
    try t.expectEqual(3_000, tb.opts.grid);
    try t.expectEqual(40, tb.opts.dim);
    try t.expect(tb.opts.fill);
    const want = [_]settings.Layer{
        .user_settings,
        .project_settings,
        .project,
        .project_settings,
        .default,
    };
    for ([_][]const u8{ "snap", "grid", "dim", "fill", "flat" }, want) |k, l| try t.expectEqual(
        l,
        tb.layerOf(row(k)),
    );
    try t.expectEqualStrings("3", tb.pluginValue("p.k").?[0]);
    try t.expectEqual(settings.Layer.project_settings, tb.pluginValue("p.k").?[1]);
    try t.expectEqual(null, try cfg.setSetting(.project, "grid", null, s));
    try t.expectEqual(2_000, cfg.table.opts.grid);
    try t.expectEqual(null, try cfg.setSetting(.project, "fill", null, s));
    try t.expect(!cfg.table.opts.fill);
    try t.expectEqual(null, try cfg.setSetting(.user, "snap", null, s));
    try t.expectEqual(10_000, cfg.table.opts.snap);
    try t.expectEqual(null, try cfg.setSetting(.project, "dim", "0.9", s));
    try t.expectEqual(40, cfg.table.opts.dim);
    try t.expectEqual(null, try cfg.setSetting(.project, "p.k", null, s));
    try t.expectEqualStrings("2", cfg.table.pluginValue("p.k").?[0]);
    try t.expectEqual(settings.Layer.user, cfg.table.pluginValue("p.k").?[1]);
    try t.expect(try cfg.setSetting(.project, "check_app_updates", "true", s) != null);
    try t.expectEqualStrings("false", cfg.settings[1].get("check_app_updates").?);
    try t.expect(try cfg.setSetting(.user, "snap", "0", s) != null);
    try t.expectEqual(null, cfg.settings[0].get("snap"));
    var text: std.ArrayList(u8) = .empty;
    try cfg.settings[1].write(s, &text);
    var notes: std.ArrayList([]const u8) = .empty;
    const back = try settings.Settings.parse(s, text.items, .release, &notes);
    try t.expectEqual(0, notes.items.len);
    try h.expectTexts(&.{ "check_app_updates", "dim" }, back.keys.items);
    try t.expectEqual(
        @as(i64, 90),
        settings.value("0.9", options.OPTIONS[row("dim")].kind, .release).?.int,
    );
}

test "a settings file alone applies and bad lines warn" {
    const files = [_]config.File{.{
        .path = settings.FILE,
        .bytes = "schemify.opt.snap = 4\nschemify.opt.snap = nope\n",
    }};
    var r = try h.runIn("", "/d", &files);
    defer r.deinit();
    try t.expectEqual(4_000, r.cfg.table.opts.snap);
    try t.expectEqual(1, r.out.items.len);
    try t.expectEqual(0, (try h.errors(r.scratch(), r.out.items)).len);
}
