//! The Settings overlay's records over a real editor, a loaded config and the composed
//! default UI (run from the repository root): the frame, the sections, one control per row,
//! the search filter, a locked row, and nothing once it is closed.

const std = @import("std");
const t = std.testing;
const config = @import("../../../entity/config/config.zig");
const editor = @import("../../../interactor/commands/editor.zig");
const pt = @import("present_test.zig");
const root = @import("../contribution.zig");
const gpa = t.allocator;
const rows = editor.settings_rows;

fn rowOf(key: []const u8) usize {
    for (rows.ORDER, 0..) |o, r| {
        if (std.mem.eql(u8, config.options.OPTIONS[o].key, key)) return r;
    }
    unreachable;
}

fn expectLine(a: []const u8, comptime f: []const u8, args: anytype) !void {
    var buf: [256]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, f, args);
    if (!pt.has(a, line)) {
        std.debug.print("missing: {s}\n", .{line});
        return error.Missing;
    }
}

test "the overlay writes its frame, sections and one control per option" {
    var shell: pt.Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try pt.open(&shell, "ota5t.shcomp");
    defer e.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var reqs: std.ArrayList(config.Request) = .empty;
    const init = "schemify.opt.snap = 5";
    const file = "schemify.opt.show_grid = false\nschemify.opt.theme_mode = \"light\"\n";
    var cfg = try config.Config.fromSource(
        gpa,
        init,
        "/cfg",
        &.{.{ .path = config.settings.FILE, .bytes = file }},
        arena.allocator(),
        &reqs,
    );
    defer cfg.deinit();
    editor.settings_cmd.attach(&e, &cfg);
    var m: root.Model = .init(gpa);
    defer m.deinit();
    try t.expect(!pt.has(try pt.present(&shell, &e, &m), "dialog.settings.row"));
    try pt.run(&e, "view.settings", "");
    const a = try gpa.dupe(u8, try pt.present(&shell, &e, &m));
    defer gpa.free(a);
    try t.expect(pt.has(a, "set dialog.settings.scope.user checked 1\n"));
    try t.expect(pt.has(a, "set dialog.settings.path label \"Saved to lua/settings.lua in your"));
    try t.expect(pt.has(a, "node dialog.settings.nav.all button\n"));
    try t.expect(pt.has(a, "  label \"Canvas\"\n  command settings.group.0\n"));
    // A check box, off and marked modified; a choice with its word on; a number field.
    const grid = rowOf("show_grid");
    try expectLine(a, "node dialog.settings.val.{d} checkbox\n", .{grid});
    try expectLine(a, "  command settings.toggle.{d}\n  checked 0\n", .{grid});
    try expectLine(a, "node dialog.settings.mark.{d} label\n", .{grid});
    try expectLine(a, "node dialog.settings.reset.{d} button\n", .{grid});
    // The modified bar marks the row; a choice is a dropdown of its words.
    const bar = "node dialog.settings.row.{d}.mod panel\n  parent dialog.settings.row.{d}\n" ++
        "  style \"settings-mod-on\"\n";
    try expectLine(a, bar, .{ grid, grid });
    try expectLine(a, "node dialog.settings.val.{d} dropdown\n", .{rowOf("theme_mode")});
    const mode = rowOf("theme_mode");
    try expectLine(a, "  command settings.pick.{d}-1\n  checked 1\n", .{mode});
    try expectLine(a, "  command settings.pick.{d}-0\n  checked 0\n", .{mode});
    // `snap` is set in init.lua: its field is locked and says why.
    const snap = rowOf("snap");
    try expectLine(a, "node dialog.settings.val.{d} text_input\n", .{snap});
    try expectLine(a, "node dialog.settings.lock.{d} label\n", .{snap});
    try t.expect(pt.has(a, "  label \"set in init.lua\"\n"));
    const locked = "  command \"settings.set\"\n  style \"settings-input\"\n  disabled 1\n";
    try t.expect(pt.has(a, locked));
    // The search narrows the list; no match says so.
    try pt.run(&e, "settings.search", "show the grid");
    const found = try pt.present(&shell, &e, &m);
    try t.expect(pt.has(found, "label \"1 setting found\"\n"));
    try expectLine(found, "node dialog.settings.row.{d} panel\n", .{grid});
    try t.expect(!pt.has(found, "dialog.settings.val.0 "));
    // The simulator's row is found by what it says, as the others.
    try pt.run(&e, "settings.search", "only the simulators installed");
    const picker = try pt.present(&shell, &e, &m);
    try t.expect(pt.has(picker, "label \"1 setting found\"\n"));
    try t.expect(pt.has(picker, "node dialog.settings.simpick panel\n"));
    try pt.run(&e, "settings.search", "rule deck");
    try t.expect(pt.has(try pt.present(&shell, &e, &m), "label \"4 settings found\"\n"));
    try pt.run(&e, "settings.search", "zzzz");
    try t.expect(pt.has(try pt.present(&shell, &e, &m), "  label \"No setting matches\"\n"));
    // One section only; then Cancel removes every row.
    try pt.run(&e, "settings.search", "");
    try pt.run(&e, "settings.group", "all");
    try pt.run(&e, "settings.cancel", "");
    try t.expect(!pt.has(try pt.present(&shell, &e, &m), "dialog.settings.row"));
}

test "the Layout section and the simulator picker: each check's program, deck, host, source" {
    var shell: pt.Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try pt.open(&shell, "ota5t.shcomp");
    defer e.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var reqs: std.ArrayList(config.Request) = .empty;
    const user_tools = "schemify.step(\"drc\", { tool = \"magic\", deck = \"/u/drc.tcl\" })\n";
    var cfg = try config.Config.fromSource(
        gpa,
        "schemify.step(\"lvs\", { tool = \"netgen\" })",
        "/cfg",
        &.{.{ .path = config.tools.FILE, .bytes = user_tools }},
        a,
        &reqs,
    );
    defer cfg.deinit();
    const project = "schemify.step(\"erc\", { tool = \"calibre\", deck = \"/cad/erc.rul\", " ++
        "host = \"me@lab1\", setup = \"/cad/setup.sh\" })\n";
    const src: config.Sources = .{
        .root = "/p",
        .files = &.{.{ .path = config.tools.FILE, .bytes = project }},
    };
    try cfg.runProject(&src, a, &reqs);
    editor.settings_cmd.attach(&e, &cfg);
    var m: root.Model = .init(gpa);
    defer m.deinit();
    try pt.run(&e, "view.settings.layout", "");
    const l = try gpa.dupe(u8, try pt.present(&shell, &e, &m));
    defer gpa.free(l);
    try t.expect(pt.has(l, "node dialog.settings.nav.Layout button\n"));
    try t.expect(pt.has(l, "  command settings.group.Layout\n  checked 1\n"));
    try t.expect(pt.has(l, "set dialog.settings.path label \"Saved to lua/tools.lua in your"));
    try t.expect(pt.has(l, "node dialog.settings.section.layout label\n"));
    for ([_][]const u8{ "drc", "erc", "lvs", "pex" }) |c| {
        try expectLine(l, "node dialog.settings.check.{s} panel\n", .{c});
        try expectLine(l, "node dialog.settings.step.{s}-deck text_input\n", .{c});
        try expectLine(l, "node dialog.settings.step.{s}-browse button\n", .{c});
    }
    // DRC: the user's Magic and deck, Modified in the user scope, with Reset.
    try t.expect(pt.has(l, "  label \"Runs on Magic, set by your settings.\"\n"));
    try t.expect(pt.has(l, "node dialog.settings.step.drc-tool-magic item\n" ++
        "  parent dialog.settings.check.drc.tools\n  label \"Magic (not installed)\"\n" ++
        "  command \"settings.step.drc-tool-magic\"\n  checked 1\n"));
    try t.expect(pt.has(l, "node dialog.settings.step.drc-reset button\n"));
    try t.expect(pt.has(l, "  value \"/u/drc.tcl\"\n  command \"settings.step\"\n"));
    // LVS: init.lua's Netgen is locked here; Magic + Netgen is its label.
    try t.expect(pt.has(l, "  label \"Magic + Netgen (not installed)\"\n"));
    try t.expect(pt.has(l, "node dialog.settings.check.lvs.lock label\n" ++
        "  parent dialog.settings.check.lvs.head\n  label \"set in init.lua\"\n"));
    // ERC: the project's Calibre on its host wins; host and setup fields show.
    try t.expect(pt.has(l, "  label \"Runs on Calibre on me@lab1, set by this project's " ++
        "settings.\"\n"));
    try t.expect(pt.has(l, "node dialog.settings.check.erc.lock label\n" ++
        "  parent dialog.settings.check.erc.head\n  label \"the project sets it\"\n"));
    try t.expect(pt.has(l, "node dialog.settings.step.erc-host text_input\n" ++
        "  parent \"dialog.settings.check.erc.host\"\n  value \"me@lab1\"\n"));
    try t.expect(pt.has(l, "  value \"/cad/setup.sh\"\n"));
    try t.expect(!pt.has(l, "node dialog.settings.step.drc-host "));
    // PEX: nothing installed in a test, no step: says so.
    try t.expect(pt.has(l, "  label \"No program that runs it is installed: the " ++
        "Marketplace's Layout page has them.\"\n"));
    // The project scope: ERC's row is the project's own (Modified, Reset), DRC's is not.
    try pt.run(&e, "settings.scope.project", "");
    const p = try gpa.dupe(u8, try pt.present(&shell, &e, &m));
    defer gpa.free(p);
    try t.expect(pt.has(p, "node dialog.settings.step.erc-reset button\n"));
    try t.expect(!pt.has(p, "node dialog.settings.step.drc-reset button\n"));
    const saved = "set dialog.settings.path label \"Saved to lua/tools.lua in this project\"";
    try t.expect(pt.has(p, saved));
    // Simulation: the picker replaces the typed field; nothing installed: ngspice's Install.
    try pt.run(&e, "settings.group.Simulation", "");
    const s = try gpa.dupe(u8, try pt.present(&shell, &e, &m));
    defer gpa.free(s);
    try t.expect(pt.has(s, "node dialog.settings.simpick panel\n"));
    try t.expect(pt.has(s, "  label \"Automatic, set by the default.\"\n"));
    try t.expect(pt.has(s, "node dialog.settings.sim.auto item\n"));
    try t.expect(pt.has(s, "  command \"settings.sim.auto\"\n  checked 1\n"));
    try t.expect(pt.has(s, "  label \"ngspice (not installed)\"\n"));
    try t.expect(pt.has(s, "  command \"view.store.sim:ngspice\"\n"));
    const sim = editor.settings_tools.simulatorRow();
    var buf: [64]u8 = undefined;
    try t.expect(!pt.has(s, try std.fmt.bufPrint(&buf, "node dialog.settings.row.{d} ", .{sim})));
    try t.expect(!pt.has(s, "node dialog.settings.section.layout "));
}
