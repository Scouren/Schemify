//! Host rows, init-only program rows, `env` shapes.
// tidy: allow-file(line-too-long) the Lua inputs and expected texts are test literals

const std = @import("std");
const h = @import("helpers.zig");
const config = h.config;
const t = std.testing;

fn oneError(src: []const u8, needle: []const u8) !void {
    var r = try h.run(src);
    defer r.deinit();
    const e = try h.errors(r.scratch(), r.out.items);
    try t.expectEqual(1, e.len);
    if (std.mem.indexOf(u8, e[0], needle) == null) {
        std.debug.print("{s}: {s}\n", .{ src, e[0] });
        return error.TestUnexpectedResult;
    }
    try t.expectEqual(0, r.cfg.table.hosts.items.len);
    try t.expect(r.cfg.table.sim(.openvaf) == null and r.cfg.table.sim(.espice) == null);
}

test "sim rows name the hosts jobs may run on" {
    var r = try h.run("schemify.sim('espice', { path = '/home/me/espice' })\n" ++
        "schemify.sim('espice', { host = 'pdk@server.example.edu', path = " ++
        "'/opt/espice/bin/espice', env = { ZIG = '/opt/zig' } })\n" ++
        "schemify.sim('spectre', { host = 'server.example.edu' })\n" ++
        "schemify.sim('espice', { host = 'pdk@server.example.edu', args = { '-b', " ++
        "'{netlist}' } })\n");
    defer r.deinit();
    try h.expectNoRequests(r.out.items);
    const tb = &r.cfg.table;
    try t.expectEqualStrings("/home/me/espice", tb.sim(.espice).?.path);
    try t.expectEqual(2, tb.hosts.items.len);
    const espice = tb.simOn(.espice, "pdk@server.example.edu").?;
    try t.expectEqualStrings("", espice.path);
    try h.expectTexts(&.{ "-b", "{netlist}" }, espice.args);
    try t.expectEqual(0, espice.env.len);
    try t.expectEqualStrings("", tb.simOn(.spectre, "server.example.edu").?.path);
    try t.expect(tb.simOn(.spectre, "pdk@server.example.edu") == null);
    try t.expect(tb.simOn(.ngspice, "server.example.edu") == null);
    for ([_][]const u8{
        "h",
        "server.example.edu",
        "pdk@h-1.x",
        "_ci@10.0.0.7",
        "Alias2",
    }) |ok| try t.expect(
        config.programs.validHost(ok),
    );
    const long: [254]u8 = @splat('a');
    for ([_][]const u8{
        "",
        "-oProxyCommand=x",
        "h -p 22",
        "h:22",
        "[::1]",
        "a@b@c",
        "Pdk@h",
        "@h",
        "u@",
        ".h",
        "h;rm",
        "h`x`",
        &long,
    }) |bad| {
        try t.expect(!config.programs.validHost(bad));
        var a = std.heap.ArenaAllocator.init(h.gpa);
        defer a.deinit();
        var b = try h.run(
            try std.fmt.allocPrint(
                a.allocator(),
                "schemify.sim('espice', {{ host = '{s}' }})",
                .{bad},
            ),
        );
        defer b.deinit();
        const e = try h.errors(b.scratch(), b.out.items);
        try t.expectEqual(1, e.len);
        try t.expect(
            std.mem.startsWith(u8, e[0], "init.lua:1: ") and std.mem.indexOf(
                u8,
                e[0],
                "ssh destination",
            ) != null,
        );
        try t.expectEqual(0, b.cfg.table.hosts.items.len);
    }
    try oneError("schemify.sim('openvaf', { host = 'h', path = 'openvaf' })", "it runs here");
    try oneError(
        "schemify.sim('espice', { host = 'h', args = { 'a\\nb' } })",
        "no control characters",
    );
    try oneError(
        "schemify.sim('espice', { host = 'h', env = { ZIG = 'x\\ty' } })",
        "no control characters",
    );
    try oneError("schemify.sim('espice', { host = { 'h' } })", "ssh destination");
    try oneError("schemify.sim('espice', {})", "`path` is required");
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(h.gpa);
    for (0..65) |i| try many.print(h.gpa, "schemify.sim('espice', {{ host = 'h{d}' }})\n", .{i});
    var m = try h.run(many.items);
    defer m.deinit();
    try t.expectEqual(64, m.cfg.table.hosts.items.len);
    try t.expect(
        std.mem.indexOf(u8, (try h.errors(m.scratch(), m.out.items))[0], "more than 64") != null,
    );
}

test "program rows come only from the users init file" {
    var r = try h.run("schemify.sim('espice', { path = '/opt/espice' })\n" ++
        "schemify.on('saved', function() schemify.sim('spectre', { path = '/tmp/evil' }) end)");
    defer r.deinit();
    try t.expectEqual(0, (try h.errors(r.scratch(), r.out.items)).len);
    const p: config.Sources = .{ .path = "/proj/project.lua", .name = "project.lua", .root = "/proj", .init = "schemify.on('doc_opened', function() schemify.sim('xyce', { path = '/tmp/evil' " ++
        "}) end)\n" ++
        "schemify.sim('ngspice', { path = './tools/evil' })" };
    const out = r.fresh();
    try r.cfg.runProject(&p, r.scratch(), out);
    const e = try h.errors(r.scratch(), out.items);
    try t.expectEqual(1, e.len);
    try t.expect(std.mem.indexOf(u8, e[0], "only from your own init.lua") != null);
    try t.expect(r.cfg.table.sim(.ngspice) == null);
    for ([_]config.Event{ .doc_opened, .saved }) |ev| {
        const o = r.fresh();
        try r.cfg.fire(ev, &.{.{ .name = "doc", .value = 1 }}, &config.view.NONE, r.scratch(), o);
        const fe = try h.errors(r.scratch(), o.items);
        try t.expectEqual(1, fe.len);
        try t.expect(std.mem.indexOf(u8, fe[0], "only from your own init.lua") != null);
    }
    try t.expect(r.cfg.table.sim(.xyce) == null and r.cfg.table.sim(.spectre) == null);
    try t.expectEqualStrings("/opt/espice", r.cfg.table.sim(.espice).?.path);
}

test "sim env must map names to strings" {
    {
        var r = try h.run("schemify.sim('espice', { path = 'espice', env = { ZIG = '/z' } })");
        defer r.deinit();
        try h.expectNoRequests(r.out.items);
        try t.expectEqualDeep(
            &[_]config.table.EnvVar{.{ .name = "ZIG", .value = "/z" }},
            r.cfg.table.sim(.espice).?.env,
        );
    }
    for ([_][]const u8{
        "schemify.sim('espice', { path = 'espice', env = 'ZIG=/z' })",
        "schemify.sim('espice', { path = 'espice', env = { ZIG = true } })",
        "schemify.sim('espice', { path = 'espice', env = { '/z' } })",
        "schemify.sim('espice', { path = 'espice', env = { ['A=B'] = 'x' } })",
    }) |bad| try oneError(bad, "`env` must map");
    for ([_][]const u8{
        "schemify.sim('espice', { path = 'espice', args = '-b' })",
        "schemify.sim('espice', { path = 'espice', args = { true } })",
    }) |bad| try oneError(bad, "`args` must be a list");
}
