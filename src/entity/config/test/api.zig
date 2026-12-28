//! Lua source -> the table written directly, the requests of functions and hooks, and each call's
//! negative space.
// tidy: allow-file(line-too-long) the Lua inputs and expected texts are test literals

const std = @import("std");
const h = @import("helpers.zig");
const config = h.config;
const t = std.testing;

const SHA = h.SHA;

test "doc example" {
    var r = try h.run("schemify.opt.snap = 5\nschemify.keymap.set('F5', 'simulation.simulate')");
    defer r.deinit();
    try t.expectEqual(0, r.out.items.len);
    try t.expectEqual(5_000, r.cfg.table.opts.snap);
    try t.expectEqualStrings("simulation.simulate", r.cfg.table.keymaps.items(.target)[0].command);
}

test "lua api equals the table written directly" {
    const src =
        \\schemify.opt.snap = 5
        \\schemify.opt.grid = 25.5
        \\schemify.opt.show_grid = false
        \\schemify.opt.light = true
        \\schemify.keymap.set("Ctrl+S", "file.save", { desc = "save" })
        \\schemify.keymap.set("F5", function() schemify.cmd("simulation.simulate") end)
        \\schemify.keymap.set("Ctrl+S", "file.save_as")
        \\schemify.sim("ngspice", { path = "/opt/ng/bin/ngspice", args = { "-b", "-r", "{raw}", "{netlist}" }, grammar = "/k/my.spgrammar" })
        \\schemify.sim("openvaf", { path = "openvaf-r" })
        \\schemify.sim("espice", { path = "/e/espice", env = { ZIG = "/z/zig", A = "1" } })
        \\schemify.opt.simulator = "espice"
        \\schemify.on("saved", function(ev) end)
        \\schemify.pack.add {
        \\  { src = "https://example.org/u/gmid-lut.git", version = "v1.2.0", grant = { "read_project", "spawn:ngspice" } },
        \\  { url = "https://example.org/eye.wasm", sha256 = "
    ++ SHA ++
        \\", lazy = { cmd = "eye.open", event = { "doc_opened" } } },
        \\  { path = "/dev/plug", name = "dev", fuel = 2000000000 },
        \\  "https://example.org/u/short.git",
        \\}
    ;
    var r = try h.run(src);
    defer r.deinit();
    try h.expectNoRequests(r.out.items);
    const tb = &r.cfg.table;
    var want: config.options.Options = .{};
    want.snap = 5_000;
    want.grid = 25_500;
    want.show_grid = false;
    want.light = true;
    want.simulator = "espice";
    try t.expect(tb.opts.eql(&want));
    var bits: u64 = 0;
    for ([_][]const u8{
        "snap",
        "grid",
        "show_grid",
        "light",
        "simulator",
    }) |k| bits += @as(u64, 1) << @intCast(
        config.options.find(k).?,
    );
    try t.expectEqual(bits, tb.opts_set);
    try t.expectEqualDeep([4]u64{ 0, bits, 0, 0 }, tb.opts_src);
    try t.expectEqual(0, tb.plugin_opts.items.len);
    const km = tb.keymaps.slice();
    try t.expectEqual(2, km.len);
    try t.expectEqualStrings("Ctrl+S", km.items(.chord)[0]);
    try t.expectEqualStrings("F5", km.items(.chord)[1]);
    try t.expectEqualStrings("file.save_as", km.items(.target)[0].command);
    try t.expectEqual(@as(config.FnId, 0), km.items(.target)[1].function);
    try t.expectEqualStrings("", km.items(.description)[0]);
    try t.expectEqualDeep(
        config.table.Sim{ .path = "/opt/ng/bin/ngspice", .args = &.{
            "-b",
            "-r",
            "{raw}",
            "{netlist}",
        }, .grammar = "/k/my.spgrammar" },
        tb.sims[0].?,
    );
    try t.expectEqualDeep(config.table.Sim{ .path = "openvaf-r" }, tb.sims[1].?);
    try t.expectEqualDeep(
        config.table.Sim{ .path = "/e/espice", .env = &.{
            .{ .name = "A", .value = "1" },
            .{ .name = "ZIG", .value = "/z/zig" },
        } },
        tb.sims[3].?,
    );
    for (tb.sims, 0..) |s, i| if (i != 0 and i != 1 and i != 3) try t.expect(s == null);
    try t.expectEqual(3, tb.from_init.items.len);
    for ([_]config.table.SimKind{ .ngspice, .openvaf, .espice }, tb.from_init.items) |k, key| {
        try t.expect(key.eql(.{ .sim = .{ .kind = k } }));
    }
    const p = tb.packs.items;
    try t.expectEqual(4, p.len);
    try t.expectEqualDeep(
        config.table.PackSpec{ .name = "gmid-lut", .source = .{
            .git = .{ .url = "https://example.org/u/gmid-lut.git", .rev = "v1.2.0" },
        }, .grant = &.{ "read_project", "spawn:ngspice" } },
        p[0],
    );
    try t.expectEqualDeep(
        config.table.PackSpec{ .name = "eye", .source = .{
            .url = .{ .url = "https://example.org/eye.wasm", .sha256 = SHA },
        }, .lazy_command = &.{"eye.open"}, .lazy_event = &.{.doc_opened} },
        p[1],
    );
    try t.expectEqualDeep(
        config.table.PackSpec{ .name = "dev", .source = .{
            .path = "/dev/plug",
        }, .fuel = 2_000_000_000 },
        p[2],
    );
    try t.expectEqualDeep(
        config.table.PackSpec{ .name = "short", .source = .{
            .git = .{ .url = "https://example.org/u/short.git" },
        } },
        p[3],
    );
    try t.expectEqualDeep(
        &[_]config.table.Hook{.{ .id = 1, .event = .saved, .function = 1 }},
        tb.hooks.items,
    );
    try t.expect(
        tb.hosts.items.len + tb.pdk_roots.items.len + tb.custom.items.len + tb.builtins_off.items.len + tb.bundles.items.len + tb.groups.items.len + tb.commands.items.len + tb.layouts.items.len == 0,
    );
    const lazy = [_]bool{ p[0].isLazy(), p[1].isLazy(), p[2].isLazy(), p[3].isLazy() };
    try t.expectEqualDeep([_]bool{ false, true, false, false }, lazy);
    var rec: std.ArrayList(u8) = .empty;
    try tb.records(r.scratch(), &rec);
    try t.expectEqualStrings("key Ctrl+S file.save_as\nkey F5 user.lua.0\n", rec.items);
}

test "options read back and defaults hold" {
    var r = try h.run("assert(schemify.opt.snap == 10 and schemify.opt.light == false)\n" ++
        "schemify.opt.grid = 40\nassert(schemify.opt.grid == 40)");
    defer r.deinit();
    try h.expectNoRequests(r.out.items);
    try t.expectEqual(40_000, r.cfg.table.opts.grid);
    try t.expectEqual((config.options.Options{}).snap, r.cfg.table.opts.snap);
    var out: std.ArrayList(config.Request) = .empty;
    const none: config.Sources = .{};
    var clean = try config.Config.load(h.gpa, .clean, &none, .{}, r.scratch(), &out);
    defer clean.deinit();
    try t.expect(out.items.len == 0 and clean.root == null);
    try h.expectDefault(&clean.table);
}

test "canvas options set read back and reject bad values" {
    var r = try h.run("schemify.opt.layer_colors = { [4] = 'ff8000', [1] = '#00CCFF', [21] = '000001' " ++
        "}\n" ++
        "schemify.opt.dim = 0.25\n" ++
        "schemify.opt.line_width = 1.5\n" ++
        "local c = schemify.opt.layer_colors\n" ++
        "assert(c[4] == 'ff8000' and c[1] == '00ccff' and c[21] == '000001' and c[0] == nil)\n" ++
        "assert(schemify.opt.dim == 0.25 and schemify.opt.line_width == 1.5)\n" ++
        "assert(schemify.opt.simulator == 'auto')\n" ++
        "c[5] = '123456' -- a copy: sets nothing\n");
    defer r.deinit();
    try h.expectNoRequests(r.out.items);
    const o = &r.cfg.table.opts;
    var want: config.options.Colors = @splat(null);
    want[1] = 0x0000ccff;
    want[4] = 0x00ff8000;
    want[21] = 1;
    try t.expectEqualDeep(want, o.layer_colors);
    try t.expectEqual(25, o.dim);
    try t.expectEqual(15, o.line_width_tenths);
    const d: config.options.Options = .{};
    try t.expectEqualDeep(@as(config.options.Colors, @splat(null)), d.layer_colors);
    try t.expectEqual(0, d.dim);
    try t.expectEqual(10, d.line_width_tenths);
    const bads = [_][]const u8{
        "schemify.opt.layer_colors = { [22] = 'ff0000' }",
        "schemify.opt.layer_colors = { [-1] = 'ff0000' " ++
            "}",
        "schemify.opt.layer_colors = { [3] = 'red' }",
        "schemify.opt.layer_colors = { [3] = 'ff00000' " ++
            "}",
        "schemify.opt.layer_colors = { x = 'ff0000' }",
        "schemify.opt.layer_colors = 'ff0000'",
        "schemify.opt.dim = 1.5",
        "schemify.opt.dim = -0.1",
        "schemify.opt.dim = 'half'",
        "schemify.opt.line_width = 0",
        "schemify.opt.line_width = 11",
        "schemify.opt.simulator = 'not a name'",
        "schemify.opt.simulator = true",
    };
    for (bads) |bad| {
        var b = try h.run(bad);
        defer b.deinit();
        const e = try h.errors(b.scratch(), b.out.items);
        try t.expectEqual(1, e.len);
        try t.expect(std.mem.indexOf(u8, e[0], "bad value") != null);
        try t.expect(b.cfg.table.opts.eql(&config.options.Options{}));
    }
}

test "functions and hooks return their requests" {
    var r = try h.run("schemify.keymap.set('F5', function() schemify.cmd('simulation.simulate', 'fast') " ++
        "end)\n" ++
        "schemify.on('doc_opened', function(ev) schemify.notify('doc ' .. ev.doc, 'warn') end)\n" ++
        "schemify.on('doc_opened', function(ev) print('second', ev.event) end)\n" ++
        "schemify.on('saved', function() while true do end end)");
    defer r.deinit();
    try h.expectNoRequests(r.out.items);
    const f = r.cfg.table.keymaps.items(.target)[0].function;
    const s = r.scratch();
    var out = r.fresh();
    try r.cfg.call(f, &config.view.NONE, s, out);
    try t.expectEqual(1, out.items.len);
    try t.expectEqualStrings("simulation.simulate", out.items[0].command.name);
    try t.expectEqualStrings("fast", out.items[0].command.args);
    out = r.fresh();
    try r.cfg.fire(.doc_opened, &.{.{ .name = "doc", .value = 7 }}, &config.view.NONE, s, out);
    try t.expectEqual(2, out.items.len);
    try t.expectEqual(.warn, out.items[0].notify.level);
    try t.expectEqualStrings("doc 7", out.items[0].notify.text);
    try t.expectEqual(.info, out.items[1].notify.level);
    try t.expectEqualStrings("second\tdoc_opened", out.items[1].notify.text);
    out = r.fresh();
    try r.cfg.fire(.saved, &.{.{ .name = "doc", .value = 1 }}, &config.view.NONE, s, out);
    try t.expect(
        std.mem.indexOf(
            u8,
            (try h.errors(s, out.items))[0],
            "instruction budget exhausted",
        ) != null,
    );
    out = r.fresh();
    try r.cfg.call(f, &config.view.NONE, s, out);
    try t.expectEqual(1, out.items.len);
    out = r.fresh();
    try r.cfg.fire(.run_done, &.{}, &config.view.NONE, s, out);
    try t.expectEqual(0, out.items.len);
}

test "bad pack specs are reported and dropped" {
    var r = try h.run("schemify.pack.add {\n" ++
        "  { name = 'nosource' },\n" ++
        "  { url = 'https://x/a.wasm', sha256 = 'abc' },\n" ++
        "  { src = 'https://x/b.git', rev = 'r', version = 'v' },\n" ++
        "  { path = '/p', rev = 'main' },\n" ++
        "  { src = 'https://x/c.git', colour = 'red' },\n" ++
        "  { src = 'https://x/d.git', fuel = 5 },\n" ++
        "  { src = 'https://x/e.git', lazy = { event = 'never' } },\n" ++
        "  { builtin = 'gmid', src = 'https://x/f.git' },\n" ++
        "  { builtin = 'gmid', rev = 'v1' },\n" ++
        "  { url = 'https://x/ok.wasm', sha256 = '" ++ SHA ++ "' },\n" ++
        "}");
    defer r.deinit();
    const e = try h.errors(r.scratch(), r.out.items);
    try t.expectEqual(9, e.len);
    for (e) |m| try t.expect(std.mem.startsWith(u8, m, "init.lua:1: pack spec:"));
    try t.expectEqual(1, r.cfg.table.packs.items.len);
    try t.expectEqualStrings("ok", r.cfg.table.packs.items[0].name);
}

test "builtin specs name an embedded package" {
    var r = try h.run("schemify.pack.add { { builtin = 'gmid', grant = { 'read_project' } }, " ++
        "{ builtin = 'interop', name = 'io', fuel = 2000000 }, { builtin = 'nosuch' } }");
    defer r.deinit();
    try t.expectEqual(0, (try h.errors(r.scratch(), r.out.items)).len);
    const p = r.cfg.table.packs.items;
    try t.expectEqual(3, p.len);
    try t.expectEqualStrings("gmid", p[0].name);
    try t.expectEqualStrings("gmid", p[0].source.builtin);
    try t.expectEqualStrings("read_project", p[0].grant[0]);
    try t.expectEqualStrings("builtin", p[0].source.word());
    try t.expectEqualStrings("io", p[1].name);
    try t.expectEqualStrings("interop", p[1].source.builtin);
    try t.expectEqualStrings("nosuch", p[2].source.builtin);
}

test "require reads config modules once" {
    const root = "/cfg/root";
    const files = [_]config.File{
        .{
            .path = "lua/keys/init.lua",
            .bytes = "count = (count or 0) + 1\nreturn { chord = 'F6' }",
        },
        .{ .path = "lua/loop.lua", .bytes = "require('loop')" },
    };
    {
        var r = try h.runIn("local k = require('keys')\nlocal again = require('keys')\n" ++
            "assert(k == again and count == 1)\nschemify.keymap.set(k.chord, 'file.save')", root, &files);
        defer r.deinit();
        try h.expectNoRequests(r.out.items);
        try t.expectEqualStrings("F6", r.cfg.table.keymaps.items(.chord)[0]);
    }
    {
        var r = try h.runIn(
            "schemify.pack.add { { src = '../repo', name = 'r' }, { path = 'plug' } }",
            root,
            &files,
        );
        defer r.deinit();
        try h.expectNoRequests(r.out.items);
        try t.expectEqualStrings("/cfg/root/../repo", r.cfg.table.packs.items[0].source.git.url);
        try t.expectEqualStrings("/cfg/root/plug", r.cfg.table.packs.items[1].source.path);
    }
    {
        var r = try h.runIn(
            "schemify.pack.add { { src = './repo', name = 'r' }, { path = " ++
                "'./a/./plug' }, { path = '../up' } }",
            root,
            &files,
        );
        defer r.deinit();
        try h.expectNoRequests(r.out.items);
        const p = r.cfg.table.packs.items;
        try t.expectEqualStrings("/cfg/root/repo", p[0].source.git.url);
        try t.expectEqualStrings("/cfg/root/a/plug", p[1].source.path);
        try t.expectEqualStrings("/cfg/root/../up", p[2].source.path);
    }
    const cases = [_][2][]const u8{ .{
        "../etc/passwd",
        "bad module name",
    }, .{ "/abs", "bad module name" }, .{ "missing", "not found" }, .{ "loop", "loop requiring" } };
    for (cases) |cs| {
        var a = std.heap.ArenaAllocator.init(h.gpa);
        defer a.deinit();
        var r = try h.runIn(
            try std.fmt.allocPrint(a.allocator(), "require('{s}')", .{cs[0]}),
            root,
            &files,
        );
        defer r.deinit();
        var found = false;
        for (try h.errors(r.scratch(), r.out.items)) |m| found = found or std.mem.indexOf(
            u8,
            m,
            cs[1],
        ) != null;
        try t.expect(found);
    }
}

test "the example config is valid" {
    const src = try std.Io.Dir.cwd().readFileAlloc(
        t.io,
        "tests/fixtures/config/example_init.lua",
        h.gpa,
        .limited(1 << 20),
    );
    defer h.gpa.free(src);
    var r = try h.run(src);
    defer r.deinit();
    try t.expectEqual(0, (try h.errors(r.scratch(), r.out.items)).len);
    try t.expectEqual(2, r.cfg.table.packs.items.len);
    try t.expectEqual(2, r.cfg.table.keymaps.len);
}

test "bad arguments are located errors that set nothing" {
    const cases = [_][2][]const u8{
        .{ "schemify.keymap.set('Ctrl X', 'file.save')", "bad chord `Ctrl X`" },
        .{ "schemify.keymap.set('F5', 'file save')", "bad command name `file save`" },
        .{ "schemify.keymap.set({}, 'file.save')", "bad argument #1 to 'set'" },
        .{ "schemify.cmd('a b')", "bad command name `a b`" },
        .{ "schemify.cmd('x.y', {})", "bad argument #2 to 'cmd' (string expected, got table)" },
        .{ "schemify.notify('hi', 'loud')", "unknown level `loud`" },
        .{ "schemify.notify(nil)", "bad argument #1 to 'notify'" },
        .{ "schemify.sim('ngspice', { args = {} })", "sim `ngspice`: `path` is required" },
        .{
            "schemify.sim('ngspice', { path = 'n', grammar = 'my.txt' })",
            "sim `ngspice`: `grammar` is the path of a simulator's `.spgrammar` file",
        },
        .{
            "schemify.sim('openvaf', { path = 'o', grammar = 'x.spgrammar' })",
            "sim `openvaf`: `grammar` is the path of a simulator's `.spgrammar` file",
        },
        .{ "schemify.pack.add('x')", "bad argument #1 to 'add' (table expected, got string)" },
        .{ "local x = schemify.opt.bogus", "unknown option `bogus`" },
    };
    for (cases) |cs| {
        var r = try h.run(cs[0]);
        defer r.deinit();
        const e = try h.errors(r.scratch(), r.out.items);
        try t.expectEqual(1, e.len);
        if (!std.mem.startsWith(
            u8,
            e[0],
            "init.lua:1: ",
        ) or !std.mem.startsWith(u8, e[0][12..], cs[1])) {
            std.debug.print("{s}: {s}\n", .{ cs[0], e[0] });
            return error.TestUnexpectedResult;
        }
        try t.expectEqual(1, r.out.items.len);
        try h.expectDefault(&r.cfg.table);
    }
    var r = try h.run("schemify.keymap.set('w', 'x.y', { desc = 'wire' })\nschemify.cmd('x.y', 5)");
    defer r.deinit();
    try t.expectEqualStrings("wire", r.cfg.table.keymaps.items(.description)[0]);
    try t.expectEqual(1, r.out.items.len);
    try t.expectEqualStrings("x.y", r.out.items[0].command.name);
    try t.expectEqualStrings("5", r.out.items[0].command.args);
}

test "capacities fail the call past their limit" {
    {
        var r = try h.run("for i = 1, 257 do schemify.cmd('x.y') end");
        defer r.deinit();
        try t.expectEqual(257, r.out.items.len);
        try h.expectTexts(
            &.{"init.lua:1: more than 256 requests in one call"},
            try h.errors(r.scratch(), r.out.items),
        );
    }
    var r = try h.run("for i = 1, 1025 do schemify.on('saved', function() end) end");
    defer r.deinit();
    try h.expectTexts(
        &.{"init.lua:1: more than 1024 hooks"},
        try h.errors(r.scratch(), r.out.items),
    );
    try t.expectEqual(config.table.HOOKS_MAX, r.cfg.table.hooks.items.len);
}

test "calls without a function or a file are errors" {
    var r = try h.run("schemify.on('load', function() end)");
    defer r.deinit();
    try h.expectNoRequests(r.out.items);
    const s = r.scratch();
    var out = r.fresh();
    try r.cfg.call(9, &config.view.NONE, s, out);
    try t.expectEqual(1, out.items.len);
    try t.expect(std.mem.indexOf(u8, (try h.errors(s, out.items))[0], "no function 9") != null);
    const none: config.Sources = .{};
    var clean = try config.Config.load(h.gpa, .clean, &none, .{}, s, r.fresh());
    defer clean.deinit();
    out = r.fresh();
    try clean.call(0, &config.view.NONE, s, out);
    try h.expectTexts(&.{"function 0 called without a config"}, try h.errors(s, out.items));
    out = r.fresh();
    try clean.fire(.load, &.{}, &config.view.NONE, s, out);
    try t.expectEqual(0, out.items.len);
    const missing: config.Sources = .{ .path = "/nonexistent/schemify/init.lua" };
    out = r.fresh();
    var cfg = try config.Config.load(
        h.gpa,
        .{ .file = "/nonexistent/schemify/init.lua" },
        &missing,
        .{},
        s,
        out,
    );
    defer cfg.deinit();
    try h.expectTexts(
        &.{"/nonexistent/schemify/init.lua: cannot read the file"},
        try h.errors(s, out.items),
    );
    try t.expect(cfg.root == null);
    try h.expectDefault(&cfg.table);
}
