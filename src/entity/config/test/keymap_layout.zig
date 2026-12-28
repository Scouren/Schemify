//! (chord, when) keying, layouts, the keymap capacity.
// tidy: allow-file(line-too-long) the Lua inputs and expected texts are test literals

const std = @import("std");
const h = @import("helpers.zig");
const config = h.config;
const t = std.testing;
const Layout = config.layout.Layout;

test "keymap rows key on chord and context" {
    var r = try h.run("schemify.keymap.set('w', 'tools.insert_wire')\n" ++
        "schemify.keymap.set('w', 'edit.escape', { when = 'tool.wire' })\n" ++
        "schemify.keymap.del('Ctrl+K')\n" ++
        "schemify.keymap.del('w', { when = 'dialog' })\n" ++
        "schemify.keymap.set('w', 'tools.insert_wire2')\n");
    defer r.deinit();
    try h.expectNoRequests(r.out.items);
    var rec: std.ArrayList(u8) = .empty;
    try r.cfg.table.records(r.scratch(), &rec);
    try t.expectEqualStrings(
        "key w tools.insert_wire2\nkey w edit.escape when tool.wire\nkey Ctrl+K " ++
            "-\nkey w - when dialog\n",
        rec.items,
    );
    var b = try h.run("schemify.keymap.set('w', 'x.y', { when = 'tool.nope' })");
    defer b.deinit();
    try t.expect(
        std.mem.indexOf(
            u8,
            (try h.errors(b.scratch(), b.out.items))[0],
            "`when` must be one of canvas",
        ) != null,
    );
    var c = try h.run("schemify.keymap.del(3 == 4)");
    defer c.deinit();
    try t.expect(
        std.mem.indexOf(
            u8,
            (try h.errors(c.scratch(), c.out.items))[0],
            "bad argument #1 to 'del'",
        ) != null,
    );
    try t.expectEqual(11, config.table.KEY_CONTEXTS.len);
}

test "layouts define validate and replace" {
    var r = try h.run("schemify.layout.define('review', { left = 'explorer', right = 'agent', sizes = { " ++
        "left = 240 } })\n" ++
        "schemify.layout.define('zen', {})\n" ++
        "schemify.layout.define('review', { bottom = 'checks' })\n");
    defer r.deinit();
    try h.expectNoRequests(r.out.items);
    try t.expectEqualDeep(
        &[_]Layout{ .{ .name = "review", .panes = .{ null, null, "checks" } }, .{ .name = "zen" } },
        r.cfg.table.layouts.items,
    );
    for ([_][2][]const u8{
        .{ "schemify.layout.define('a.b', {})", "bad name" },
        .{ "schemify.layout.define('a', { left = 'x.y' })", "bad pane id" },
        .{ "schemify.layout.define('a', { sizes = { left = 0 } })", "outside [1, 4096]" },
        .{ "schemify.layout.define('a', 5)", "bad argument #2" },
    }) |cs| {
        var b = try h.run(cs[0]);
        defer b.deinit();
        try t.expect(
            std.mem.indexOf(u8, (try h.errors(b.scratch(), b.out.items))[0], cs[1]) != null,
        );
        try t.expectEqual(0, b.cfg.table.layouts.items.len);
    }
}

test "saved layouts load after init and save round trips" {
    const files = [_]config.File{.{ .path = config.layout.FILE, .bytes = "schemify.layout.define(\"mine\", { left = \"explorer\" " ++
        "})\n" ++
        "schemify.layout.define(\"saved\", { bottom = \"results\", sizes = { bottom = " ++
        "200 } })\n" }};
    var r = try h.runIn("schemify.layout.define('mine', { right = 'agent' })", "/d", &files);
    defer r.deinit();
    try h.expectNoRequests(r.out.items);
    const ls = r.cfg.table.layouts.items;
    try t.expectEqual(2, ls.len);
    try t.expectEqualStrings("mine", ls[0].name);
    try t.expectEqualStrings("saved", ls[1].name);
    try t.expectEqualStrings("agent", ls[0].panes[1].?);
    var text: std.ArrayList(u8) = .empty;
    const e = (try r.cfg.saveLayout(.{ .name = "mine" }, &text, r.scratch())).?;
    try t.expect(std.mem.indexOf(u8, e, "init.lua") != null);
    const saved: Layout = .{
        .name = "saved",
        .panes = .{ "explorer", null, null },
        .sizes = .{ 300, null, null },
    };
    try t.expectEqual(null, try r.cfg.saveLayout(saved, &text, r.scratch()));
    var notes: std.ArrayList([]const u8) = .empty;
    const back = try config.layout.parse(r.scratch(), text.items, &notes);
    try t.expectEqual(0, notes.items.len);
    var found = false;
    for (back.items) |l| found = found or (std.meta.eql(
        l.sizes,
        saved.sizes,
    ) and std.mem.eql(u8, l.name, "saved") and std.mem.eql(
        u8,
        l.panes[0].?,
        "explorer",
    ));
    try t.expect(found);
    try t.expectEqual(@as(?u16, 300), r.cfg.table.layouts.items[1].sizes[0]);
}

test "keymaps fill to their capacity and rebind in place" {
    var r = try h.run("for i = 1, 4096 do schemify.keymap.set('k' .. i, 'a.b') end\n" ++
        "for i = 1, 4096 do schemify.keymap.set('k' .. i, 'c.d') end\n" ++
        "schemify.keymap.set('k1', 'e.f', { when = 'dialog' })");
    defer r.deinit();
    try h.expectTexts(
        &.{"init.lua:3: more than 4096 keymaps"},
        try h.errors(r.scratch(), r.out.items),
    );
    const km = r.cfg.table.keymaps.slice();
    try t.expectEqual(4096, km.len);
    try t.expectEqualStrings("k1", km.items(.chord)[0]);
    try t.expectEqualStrings("k4096", km.items(.chord)[4095]);
    for (km.items(.when)) |w| try t.expect(w == .none);
    var r2 = try h.run("for i = 1, 4095 do schemify.keymap.set('k' .. i, 'a.b') end\n" ++
        "schemify.keymap.set('k1', 'e.f', { when = 'dialog' })\n" ++
        "schemify.keymap.set('k1', 'g.h', { when = 'dialog' })");
    defer r2.deinit();
    try t.expectEqual(0, (try h.errors(r2.scratch(), r2.out.items)).len);
    try t.expectEqual(4096, r2.cfg.table.keymaps.len);
    try t.expect(r2.cfg.table.keymaps.items(.when)[4095] == .dialog);
}
