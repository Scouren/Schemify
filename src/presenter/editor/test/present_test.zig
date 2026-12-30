//! The editor presenter over a real editor and the composed default UI (run from the repository
//! root): the state contribution in the states (idle, context menu, layers, a text tab, a
//! `.shbench` with its kind block), the palette's open/search/run through dispatch, the shell
//! panes, and the session-state rows. Every contribution must parse as live ui records with no
//! rejected line, and `present` must be a projection.

// tidy: allow-file(allocation-in-loop) fixtures built once per test

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const format = @import("../../../entity/format/format.zig");
const ui = @import("../../../entity/ui/ui.zig");
const panes = @import("../../../entity/panes/panes.zig");
const session_mod = @import("../../../entity/session/session.zig");
const config = @import("../../../entity/config/config.zig");
const editor = @import("../../../interactor/commands/editor.zig");
const root = @import("../contribution.zig");
pub const Editor = editor.Editor;
const gpa = t.allocator;

/// The core's own panes (the shell's port embeds it).
const CORE_PANES =
    \\pane explorer Explorer dock left size 240
    \\pane search Search dock left size 240
    \\pane agent Agent dock right size 420
    \\pane checks Checks dock bottom size 200
    \\pane results Results dock bottom size 240
    \\
;

/// The default UI composed alone, and the panes it declares.
pub const Shell = struct {
    strings: ui.Strings = .{},
    base: ui.Contribution = .{},
    tables: ui.UiTables = .{},
    panes: std.ArrayList(panes.docks.Pane) = .empty,

    pub fn init(s: *Shell) !void {
        const default_ui = @import("default_ui");
        const src = default_ui.ui ++ default_ui.keymap ++ CORE_PANES;
        var rej: std.ArrayList(ui.Reject) = .empty;
        defer rej.deinit(gpa);
        try ui.records.parse(gpa, &s.strings, src, &s.base, &rej);
        try t.expectEqual(@as(usize, 0), rej.items.len);
        s.tables = try ui.compose(gpa, &s.strings, &s.base, &.{}, false);
        const p = s.tables.panes.rows.slice();
        for (p.items(.id), p.items(.title), p.items(.dock)) |id, title, dock| {
            try s.panes.append(gpa, .{
                .id = s.strings.get(id),
                .title = s.strings.get(title),
                .dock = switch (dock) {
                    .left => .left,
                    .right => .right,
                    .bottom => .bottom,
                },
            });
        }
    }

    pub fn deinit(s: *Shell) void {
        s.panes.deinit(gpa);
        s.tables.deinit(gpa);
        s.base.deinit(gpa);
        s.strings.deinit(gpa);
    }

    fn inputs(s: *const Shell) root.Inputs {
        return .{ .tables = &s.tables, .strings = &s.strings };
    }
};

fn read(path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(t.io, path, gpa, .limited(1 << 24));
}

/// An editor with one tab on fixture `name` of tests/fixtures/format, over `shell`.
pub fn open(shell: *const Shell, name: []const u8) !Editor {
    var path: [128]u8 = undefined;
    const text = try read(try std.fmt.bufPrint(&path, "tests/fixtures/format/{s}", .{name}));
    defer gpa.free(text);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try doc.project.Project.init(gpa, null, null, 7, &diags);
    errdefer p.deinit(gpa);
    const o = try p.open(gpa, "", name, text, null, &diags);
    gpa.free(o.diags);
    var s = try session_mod.Session.init(gpa, "/p", &.{"/p"});
    errdefer s.deinit(gpa);
    var e: Editor = .init(gpa, p, s);
    errdefer e.deinit();
    try e.session.docs.add(gpa, o.handle, "/p/x", "/p/.schemify/journal/x.journal");
    const prim = std.mem.endsWith(u8, name, "shprim");
    const view: session_mod.View = if (prim) .symbol else .schematic;
    try e.session.tabs.openTab(gpa, &e.sel, o.handle, view, false);
    e.canvas = .{ .x0 = 0, .y0 = 0, .x1 = 800, .y1 = 600 };
    e.ui_strings = &shell.strings;
    e.ui_tables = &shell.tables;
    e.keymap = .{};
    e.panes = shell.panes.items;
    return e;
}

/// Presents `e` and checks the text parses as live records with no rejected line.
pub fn present(shell: *Shell, e: *const Editor, m: *root.Model) ![]const u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try root.present(e, shell.inputs(), m, arena.allocator());
    var c: ui.Contribution = .{};
    defer c.deinit(gpa);
    var rej: std.ArrayList(ui.Reject) = .empty;
    defer rej.deinit(gpa);
    try ui.records.parseLive(gpa, &shell.strings, m.text(), &c, &rej);
    if (rej.items.len > 0) {
        std.debug.print("rejected: {any}\n", .{rej.items[0]});
        return error.Rejected;
    }
    return m.text();
}

pub fn run(e: *Editor, name: []const u8, arg: []const u8) !void {
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    _ = try editor.dispatch.dispatch(e, &reqs, name, arg, "", .user);
}

pub fn has(text: []const u8, line: []const u8) bool {
    return std.mem.indexOf(u8, text, line) != null;
}

test "the contribution is a projection in a fixed order" {
    var shell: Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try open(&shell, "ota5t.shcomp");
    defer e.deinit();
    var m: root.Model = .init(gpa);
    defer m.deinit();
    try e.say("kept");
    const a = try gpa.dupe(u8, try present(&shell, &e, &m));
    defer gpa.free(a);
    try t.expectEqualStrings("kept", e.status());
    try t.expectEqualStrings(a, try present(&shell, &e, &m));
    try t.expect(std.mem.startsWith(u8, a, "remove docs.pane\n"));
    try t.expect(has(a, "set switch.schematic style viewsw-on\n"));
    try t.expect(has(a, "set switch.symbol style viewsw\nset switch.symbol disabled 0\n"));
    try t.expect(has(a, "set status.mode label \"ngspice\"\n"));
    try t.expect(has(a, "  label \"(none)\"\n  disabled 1\n"));
    try t.expect(has(a, "set simulation.show_netlist_after_netlist_command checked 1\n"));
    try t.expect(has(a, "node tools.layout_open item\n"));
    const order = [_][]const u8{
        "remove docs.pane",
        "set switch.docs",
        "remove cell.pane",
        "node tools.layout_open",
        "set waves.op_annotate",
        "set options.auto_join_trim_wires",
        "node file.open_recent",
        "set view.toggle_left",
    };
    var at: usize = 0;
    for (order) |o| {
        const i = std.mem.indexOfPos(u8, a, at, o) orelse return error.OutOfOrder;
        at = i;
    }
}

test "a bench greys out what needs a cell, cached by key" {
    var shell: Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try open(&shell, "ota_ac.shbench");
    defer e.deinit();
    var m: root.Model = .init(gpa);
    defer m.deinit();
    const a = try present(&shell, &e, &m);
    try t.expect(has(a, "set switch.symbol style viewsw-off\nset switch.symbol disabled 1\n"));
    try t.expect(has(a, " disabled 1\nset "));
    try t.expect(has(a, ", and a bench is open\"\n"));
    const key = m.kind.key.?;
    _ = try present(&shell, &e, &m);
    try t.expectEqual(key, m.kind.key.?);
}

test "the context menu, layers and a text tab write their rows" {
    var shell: Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try open(&shell, "ota5t.shcomp");
    defer e.deinit();
    var m: root.Model = .init(gpa);
    defer m.deinit();
    e.showDialog(.{ .ctx = .{ .selected = false } }, "dialog.ctx");
    var a = try present(&shell, &e, &m);
    try t.expect(has(a, "node dialog.ctx.row.0 item\n  parent dialog.ctx\n" ++
        "  label \"Paste\"\n  command edit.paste\n  disabled 1\n" ++
        "  tooltip \"nothing was copied yet\"\n"));
    try t.expect(has(a, "  label \"Insert a part…\"\n  command tools.insert_symbol\n"));
    try t.expect(!has(a, "Add as a design-flow block"));
    e.chat.flow = true;
    a = try present(&shell, &e, &m);
    try t.expect(has(a, "  label \"Add as a design-flow block\"\n  command gate.add_block\n"));
    e.closeDialog();
    // A pane's menu offers the places it is not in, a tab's nothing to close beside the one.
    e.showDialog(.{ .pane_menu = "explorer" }, "dialog.ctx");
    a = try present(&shell, &e, &m);
    try t.expect(has(a, "set dialog.ctx.title label \"Explorer\"\n"));
    try t.expect(!has(a, "view.pane_left.explorer") and has(a, "view.pane_right.explorer"));
    e.closeDialog();
    e.showDialog(.{ .tab_menu = 0 }, "dialog.ctx");
    a = try present(&shell, &e, &m);
    try t.expect(has(a, "  command tab.close_others.0\n  disabled 1\n"));
    e.closeDialog();
    e.showDialog(.layers, "dialog.layers");
    e.opts.hidden = 1 << 5;
    a = try present(&shell, &e, &m);
    try t.expect(has(a, "node dialog.layers.row.5 item\n  parent dialog.layers.list\n" ++
        "  label \"5  Pins\"\n  value bb2200\n  command layers.toggle.5\n  checked 0\n"));
    try t.expect(has(a, "label \"21\"\n  value ffc040\n  command layers.toggle.21\n" ++
        "  checked 1\n"));
    e.opts.layer = 5;
    a = try present(&shell, &e, &m);
    try t.expect(has(a, "set layers.5_pin checked 1\nset layers.5_pin value bb2200\n" ++
        "set layers.6 checked 0\n"));
    try t.expect(!has(a, "layers.row.22"));
    e.closeDialog();
    const v: session_mod.tabs.TextView = .{
        .title = try gpa.dupe(u8, "net.spice"),
        .path = try gpa.dupe(u8, "/p/.schemify/text/net"),
        .body = try gpa.dupe(u8, "* \"x\"\nR1 a b 1k"),
    };
    try e.session.tabs.openTextTab(gpa, &e.sel, v);
    a = try present(&shell, &e, &m);
    try t.expect(has(a, "remove view.switch\n"));
    try t.expect(has(a, "remove canvas\n"));
    try t.expect(has(a, "node textview.body prose\n  parent textview\n"));
    try t.expect(has(a, "  value \"* \\\"x\\\"\\nR1 a b 1k\"\n"));
}

test "the palette lists, ranks and runs as the user" {
    var shell: Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try open(&shell, "ota5t.shcomp");
    defer e.deinit();
    var m: root.Model = .init(gpa);
    defer m.deinit();
    try run(&e, "view.palette", "");
    try t.expect(e.dialogs.open == .palette);
    try t.expect(e.palette.list.len > 100);
    for (e.palette.list) |x| {
        try t.expect(!std.mem.startsWith(u8, x.name, "core."));
        try t.expect(!std.mem.startsWith(u8, x.name, "canvas."));
    }
    var a = try present(&shell, &e, &m);
    const all = try std.fmt.allocPrint(gpa, "node dialog.palette.row.{d} item\n", .{
        e.palette.list.len - 1,
    });
    defer gpa.free(all);
    try t.expect(has(a, all));
    try run(&e, "palette.search", "zzzzqq");
    a = try present(&shell, &e, &m);
    try t.expect(has(a, "label \"No command matches\"\n"));
    try t.expect(has(a, "set dialog.palette.count label \"0 of "));
    for (e.palette.list) |x| try t.expect(!std.mem.eql(u8, x.name, x.title)); // no command's id
    try run(&e, "palette.search", "show grid");
    try t.expect(e.palette.ranked.items.len > 0);
    const first = try gpa.dupe(u8, e.palette.pick(0).?);
    defer gpa.free(first);
    try run(&e, "palette.run", "");
    try t.expect(e.dialogs.open == .none);
    try t.expectEqualStrings(first, e.palette.recent.items[0]);
}

test "the command stream cannot pick from the palette" {
    var shell: Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try open(&shell, "ota5t.shcomp");
    defer e.deinit();
    try run(&e, "view.palette", "");
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    _ = try editor.dispatch.dispatch(&e, &reqs, "palette.run", "0", "", .stream);
    try t.expect(e.dialogs.open == .palette);
    try t.expect(has(e.status(), "palette.run"));
}

test "the shell panes show the outline and the search hits" {
    var shell: Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try open(&shell, "ota5t.shcomp");
    defer e.deinit();
    var m: root.Model = .init(gpa);
    defer m.deinit();
    _ = try e.docks.open(gpa, e.panes, "explorer");
    var a = try present(&shell, &e, &m);
    try t.expect(has(a, "node explorer.pane panel\n  parent dock.left\n"));
    const group = "node explorer.group.0 button\n  parent explorer.group.0.line\n";
    try t.expect(has(a, group ++ "  label \"Cells\"\n"));
    try t.expect(has(a, "node explorer.inst.0 button\n  parent explorer.inst.0.line\n"));
    try t.expect(has(a, "node explorer.section.nets button\n"));
    try t.expect(!has(a, "node explorer.section.pdk button\n")); // no kit: no section
    const title = "node dock.left.title label\n  parent dock.left.bar\n";
    try t.expect(has(a, title ++ "  label \"EXPLORER\"\n"));
    var nets: [editor.shell.OUTLINE_MAX][]const u8 = undefined;
    const d = e.project.doc(e.active().?[0]).?;
    const n = editor.shell.nets(d, &nets);
    try t.expect(n.len > 0);
    try run(&e, "explorer.pick", "");
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    _ = try editor.dispatch.dispatch(&e, &reqs, "explorer.pick", "", "explorer.inst.0", .user);
    try t.expect(std.mem.endsWith(u8, e.status(), " selected"));
    try t.expectEqual(@as(usize, 1), e.selected().len);
    _ = try e.docks.open(gpa, e.panes, "search");
    try run(&e, "search.query", "x");
    try t.expect(e.out.pane_reads.items.len == 1 and e.out.pane_reads.items[0] == .search);
    try editor.shell.searchWith(&e, "zz_none", &.{});
    a = try present(&shell, &e, &m);
    const summary = "node search.summary label\n  parent search.top\n";
    try t.expect(has(a, summary ++ "  label \"No results\"\n"));
    _ = try editor.dispatch.dispatch(&e, &reqs, "explorer.file", "", "explorer.file.3", .user);
    try t.expectEqualStrings("explorer.file: the list changed: click again", e.status());
    _ = try editor.dispatch.dispatch(&e, &reqs, "explorer.file", "", "x", .user);
    try t.expectEqualStrings("explorer.file: answers a click on a file row", e.status());
}

test "the Explorer keeps the project, the kit and the other libraries apart" {
    var shell: Shell = .{};
    try shell.init();
    defer shell.deinit();
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    const manifest = "schemify 1 project\n\nlib cells path .\n" ++
        "lib asap7 path .schemify/pdks/asap7/local/lib/asap7\nlib mine path ../mine\n";
    var p = try doc.project.Project.init(gpa, manifest, null, 7, &diags);
    errdefer p.deinit(gpa);
    const prim = try read("tests/fixtures/cli/pdk/asap7/asap7/nmos_rvt.shprim");
    defer gpa.free(prim);
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(gpa);
    const own = [_]doc.index.File{
        .{ .path = "mos.shprim", .bytes = prim },
        .{ .path = "kit/lib/nmos.shprim", .bytes = prim },
    };
    for ([_][]const u8{ "", "cells", "asap7", "mine" }) |lib| {
        const files: []const doc.index.File = if (lib.len == 0) &own else own[0..1];
        _ = try p.indexLibrary(gpa, lib, "/p", files, &pd);
    }
    const dirs = try gpa.alloc(?[]const u8, p.libs.rows.len);
    defer gpa.free(dirs);
    @memset(dirs, null);
    dirs[0] = "/p";
    dirs[p.libs.find("cells").?] = "/p/.";
    var e: Editor = .init(gpa, p, try session_mod.Session.init(gpa, "/p", dirs));
    defer e.deinit();
    e.ui_strings = &shell.strings;
    e.ui_tables = &shell.tables;
    e.keymap = .{};
    e.panes = shell.panes.items;
    _ = try e.explorer.setKits(gpa, &.{"kit"});
    for ([_][]const u8{ "asap7", "mine" }) |n| {
        e.explorer.open.set(1 + @as(usize, p.libs.find(n).?));
    }
    for ([_]usize{ panes.explorer.Section.libraries.group(), panes.explorer.KIT0 }) |g| {
        e.explorer.open.set(g);
    }
    var m: root.Model = .init(gpa);
    defer m.deinit();
    _ = try e.docks.open(gpa, e.panes, "explorer");
    const B = panes.explorer;
    try e.explorer.badges.set(gpa, &.{.{ "mos.shprim", "M" }}, B.BADGE_CHARS_MAX);
    try e.explorer.agent.set(gpa, &.{.{ "mos.shprim", "+12 -3" }}, B.AGENT_CHARS_MAX);
    const a = try present(&shell, &e, &m);
    // What the agent changes of a file and its version-control letter, each in its colour, on the
    // project's own row and no other library's cell of that name.
    for ([_][3][]const u8{
        .{ "agent.0", "+12", "tree-add" },
        .{ "agent.1", "-3", "tree-del" },
        .{ "mark", "M", "tree-mark-mod" },
    }) |x| {
        const want = try std.fmt.allocPrint(gpa, ".{s} label\n  parent explorer.row.0.line\n" ++
            "  label \"{s}\"\n  style \"{s}\"\n", .{ x[0], x[1], x[2] });
        defer gpa.free(want);
        try t.expect(has(a, want));
        try t.expectEqual(@as(usize, 1), std.mem.count(u8, a, x[2]));
    }
    try t.expect(has(a, "set activity.agent.count label \"1\"\n"));
    // Section headings and group headings, top to bottom.
    var at: usize = 0;
    var buf: [64]u8 = undefined;
    const lib = struct {
        fn id(x: *const Editor, b: []u8, name: []const u8) ![]const u8 {
            const l = x.project.libs.find(name).?;
            return std.fmt.bufPrint(b, "node explorer.group.{d} ", .{1 + @as(u16, l)});
        }
    };
    for ([_][]const u8{
        "node explorer.section.project ",
        "node explorer.group.0 ",
        "node explorer.section.pdk ",
        "asap7",
        "node explorer.group.327 ",
        "node explorer.section.libraries ",
        "mine",
    }) |want| {
        const named = std.mem.eql(u8, want, "asap7") or std.mem.eql(u8, want, "mine");
        const id = if (named) try lib.id(&e, &buf, want) else want;
        at = std.mem.indexOfPos(u8, a, at, id) orelse return error.TestUnexpectedResult;
    }
    // The kit's cell is listed once, under its folder; the alias of the project is not.
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, a, " nmos\"\n"));
    try t.expect(!has(a, try lib.id(&e, &buf, "cells")));
    try t.expectEqual(@as(u16, 327), panes.explorer.KIT0);
}

test "the session-state rows follow the tabs, the tool and the dialog" {
    var shell: Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try open(&shell, "ota5t.shcomp");
    defer e.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const user: config.options.Options = .{};
    var r = try root.state_rows.build(a, &e, &user, "modern", &.{.{ "p.k", "v" }});
    try t.expectEqual(@as(usize, 1), r.tab_doc.items.len);
    try t.expectEqualStrings("x", r.tab_title.items[0]);
    try t.expectEqualSlices(u8, &.{1}, r.tab_active.items);
    try t.expectEqualStrings("idle", r.tool);
    try t.expectEqual(root.state_rows.NONE, r.tool_owner);
    try t.expectEqualStrings(".", r.path);
    try t.expect(r.dialog == null);
    try t.expectEqualStrings("p.k", r.option_name.items[r.option_name.items.len - 1]);
    var theme: ?[]const u8 = null;
    for (r.option_name.items, r.option_value.items) |k, v| {
        if (std.mem.eql(u8, k, "theme")) theme = v;
    }
    try t.expectEqualStrings("modern", theme.?);
    const same = try root.state_rows.build(a, &e, &user, "modern", &.{.{ "p.k", "v" }});
    try t.expect(root.state_rows.eql(&r, &same));
    e.showDialog(.{ .ctx = .{ .selected = true } }, "dialog.ctx");
    r = try root.state_rows.build(a, &e, &user, "modern", &.{});
    try t.expectEqualStrings("ctx", r.dialog.?.kind);
    try t.expectEqualStrings("selected", r.dialog.?.purpose);
    try t.expect(!root.state_rows.eql(&r, &same));
}

test "Enter in a field of the Header dialog is its OK" {
    var shell: Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try open(&shell, "ota5t.shcomp");
    defer e.deinit();
    var m: root.Model = .init(gpa);
    defer m.deinit();
    try run(&e, "properties.edit_header_license_text", "");
    const text = try present(&shell, &e, &m);
    const field = "  value \"amplifier\"\n  command props.ok\n  input field.typed\n";
    try t.expect(has(text, field));
}

test "the status line alone is the one the whole projection writes" {
    var shell: Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try open(&shell, "ota5t.shcomp");
    defer e.deinit();
    var m: root.Model = .init(gpa);
    defer m.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const idle = try expectStatusLine(a, &shell, &e, &m);
    // Each field the line reads, away from its default: the tool, the pointer, the path and
    // the selection.
    try e.session.tabs.pushLevel(gpa, &e.sel, e.active().?[0], .schematic, "x1");
    _ = try e.docks.open(gpa, e.panes, "explorer");
    _ = try present(&shell, &e, &m);
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    _ = try editor.dispatch.dispatch(&e, &reqs, "explorer.pick", "", "explorer.inst.0", .user);
    e.g.tool = .{ .wire = .{ .from = .{ 0, 0 }, .to = .{ 0, 0 }, .drag = true } };
    e.g.pointer = .{ 40, 80 };
    const busy = try expectStatusLine(a, &shell, &e, &m);
    try t.expect(!std.mem.eql(u8, idle, busy));
    try t.expect(has(busy, "Wire  x "));
    try t.expect(has(busy, "  1 selected"));
    try t.expect(has(busy, "  in .x1."));
    // What was said stands beside it, and a refusal in a label of its own.
    try t.expect(has(try present(&shell, &e, &m), " selected\"\nset status.say tooltip "));
    try e.refuse("no");
    const no = try present(&shell, &e, &m);
    try t.expect(has(no, "set status.say label \"\"\n"));
    try t.expect(has(no, "set status.refused label \"no\"\n"));
}

/// Asserts that `guest.statusLine` of `e` is the `status.msg` the whole projection writes;
/// returns the line, in `a`.
fn expectStatusLine(a: std.mem.Allocator, shell: *Shell, e: *Editor, m: *root.Model) ![]const u8 {
    const all = try present(shell, e, m);
    const msg = try root.guest.statusLine(a, e);
    var want: std.Io.Writer.Allocating = .init(gpa);
    defer want.deinit();
    try want.writer.writeAll("set status.msg label ");
    try root.records.quote(&want.writer, msg);
    try want.writer.writeByte('\n');
    try t.expect(has(all, want.written()));
    return msg;
}

test "the contribution splits into tree records and values; the tab is the open cell" {
    var shell: Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try open(&shell, "ota5t.shcomp");
    defer e.deinit();
    var m: root.Model = .init(gpa);
    defer m.deinit();
    const a = try present(&shell, &e, &m);
    try t.expect(has(a, "set tab.0 label \"x\"\nset tab.0 checked 1\n"));
    const parts = try m.split();
    try t.expectEqual(a.len, parts.tree.len + parts.data.len);
    try t.expect(has(parts.data, "set tab.0 label \"x\"\n"));
    try t.expect(has(parts.data, "set activity.explorer checked 0\n"));
    try t.expect(has(parts.tree, "set tab.0 order -1\n"));
    try t.expect(has(parts.tree, "remove docs.pane\n"));
    try t.expect(has(parts.tree, "set switch.schematic style viewsw-on\n"));
    try t.expect(has(parts.tree, "node tools.layout_open item\n  parent menu.tools\n"));
    try t.expect(!has(parts.data, "node ") and !has(parts.data, "remove "));
}
