//! The Settings overlay through `dispatch` on a real editor and a loaded config (run from the
//! repository root): open, change by each control, save (the queued file text), reopen, reset
//! and cancel, the file read back by the config, and the user-only and trust gates.

// tidy: allow-file(allocation-in-loop) fixtures built once per test

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const format = @import("../../../entity/format/format.zig");
const session_mod = @import("../../../entity/session/session.zig");
const config = @import("../../../entity/config/config.zig");
const ed = @import("../editor.zig");
const dispatch = @import("../dispatch.zig");
const apply = @import("../apply.zig");
const rows = @import("../settings_rows.zig");
const settings_cmd = @import("../settings_cmd.zig");
const settings_tools = @import("../settings_tools.zig");
const Editor = ed.Editor;
const Caller = ed.Caller;
const gpa = t.allocator;
const OPTIONS = config.options.OPTIONS;

fn open() !Editor {
    const text = try std.Io.Dir.cwd().readFileAlloc(
        t.io,
        "tests/fixtures/format/ota5t.shcomp",
        gpa,
        .limited(1 << 22),
    );
    defer gpa.free(text);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try doc.project.Project.init(gpa, null, null, 7, &diags);
    errdefer p.deinit(gpa);
    const o = try p.open(gpa, "", "ota5t.shcomp", text, null, &diags);
    gpa.free(o.diags);
    var s = try session_mod.Session.init(gpa, "/p", &.{"/p"});
    errdefer s.deinit(gpa);
    var e: Editor = .init(gpa, p, s);
    errdefer e.deinit();
    try e.session.docs.add(gpa, o.handle, "/p/x", "/p/.schemify/journal/x.journal");
    try e.session.tabs.openTab(gpa, &e.sel, o.handle, .schematic, false);
    e.canvas = .{ .x0 = 0, .y0 = 0, .x1 = 800, .y1 = 600 };
    return e;
}

fn run(e: *Editor, name: []const u8, arg: []const u8, node: []const u8, who: Caller) !void {
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    _ = try dispatch.dispatch(e, &reqs, name, arg, node, who);
}

/// The row number the commands name for option `key`.
fn rowOf(key: []const u8) usize {
    for (rows.ORDER, 0..) |o, r| if (std.mem.eql(u8, OPTIONS[o].key, key)) return r;
    unreachable;
}

fn cmdFor(buf: []u8, base: []const u8, key: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "{s}.{d}", .{ base, rowOf(key) });
}

/// The last queued write's text (the file the writer would replace).
fn lastWrite(e: *const Editor) []const u8 {
    return e.saves.plain.items[e.saves.plain.items.len - 1].bytes;
}

test "open, change by each control, save, reopen, reset, cancel" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var reqs: std.ArrayList(config.Request) = .empty;
    var cfg = try config.Config.fromSource(gpa, "", "/cfg", &.{}, arena.allocator(), &reqs);
    defer cfg.deinit();
    var e = try open();
    defer e.deinit();
    settings_cmd.attach(&e, &cfg);
    try run(&e, "view.settings", "", "", .user);
    try t.expect(e.dialogs.open == .settings);
    try t.expectEqual(config.settings.Scope.user, e.settings.scope);
    var buf: [64]u8 = undefined;
    // A check box: the grid goes off, live and in the file.
    try run(&e, try cmdFor(&buf, "settings.toggle", "show_grid"), "", "", .user);
    try t.expect(!cfg.table.opts.show_grid);
    try t.expect(!e.opts.show_grid);
    try t.expectEqual(@as(usize, 1), e.saves.plain.items.len);
    try t.expectEqualStrings("/cfg/lua/settings.lua", e.saves.plain.items[0].path);
    try t.expect(std.mem.endsWith(u8, lastWrite(&e), "schemify.opt.show_grid = false\n"));
    // A number field: Enter on the node names the row; the value rounds to the units.
    var node: [64]u8 = undefined;
    const snap = try std.fmt.bufPrint(&node, "dialog.settings.val.{d}", .{rowOf("snap")});
    try run(&e, "settings.set", "2.5", snap, .user);
    try t.expectEqual(@as(i32, 2500), e.opts.snap);
    // A choice: `theme_mode` picks the word `light` (index 1).
    const pick = try std.fmt.bufPrint(&buf, "settings.pick.{d}-1", .{rowOf("theme_mode")});
    try run(&e, pick, "", "", .user);
    const file = lastWrite(&e);
    try t.expect(std.mem.indexOf(u8, file, "schemify.opt.theme_mode = \"light\"\n") != null);
    try t.expect(std.mem.indexOf(u8, file, "schemify.opt.snap = 2.5\n") != null);
    // A bad number is the status line and writes nothing more.
    const writes = e.saves.plain.items.len;
    try run(&e, "settings.set", "x", snap, .user);
    try t.expectEqual(writes, e.saves.plain.items.len);
    try t.expectEqualStrings("snap: not a number", e.status());
    // The file read back by a fresh config gives the same values.
    var again = try config.Config.fromSource(
        gpa,
        "",
        "/cfg",
        &.{.{ .path = config.settings.FILE, .bytes = file }},
        arena.allocator(),
        &reqs,
    );
    defer again.deinit();
    try t.expect(cfg.table.opts.eql(&again.table.opts));
    // Cancel closes; reopening shows the rows as modified; Reset drops one from the file.
    try run(&e, "settings.cancel", "", "", .user);
    try t.expect(e.dialogs.open == .none);
    try run(&e, "view.settings.Canvas", "", "", .user);
    try t.expectEqualStrings("Canvas", e.settings.group.?);
    var a2: std.heap.ArenaAllocator = .init(gpa);
    defer a2.deinit();
    const r = try rows.row(a2.allocator(), &cfg, settings_cmd.live(&e), .user, rowOf("snap"));
    try t.expect(r.modified);
    try run(&e, try cmdFor(&buf, "settings.reset", "snap"), "", "", .user);
    try t.expect(std.mem.indexOf(u8, lastWrite(&e), "schemify.opt.snap") == null);
    try t.expectEqual(@as(i32, 10_000), e.opts.snap);
    try run(&e, "settings.done", "", "", .user);
    try t.expect(e.dialogs.open == .none);
}

test "the project's file never takes a user-only option, and the stream cannot write one" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var reqs: std.ArrayList(config.Request) = .empty;
    var cfg = try config.Config.fromSource(gpa, "", "/cfg", &.{}, arena.allocator(), &reqs);
    defer cfg.deinit();
    var e = try open();
    defer e.deinit();
    settings_cmd.attach(&e, &cfg);
    try run(&e, "view.settings", "", "", .user);
    try run(&e, "settings.scope.project", "", "", .user);
    try t.expectEqual(config.settings.Scope.project, e.settings.scope);
    // `store_index` is the person's own: the project scope shows it locked.
    var buf: [96]u8 = undefined;
    const gw = try std.fmt.bufPrint(&buf, "{d} https://x.example", .{rowOf("store_index")});
    try run(&e, "settings.set", gw, "", .user);
    try t.expectEqual(@as(usize, 0), e.saves.plain.items.len);
    try t.expectEqualStrings("store_index: only your own config sets it", e.status());
    // A plain option goes to the project's file, not the user's.
    var plain: [32]u8 = undefined;
    const snap = try std.fmt.bufPrint(&plain, "{d} 5", .{rowOf("snap")});
    try run(&e, "settings.set", snap, "", .user);
    try t.expectEqual(@as(usize, 1), e.saves.plain.items.len);
    try t.expectEqualStrings("/p/lua/settings.lua", e.saves.plain.items[0].path);
    try t.expect(std.mem.endsWith(u8, lastWrite(&e), "schemify.opt.snap = 5\n"));
    // The command stream writes a plain row but never a user-only one.
    try t.expect(settings_cmd.userOnly(gw, ""));
    try t.expect(!settings_cmd.userOnly(snap, ""));
    try run(&e, "settings.scope.user", "", "", .user);
    try run(&e, "settings.set", gw, "", .stream);
    const refused = "settings.set: settings change only from the settings editor";
    try t.expectEqualStrings(refused, e.status());
    try t.expectEqual(@as(usize, 1), e.saves.plain.items.len);
    try run(&e, "settings.set", snap, "", .stream);
    try t.expectEqual(@as(usize, 2), e.saves.plain.items.len);
}

test "without a config the overlay says so and writes nothing" {
    var e = try open();
    defer e.deinit();
    try run(&e, "view.settings", "", "", .user);
    try run(&e, "settings.toggle.0", "", "", .user);
    try t.expectEqualStrings("settings: no config in this session", e.status());
    try t.expectEqual(@as(usize, 0), e.saves.plain.items.len);
}

test "Layout and Simulation: a step per scope, the project's over the user's, files queued" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var reqs: std.ArrayList(config.Request) = .empty;
    const user_tools = "schemify.step(\"drc\", { tool = \"magic\" })\n";
    var cfg = try config.Config.fromSource(
        gpa,
        "schemify.step(\"lvs\", { tool = \"netgen\" })",
        "/cfg",
        &.{.{ .path = config.tools.FILE, .bytes = user_tools }},
        a,
        &reqs,
    );
    defer cfg.deinit();
    var e = try open();
    defer e.deinit();
    settings_cmd.attach(&e, &cfg);
    try run(&e, "view.settings.layout", "", "", .user);
    try t.expectEqualStrings("Layout", e.settings.group.?);
    // A tool button (the node names the spec), then a typed deck: the user's tools file.
    const tool = "dialog.settings.step.pex-tool-klayout";
    try run(&e, "settings.step.pex-tool-klayout", "", tool, .user);
    try t.expectEqualStrings("klayout", cfg.table.steps[3].?.tool);
    try run(&e, "settings.step", "pex/x.lydrc", "dialog.settings.step.pex-deck", .user);
    try t.expectEqualStrings("pex/x.lydrc", cfg.table.steps[3].?.deck);
    const w = e.saves.plain.items[e.saves.plain.items.len - 1];
    try t.expectEqualStrings("/cfg/lua/tools.lua", w.path);
    try t.expect(std.mem.indexOf(u8, w.bytes, "schemify.step(\"pex\", { tool = \"klayout\", " ++
        "deck = \"pex/x.lydrc\" })") != null);
    // init.lua's step is locked in the user scope.
    const before = e.saves.plain.items.len;
    try run(&e, "settings.step", "lvs-tool-klayout", "", .user);
    try t.expectEqualStrings("netgen", cfg.table.steps[2].?.tool);
    try t.expectEqual(before, e.saves.plain.items.len);
    // The project scope: Calibre on a host with its setup script wins over the user's DRC.
    try run(&e, "settings.scope.project", "", "", .user);
    try run(&e, "settings.step", "drc-tool-calibre", "", .user);
    try run(&e, "settings.step", "drc-host me@lab1", "", .user);
    try run(&e, "settings.step", "drc-setup /cad/calibre.sh", "", .user);
    const drc = cfg.table.steps[0].?;
    try t.expectEqualStrings("calibre", drc.tool);
    try t.expectEqualStrings("me@lab1", drc.host);
    try t.expectEqualStrings("/cad/calibre.sh", drc.setup);
    try t.expectEqual(config.settings.Layer.project_settings, cfg.table.steps_src[0]);
    const p = e.saves.plain.items[e.saves.plain.items.len - 1];
    try t.expectEqualStrings("/p/lua/tools.lua", p.path);
    // The written file reads back to the same step in a fresh config's project run.
    var fresh = try config.Config.fromSource(gpa, "", "/cfg", &.{}, a, &reqs);
    defer fresh.deinit();
    const src: config.Sources = .{
        .root = "/p",
        .files = &.{.{ .path = config.tools.FILE, .bytes = p.bytes }},
    };
    try fresh.runProject(&src, a, &reqs);
    try t.expectEqualDeep(drc, fresh.table.steps[0].?);
    // Reset in the project scope: the user's Magic again.
    try run(&e, "settings.step.drc-reset", "", "", .user);
    try t.expectEqualStrings("magic", cfg.table.steps[0].?.tool);
    // Browse: the deck chooser, and its pick back in the project scope's ERC step (a deck
    // with no program is refused: an empty tool turns the check off).
    try run(&e, "settings.step", "erc-deck x.lydrc", "", .user);
    try t.expectEqual(null, cfg.table.steps[1]);
    try run(&e, "settings.step", "erc-tool-klayout", "", .user);
    try run(&e, "settings.step.erc-browse", "", "dialog.settings.step.erc-browse", .user);
    try t.expect(e.dialogs.open == .choose and e.dialogs.open.choose.purpose == .deck);
    // Its Cancel goes back to the settings too.
    try run(&e, "dialog.close", "", "", .user);
    try t.expect(e.dialogs.open == .settings and e.settings.scope == .project);
    try run(&e, "settings.step.erc-browse", "", "dialog.settings.step.erc-browse", .user);
    try settings_tools.deckPicked(&e, "decks/erc.lydrc");
    try t.expect(e.dialogs.open == .settings);
    try t.expectEqual(config.settings.Scope.project, e.settings.scope);
    try t.expectEqualStrings("Layout", e.settings.group.?);
    try t.expectEqualStrings("decks/erc.lydrc", cfg.table.steps[1].?.deck);
    try t.expectEqual(config.settings.Layer.project_settings, cfg.table.steps_src[1]);
    // A bad host is refused, nothing written.
    const n = e.saves.plain.items.len;
    try run(&e, "settings.step", "erc-host -oProxyCommand=x", "", .user);
    try t.expectEqual(n, e.saves.plain.items.len);
    // The simulator: only a listed one (none is installed in a test: `auto` only).
    try run(&e, "settings.sim.xyce", "", "", .user);
    try t.expectEqual(n, e.saves.plain.items.len);
    try run(&e, "settings.scope.user", "", "", .user);
    try run(&e, "settings.sim.auto", "", "", .user);
    try t.expect(std.mem.indexOf(u8, lastWrite(&e), "schemify.opt.simulator = \"auto\"") != null);
    // A plugin or the agent cannot write either.
    try run(&e, "settings.step", "drc-tool-klayout", "", .agent);
    try t.expectEqualStrings("magic", cfg.table.steps[0].?.tool);
}

test "sim.use, a pick on the Layout page, is the check's program until Automatic takes it back" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var reqs: std.ArrayList(config.Request) = .empty;
    var cfg = try config.Config.fromSource(gpa, "", "/cfg", &.{}, arena.allocator(), &reqs);
    defer cfg.deinit();
    var e = try open();
    defer e.deinit();
    settings_cmd.attach(&e, &cfg);
    try run(&e, "sim.use", "", "core.check.use.drc.magic", .user);
    try t.expectEqualStrings("DRC runs with magic", e.status());
    try t.expectEqualStrings("magic", cfg.table.steps[0].?.tool);
    try t.expectEqualStrings("/cfg/lua/tools.lua", e.saves.plain.items[0].path);
    try t.expect(std.mem.endsWith(u8, e.saves.plain.items[0].bytes, MAGIC_DRC));
    try run(&e, "sim.use", "", "core.check.use.drc.netgen", .user);
    try t.expect(std.mem.startsWith(u8, e.status(), "drc: `netgen` does not run drc"));
    try run(&e, "sim.use", "", "core.check.use.drc.auto", .user);
    try t.expectEqualStrings("DRC: Schemify picks its program", e.status());
    try t.expectEqual(null, cfg.table.steps[0]);
}

const MAGIC_DRC = "schemify.step(\"drc\", { tool = \"magic\" })\n";

test "a project's step written by Settings is the program checkWord picks, over the user's" {
    const layout = @import("../../layout/layout.zig");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "klayout", "magic" }) |name| {
        const f = try tmp.dir.createFile(t.io, name, .{ .permissions = .fromMode(0o755) });
        f.close(t.io);
    }
    const bin = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var reqs: std.ArrayList(config.Request) = .empty;
    var cfg = try config.Config.fromSource(
        gpa,
        "",
        "/cfg",
        &.{.{ .path = config.tools.FILE, .bytes = MAGIC_DRC }},
        a,
        &reqs,
    );
    defer cfg.deinit();
    const at: layout.setup.Where = .{ .io = t.io, .table = &cfg.table, .path = bin };
    try t.expectEqualStrings("magic", (try layout.setup.checkWord(a, at, .drc)).?);
    try t.expectEqual(null, try cfg.setStep(.project, .drc, .{ .tool = "klayout" }, a));
    var text: std.ArrayList(u8) = .empty;
    try cfg.project_tools.write(a, &text);
    // Reload: a fresh config and the project's written file.
    var again = try config.Config.fromSource(
        gpa,
        "",
        "/cfg",
        &.{.{ .path = config.tools.FILE, .bytes = MAGIC_DRC }},
        a,
        &reqs,
    );
    defer again.deinit();
    const src: config.Sources = .{
        .root = "/p",
        .files = &.{.{ .path = config.tools.FILE, .bytes = text.items }},
    };
    try again.runProject(&src, a, &reqs);
    const back: layout.setup.Where = .{ .io = t.io, .table = &again.table, .path = bin };
    try t.expectEqualStrings("klayout", (try layout.setup.checkWord(a, back, .drc)).?);
    try t.expectEqual(null, try again.setStep(.project, .drc, null, a));
    try t.expectEqualStrings("magic", (try layout.setup.checkWord(a, back, .drc)).?);
}

test "Settings shows what is on, whoever set it, and Reset brings the default back" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var reqs: std.ArrayList(config.Request) = .empty;
    var cfg = try config.Config.fromSource(gpa, "", "/cfg", &.{}, a, &reqs);
    defer cfg.deinit();
    var e = try open();
    defer e.deinit();
    settings_cmd.attach(&e, &cfg);
    const light = struct {
        fn row(x: *const Editor, in: std.mem.Allocator) !rows.Row {
            return rows.row(in, x.cfg.?, settings_cmd.live(x), .user, rowOf("light"));
        }
    }.row;
    var buf: [64]u8 = undefined;
    // Shift+O and the menu change no file, and the rows follow.
    try run(&e, "view.toggle_colorscheme", "", "", .user);
    try run(&e, "view.ui_zoom_in", "", "", .user);
    try t.expectEqualStrings("Interface size: 110%", e.status());
    try run(&e, "view.settings", "", "", .user);
    try t.expect(e.opts.light);
    try t.expect((try light(&e, a)).control.check and (try light(&e, a)).modified);
    try t.expectEqual(110, settings_cmd.live(&e).now.ui_zoom);
    try run(&e, try cmdFor(&buf, "settings.reset", "light"), "", "", .user);
    try run(&e, try cmdFor(&buf, "settings.reset", "ui_zoom"), "", "", .user);
    try t.expect(!e.opts.light and e.opts.ui_zoom == 100);
    // A light window has a light canvas of its own accord; Reset turns both dark.
    const mode = rowOf("theme_mode");
    try run(&e, try std.fmt.bufPrint(&buf, "settings.pick.{d}-1", .{mode}), "", "", .user);
    try t.expect(e.opts.light and !(try light(&e, a)).modified);
    try run(&e, try std.fmt.bufPrint(&buf, "settings.reset.{d}", .{mode}), "", "", .user);
    try t.expect(!e.opts.light and e.opts.theme_mode == 0);
    // A layer's box takes it off the canvas; its colour is the field's.
    const pins = rowOf("hidden");
    try run(&e, try std.fmt.bufPrint(&buf, "settings.toggle.{d}-5", .{pins}), "", "", .user);
    try t.expectEqual(1 << 5, e.opts.hidden);
    const pal = ed.export_cmd.viewPalette(&e, 0.001);
    try t.expectEqual(0, pal.color[5] & 0xff);
    try t.expectEqual(0xff, pal.color[1] & 0xff);
}
