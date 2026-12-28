//! The project's init file after the user's, built-ins off, and the user-only options a project
//! cannot touch.
// tidy: allow-file(line-too-long) the Lua inputs and expected texts are test literals

const std = @import("std");
const h = @import("helpers.zig");
const config = h.config;
const t = std.testing;

/// The project `/proj/project.lua` holding `src`.
fn project(src: []const u8) config.Sources {
    return .{ .path = "/proj/project.lua", .name = "project.lua", .init = src, .root = "/proj" };
}

fn runProject(r: *h.Run, p: *const config.Sources) ![]const config.Request {
    const out = r.fresh();
    try r.cfg.runProject(p, r.scratch(), out);
    return out.items;
}

test "only the users config turns a builtin off" {
    var r = try h.run("schemify.pack.add { { builtin = 'gmid', enabled = false }, " ++
        "{ builtin = 'gmid', enabled = false }, { builtin = 'interop', enabled = true } }");
    defer r.deinit();
    try t.expectEqual(0, (try h.errors(r.scratch(), r.out.items)).len);
    try h.expectTexts(&.{"gmid"}, r.cfg.table.builtins_off.items);
    try t.expectEqual(1, r.cfg.table.packs.items.len);
    for ([_][]const u8{
        "schemify.pack.add { { builtin = 'gmid', enabled = false, grant = { 'read_project' } } }",
        "schemify.pack.add { { src = 'https://e.org/x', enabled = false } }",
        "schemify.pack.add { { builtin = 'gmid', enabled = 'no' } }",
    }) |bad| {
        var b = try h.run(bad);
        defer b.deinit();
        try t.expectEqual(1, (try h.errors(b.scratch(), b.out.items)).len);
        try t.expectEqual(0, b.cfg.table.builtins_off.items.len);
    }
    const p = project("schemify.pack.add { { builtin = 'interop', enabled = false } }");
    const out = try runProject(&r, &p);
    try t.expect(
        std.mem.indexOf(u8, (try h.errors(r.scratch(), out))[0], "only your own config") != null,
    );
    try h.expectTexts(&.{"gmid"}, r.cfg.table.builtins_off.items);
}

test "one package spec needs no list around it, and an empty list adds nothing" {
    var r = try h.run("schemify.pack.add { path = '/p/sizer', grant = { 'spawn:python3' } }\n" ++
        "schemify.pack.add {}");
    defer r.deinit();
    try t.expectEqual(0, (try h.errors(r.scratch(), r.out.items)).len);
    try t.expectEqual(1, r.cfg.table.packs.items.len);
    try t.expectEqualStrings("sizer", r.cfg.table.packs.items[0].name);
}

test "a project file runs after the users and marks its packages" {
    const files = [_]config.File{.{ .path = "lua/keys.lua", .bytes = "return { chord = 'F7' }" }};
    const p: config.Sources = .{
        .path = "/proj/lua/project.lua",
        .name = "project.lua",
        .root = "/proj",
        .files = &files,
        .init = "schemify.opt.snap = 10\nlocal k = require('keys')\n" ++
            "schemify.keymap.set(k.chord, 'file.save')\n" ++
            "schemify.pack.add({ { path = 'plugins/gmid', name = 'gmid' }, " ++
            "{ path = 'plugins/theme', name = 'theme' } })",
    };
    var r = try h.run("schemify.opt.snap = 5\nschemify.pack.add({ { path = '/u/theme', name = 'theme' " ++
        "}, " ++
        "{ path = '/u/eye', name = 'eye' } })");
    defer r.deinit();
    try h.expectNoRequests(r.out.items);
    const out = try runProject(&r, &p);
    try t.expectEqual(0, (try h.errors(r.scratch(), out)).len);
    const tb = &r.cfg.table;
    try t.expectEqual(10_000, tb.opts.snap);
    try h.expectTexts(&.{"F7"}, tb.keymaps.items(.chord));
    const want = [_]struct { []const u8, bool, []const u8 }{
        .{
            "theme",
            true,
            "/proj/plugins/theme",
        },
        .{ "eye", false, "/u/eye" },
        .{ "gmid", true, "/proj/plugins/gmid" },
    };
    try t.expectEqual(want.len, tb.packs.items.len);
    for (want, tb.packs.items) |w, pk| {
        try t.expectEqualStrings(w[0], pk.name);
        try t.expectEqual(w[1], pk.project);
        try t.expectEqualStrings(w[2], pk.source.path);
    }
    try t.expect(r.cfg.root == null);
    const none: config.Sources = .{};
    var clean = try config.Config.load(h.gpa, .clean, &none, .{}, r.scratch(), r.fresh());
    defer clean.deinit();
    const out2 = r.fresh();
    try clean.runProject(&p, r.scratch(), out2);
    try t.expectEqual(0, (try h.errors(r.scratch(), out2.items)).len);
    for (clean.table.packs.items) |pk| try t.expect(pk.project);
    try t.expectEqual(2, clean.table.packs.items.len);
    const missing: config.Sources = .{
        .path = "/proj/none.lua",
        .name = "none.lua",
        .root = "/proj",
    };
    const out3 = r.fresh();
    try clean.runProject(&missing, r.scratch(), out3);
    try t.expectEqual(1, (try h.errors(r.scratch(), out3.items)).len);
}

test "only the users init file turns on the update check" {
    {
        var r = try h.run("");
        defer r.deinit();
        try h.expectNoRequests(r.out.items);
        try t.expect(!r.cfg.table.opts.check_app_updates);
    }
    var r = try h.run("schemify.opt.check_app_updates = true");
    defer r.deinit();
    try t.expectEqual(0, (try h.errors(r.scratch(), r.out.items)).len);
    try t.expect(r.cfg.table.opts.check_app_updates);
    const p = project("schemify.opt.check_app_updates = false");
    const out = try runProject(&r, &p);
    try t.expect(
        std.mem.indexOf(u8, (try h.errors(r.scratch(), out))[0], "only your own init.lua") != null,
    );
    try t.expect(r.cfg.table.opts.check_app_updates);
}

test "only the user sets privacy mode" {
    {
        var r = try h.run("");
        defer r.deinit();
        try t.expect(!r.cfg.table.opts.privacy_mode);
    }
    var r = try h.run("schemify.opt.privacy_mode = true");
    defer r.deinit();
    try t.expectEqual(0, (try h.errors(r.scratch(), r.out.items)).len);
    const p = project("schemify.opt.privacy_mode = false");
    const out = try runProject(&r, &p);
    try t.expect(
        std.mem.indexOf(u8, (try h.errors(r.scratch(), out))[0], "only your own init.lua") != null,
    );
    try t.expect(r.cfg.table.opts.privacy_mode);
}
