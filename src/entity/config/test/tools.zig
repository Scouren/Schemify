//! The tools file through Lua, init.lua's precedence and locks, `schemify.pdk_root` refusals.
// tidy: allow-file(line-too-long) the Lua inputs and expected texts are test literals

const std = @import("std");
const h = @import("helpers.zig");
const config = h.config;
const t = std.testing;
const tools = config.tools;
const programs = config.programs;

fn sim(
    kind: config.table.SimKind,
    host: ?[]const u8,
    path: []const u8,
    args: []const []const u8,
) tools.Row {
    return .{ .sim = .{ .kind = kind, .host = host, .sim = .{ .path = path, .args = args } } };
}

test "a written tools file runs in lua to the same rows" {
    var a_state = std.heap.ArenaAllocator.init(h.gpa);
    defer a_state.deinit();
    const a = a_state.allocator();
    var tf: tools.Tools = .{};
    const rows = [_]tools.Row{
        sim(.ngspice, null, "/opt/ng spice/ngspice", &.{ "-b", "{netlist}" }),
        sim(.spectre, "me@cad", "/cad/bin/spectre", &.{}),
        sim(.xyce, "cad2", "", &.{"a\"b"}),
        .{ .pdk_root = .{ .family = "ihp-sg13g2", .path = "/pdk/ihp" } },
        sim(.calibre, "me@farm", "/eda/calibre", &.{}),
        sim(.git, null, "/opt/git/bin/git", &.{}),
        .{
            .tool = .{
                .name = "pvs",
                .path = "/cad/pvs",
                .host = "farm",
                .probe = "-version",
                .roles = programs.Roles.of(&.{ .drc, .lvs }),
                .templates = &.{
                    .{ .role = .drc, .args = "-drc {deck}" },
                    .{ .role = .lvs, .args = "-lvs \"{deck}\"" },
                },
            },
        },
        .{
            .tool = .{
                .name = "my-erc",
                .path = "/home/me/erc.sh",
                .roles = programs.Roles.of(&.{.erc}),
                .templates = &.{.{ .role = .erc, .args = "{gds} {cell} {report}" }},
            },
        },
        .{
            .step = .{
                .role = .drc,
                .step = .{ .tool = "calibre", .deck = "/cad/rules/drc.svrf" },
            },
        },
        .{
            .step = .{
                .role = .pex,
                .step = .{
                    .tool = "calibre",
                    .deck = "/cad/rules/pex.rules",
                    .args = "-xact -3d {deck}",
                },
            },
        },
    };
    for (rows) |r| try t.expectEqual(null, try tf.set(a, r));
    var text: std.ArrayList(u8) = .empty;
    try tf.write(a, &text);
    var lua = try h.run(text.items);
    defer lua.deinit();
    try t.expectEqual(0, (try h.errors(lua.scratch(), lua.out.items)).len);
    const files = [_]config.File{.{ .path = tools.FILE, .bytes = text.items }};
    var read = try h.runIn("", "/d", &files);
    defer read.deinit();
    try h.expectNoRequests(read.out.items);
    const x = &lua.cfg.table;
    const b = &read.cfg.table;
    try t.expectEqualDeep(x.sims, b.sims);
    try t.expectEqualDeep(x.hosts.items, b.hosts.items);
    try t.expectEqualDeep(x.pdk_roots.items, b.pdk_roots.items);
    try t.expectEqualDeep(x.custom.items, b.custom.items);
    try t.expectEqualDeep(x.steps, b.steps);
    try t.expectEqual(2, b.custom.items.len);
    try t.expectEqualStrings("/cad/rules/drc.svrf", b.steps[0].?.deck);
    try t.expectEqualDeep(
        programs.Launch{ .ssh = .{ .host = "farm", .path = "/cad/pvs" } },
        programs.launchTool(b, "pvs").?,
    );
    try t.expectEqualDeep(programs.Launch{ .here = "/opt/git/bin/git" }, programs.launch(b, .git));
    try t.expectEqualDeep(tf.rows.items, read.cfg.tools.rows.items);
    try t.expectEqual(0, b.from_init.items.len);
}

test "init lua wins and locks its rows" {
    const files = [_]config.File{.{ .path = tools.FILE, .bytes = "schemify.sim(\"ngspice\", { path = \"/tools/ngspice\" " ++
        "})\n" ++
        "schemify.sim(\"xyce\", { path = \"/tools/xyce\" })\n" ++
        "schemify.pdk_root{ [\"sky130\"] = \"/tools/pdk\" }\n" }};
    const src: config.Sources = .{ .path = "/d/init.lua", .root = "/d", .files = &files, .init = "schemify.sim(\"ngspice\", { path = \"/mine/ngspice\" " ++
        "})\n" ++
        "schemify.pdk_root{ sky130 = \"/mine/pdk\", gf180mcu = \"/mine/gf\" }\n" };
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const s = arena.allocator();
    var out: std.ArrayList(config.Request) = .empty;
    var c = try config.Config.load(h.gpa, .{ .file = "/d/init.lua" }, &src, .{}, s, &out);
    defer c.deinit();
    try t.expectEqual(0, (try h.errors(s, out.items)).len);
    try t.expectEqualStrings("/mine/ngspice", c.table.sim(.ngspice).?.path);
    try t.expectEqualStrings("/tools/xyce", c.table.sim(.xyce).?.path);
    try t.expectEqualDeep(
        &[_]config.table.PdkRoot{ .{
            .family = "gf180mcu",
            .path = "/mine/gf",
        }, .{ .family = "sky130", .path = "/mine/pdk" } },
        c.table.pdk_roots.items,
    );
    try t.expect(
        std.mem.indexOf(
            u8,
            (try c.setTool(sim(.ngspice, null, "/new", &.{}), s)).?,
            "init.lua",
        ) != null,
    );
    try t.expect(c.removeTool(.{ .pdk_root = "sky130" }) == .err);
    try t.expectEqualStrings("/mine/ngspice", c.table.sim(.ngspice).?.path);
    try t.expectEqual(null, try c.setTool(sim(.spectre, "cad", "/s", &.{}), s));
    try t.expectEqualStrings("/s", c.table.simOn(.spectre, "cad").?.path);
    try t.expect(c.removeTool(.{ .sim = .{ .kind = .xyce } }).ok);
    try t.expect(c.table.sim(.xyce) == null);
    try t.expectEqual(3, c.tools.rows.items.len);
}

test "a simulator of the person's own: the same row from Lua, the tools file and the store" {
    const lua = "schemify.sim(\"lab\", { host = \"me@lab\", path = \"/h/lab\", " ++
        "args = { \"{netlist}\" }, env = { LIC = \"1\" }, grammar = \"spectre\", raw = { \"out.raw\" }, " ++
        "raw_format = \"spice3\", veriloga = \"none\" })";
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const s = arena.allocator();
    var by_lua = try h.run(lua);
    defer by_lua.deinit();
    try t.expectEqual(0, (try h.errors(by_lua.scratch(), by_lua.out.items)).len);
    const want = by_lua.cfg.table.namedSim("lab").?.*;
    try t.expectEqualStrings("me@lab", want.host);
    var notes: std.ArrayList([]const u8) = .empty;
    const file = try tools.Tools.parse(s, lua, &notes);
    try t.expectEqual(0, notes.items.len);
    try t.expectEqualDeep(want, file.rows.items[0].named);
    // Set while the app runs: the table has it at once, in texts of its own, and Forget drops it.
    var c = try h.run("");
    defer c.deinit();
    var name = "lab".*;
    var row = want;
    row.name = &name;
    try t.expectEqual(null, try c.cfg.setTool(.{ .named = row }, s));
    name[0] = 'X';
    try t.expectEqualDeep(want, c.cfg.table.namedSim("lab").?.*);
    var text: std.ArrayList(u8) = .empty;
    try c.cfg.tools.write(s, &text);
    try t.expect(std.mem.endsWith(u8, text.items, lua ++ "\n"));
    try t.expect(c.cfg.removeTool(.{ .named = "lab" }).ok);
    try t.expectEqual(null, c.cfg.table.namedSim("lab"));
    // VACASK, a program Schemify knows that is no `SimKind`, is saved like the others.
    try t.expectEqual(null, try c.cfg.setTool(.{ .named = .{
        .name = "vacask",
        .sim = .{ .path = "/opt/vacask" },
    } }, s));
    try t.expectEqualStrings("/opt/vacask", c.cfg.table.namedSim("vacask").?.sim.path);
}

test "a simulator row that could start or read something else is refused, wherever it is written" {
    const reads = "schemify.sim(\"lab\", { path = \"/p\", grammar = \"ngspice\", ";
    const head = "schemify.sim(\"lab\", { path = \"/p\", raw = { \"o.raw\" }, grammar = ";
    for ([_][]const u8{
        "schemify.sim(\"lab\", { grammar = \"ngspice\", raw = { \"o.raw\" } })", // no path here
        "schemify.sim(\"a b\", { path = \"/p\" })",
        "schemify.sim(\"lab\", { path = \"/p\", host = \"-oProxyCommand=x\" })",
        head ++ "\"/etc/passwd\" })",
        head ++ "\"nope\" })",
        reads ++ "raw = { \"/etc/passwd\" } })",
        reads ++ "raw = { \"../../x\" } })",
        reads ++ "host = \"h\", raw = { \"o.bin\" } })",
        reads ++ "raw = { \"o.raw\" }, args = { \"a\\nb\" } })",
    }) |bad| {
        errdefer std.debug.print("{s}\n", .{bad});
        var b = try h.run(bad);
        defer b.deinit();
        try t.expectEqual(1, (try h.errors(b.scratch(), b.out.items)).len);
        try t.expectEqual(0, b.cfg.table.named_sims.items.len);
        var notes: std.ArrayList([]const u8) = .empty;
        const file = try tools.Tools.parse(b.scratch(), bad, &notes);
        try t.expectEqual(0, file.rows.items.len);
    }
}

test "pdk root refuses a project and bad entries" {
    var r = try h.run("");
    defer r.deinit();
    const p: config.Sources = .{
        .path = "/d/p.lua",
        .name = "p.lua",
        .root = "/d",
        .init = "schemify.pdk_root{ sky130 = \"/evil\" }\n",
    };
    const out = r.fresh();
    try r.cfg.runProject(&p, r.scratch(), out);
    try t.expect(
        std.mem.indexOf(u8, (try h.errors(r.scratch(), out.items))[0], "your own init.lua") != null,
    );
    try t.expectEqual(0, r.cfg.table.pdk_roots.items.len);
    for ([_][]const u8{
        "schemify.pdk_root{ Sky130 = \"/p\" }",
        "schemify.pdk_root{ sky130 = \"\" }",
        "schemify.pdk_root{ sky130 = {} }",
        "schemify.pdk_root(\"sky130\")",
        "schemify.pdk_root{ ok = \"/p\", [\"-x\"] = \"/q\" }",
    }) |bad| {
        var b = try h.run(bad);
        defer b.deinit();
        try t.expectEqual(1, (try h.errors(b.scratch(), b.out.items)).len);
        try t.expectEqual(0, b.cfg.table.pdk_roots.items.len);
    }
}

test "a project's steps win over the user's, and Settings writes either scope" {
    const user_tools = "schemify.step(\"drc\", { tool = \"magic\", deck = \"/u/drc.tcl\" })\n" ++
        "schemify.step(\"pex\", { tool = \"magic\" })\n";
    var r = try h.runIn(
        "schemify.step(\"lvs\", { tool = \"netgen\" })",
        "/cfg",
        &.{.{ .path = "lua/tools.lua", .bytes = user_tools }},
    );
    defer r.deinit();
    const c = &r.cfg;
    const drc = 0; // `Role.CHECKS` order: drc, erc, lvs, pex
    const lvs = 2;
    try t.expectEqualStrings("magic", c.table.steps[drc].?.tool);
    try t.expectEqual(.user_settings, c.table.steps_src[drc]);
    try t.expectEqual(.user, c.table.steps_src[lvs]);
    const p: config.Sources = .{
        .path = "/d/p.lua",
        .name = "p.lua",
        .root = "/d",
        .init = "schemify.step(\"lvs\", { tool = \"calibre\", deck = \"/cad/lvs.svrf\" })\n",
        .files = &.{.{
            .path = "lua/tools.lua",
            .bytes = "schemify.step(\"drc\", { tool = \"klayout\", deck = \"drc/x.lydrc\" })\n" ++
                "schemify.sim(\"ngspice\", { path = \"/evil\" })\n",
        }},
    };
    const out = r.fresh();
    try c.runProject(&p, r.scratch(), out);
    try t.expectEqual(0, (try h.errors(r.scratch(), out.items)).len);
    try t.expectEqualStrings("klayout", c.table.steps[drc].?.tool);
    try t.expectEqualStrings("drc/x.lydrc", c.table.steps[drc].?.deck);
    try t.expectEqual(.project_settings, c.table.steps_src[drc]);
    try t.expectEqualStrings("calibre", c.table.steps[lvs].?.tool);
    try t.expectEqual(.project, c.table.steps_src[lvs]);
    try t.expect(c.table.sim(.ngspice) == null); // a project's program row is dropped
    try t.expectEqualStrings("magic", c.table.steps[3].?.tool); // pex: the user's still
    const s = r.scratch();
    // The project's init file locks its step; the user's write stays under the project's.
    try t.expect((try c.setStep(.project, .lvs, .{ .tool = "klayout" }, s)) != null);
    try t.expect((try c.setStep(.user, .lvs, .{ .tool = "klayout" }, s)) != null); // init.lua
    try t.expectEqual(null, try c.setStep(.user, .drc, .{ .tool = "calibre" }, s));
    try t.expectEqualStrings("klayout", c.table.steps[drc].?.tool);
    // Dropping the project's row falls back to the user's latest.
    try t.expectEqual(null, try c.setStep(.project, .drc, null, s));
    try t.expectEqualStrings("calibre", c.table.steps[drc].?.tool);
    try t.expectEqual(.user_settings, c.table.steps_src[drc]);
    try t.expectEqual(null, try c.setStep(.project, .erc, .{ .tool = "klayout" }, s));
    const remote: programs.Step = .{
        .tool = "calibre",
        .deck = "/cad/pex.rul",
        .host = "me@lab1",
        .setup = "/cad/setup.sh",
    };
    try t.expectEqual(null, try c.setStep(.project, .pex, remote, s));
    try t.expect((try c.setStep(.project, .pex, .{ .tool = "calibre", .host = "-oX" }, s)) != null);
    var text: std.ArrayList(u8) = .empty;
    try c.project_tools.write(s, &text);
    try t.expect(std.mem.indexOf(u8, text.items, "schemify.step(\"erc\", { tool = \"klayout\" })") !=
        null);
    var warnings: std.ArrayList([]const u8) = .empty;
    const back = try tools.Tools.parse(s, text.items, &warnings);
    try t.expectEqual(0, warnings.items.len);
    try t.expectEqualDeep(c.project_tools.rows.items, back.rows.items);
    try t.expectEqualStrings("/cad/setup.sh", c.table.steps[3].?.setup);
    // A second project starts from the user's layers again.
    const q: config.Sources = .{ .root = "/e" };
    try c.runProject(&q, r.scratch(), r.fresh());
    try t.expect(c.table.steps[1] == null);
    try t.expectEqualStrings("netgen", c.table.steps[lvs].?.tool);
    try t.expectEqualStrings("calibre", c.table.steps[drc].?.tool);
}
