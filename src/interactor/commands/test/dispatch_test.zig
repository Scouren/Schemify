//! Dispatch, the guards, the queue and the arms through `dispatch` on a real editor over the format
//! fixtures (run from the repository root). The caller matrix is the
//! (`tests/fixtures/editor/caller_matrix.tsv`): every core command × file kind × caller.

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const format = @import("../../../entity/format/format.zig");
const session_mod = @import("../../../entity/session/session.zig");
const ed = @import("../editor.zig");
const dispatch = @import("../dispatch.zig");
const queue = @import("../queue.zig");
const apply = @import("../apply.zig");
const Editor = ed.Editor;
const Caller = ed.Caller;
const gpa = t.allocator;

/// An editor with one tab on `text` opened as `rel` (a fixture of tests/fixtures/format).
pub fn open(text: []const u8, rel: []const u8) !Editor {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try doc.project.Project.init(gpa, null, null, 7, &diags);
    errdefer p.deinit(gpa);
    const o = try p.open(gpa, "", rel, text, null, &diags);
    gpa.free(o.diags);
    var s = try session_mod.Session.init(gpa, "/p", &.{"/p"});
    errdefer s.deinit(gpa);
    var e: Editor = .init(gpa, p, s);
    errdefer e.deinit();
    try e.session.docs.add(gpa, o.handle, "/p/x", "/p/.schemify/journal/x.journal");
    const view: session_mod.View = if (std.mem.endsWith(u8, rel, "shprim")) .symbol else .schematic;
    try e.session.tabs.openTab(gpa, &e.sel, o.handle, view, false);
    e.canvas = .{ .x0 = 0, .y0 = 0, .x1 = 800, .y1 = 600 };
    return e;
}

/// The text of format fixture `name`; the caller frees it.
pub fn fixture(name: []const u8) ![]u8 {
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "tests/fixtures/format/{s}", .{name});
    return std.Io.Dir.cwd().readFileAlloc(t.io, path, gpa, .limited(1 << 22));
}

fn run(e: *Editor, name: []const u8, arg: []const u8, node: []const u8, who: Caller) !dispatch.Ran {
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    const ran = try dispatch.dispatch(e, &reqs, name, arg, node, who);
    if (reqs.items.len > 0) _ = try apply.applyReqs(e, &reqs);
    return ran;
}

const REFUSALS = [_][]const u8{
    "needs you", "settings change only", "not for plugins", "answers only", "this needs a",
};

test "every core command refuses each caller as recorded" {
    const path = "tests/fixtures/editor/caller_matrix.tsv";
    const tsv = try std.Io.Dir.cwd().readFileAlloc(t.io, path, gpa, .limited(1 << 22));
    defer gpa.free(tsv);
    const files = [_][2][]const u8{
        .{ "ota5t.shcomp", "shcomp" },
        .{ "nfet_01v8.shprim", "shprim" },
        .{ "ota_ac.shbench", "shbench" },
    };
    var texts: [3][]u8 = undefined;
    for (&texts, files) |*x, f| x.* = try fixture(f[0]);
    defer for (texts) |x| gpa.free(x);
    const callers = [_]Caller{ .user, .config, .stream, .{ .plugin = 9 }, .agent };
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, tsv, "\n"), '\n');
    _ = lines.next();
    var rows: usize = 0;
    // A stub's answer is not a run: those commands are collected and held to the baseline.
    while (lines.next()) |line| : (rows += 1) {
        var cols = std.mem.splitScalar(u8, line, '\t');
        const name = cols.next().?;
        const kind = cols.next().?;
        const k = for (files, 0..) |f, i| {
            if (std.mem.eql(u8, f[1], kind)) break i;
        } else unreachable;
        for (callers) |who| {
            const want = cols.next().?;
            var e = try open(texts[k], files[k][0]);
            defer e.deinit();
            _ = try run(&e, name, "", "", who);
            if (std.mem.eql(u8, want, "run")) {
                for (REFUSALS) |r| if (std.mem.indexOf(u8, e.status(), r) != null) {
                    const at = .{ name, kind, @tagName(who), e.status() };
                    std.debug.print("{s} {s} {s}: {s}\n", at);
                    return error.TestUnexpectedResult;
                };
            } else try t.expectEqualStrings(want, e.status());
        }
    }
    try t.expectEqual(@import("../../../entity/commands/cmd.zig").ROWS.len * 3, rows);
}

test "dispatch: unknown names, user commands, plugin events and the plugin gate" {
    const text = try fixture("ota5t.shcomp");
    defer gpa.free(text);
    var e = try open(text, "ota5t.shcomp");
    defer e.deinit();
    _ = try run(&e, "nope.nothing", "", "", .stream);
    try t.expectEqualStrings("nope.nothing: not available yet", e.status());
    try e.commands.setUserRows(gpa, e.frame.allocator(), &.{"Hello"});
    _ = try run(&e, "Hello", "x", "", .agent);
    try t.expectEqualStrings("Hello: a user command runs only for you, not the agent", e.status());
    _ = try run(&e, "Hello", "x", "", .stream);
    try t.expectEqualStrings("Hello", e.out.lua.items[0].name);
    const Rec = @import("../../../entity/keymap/keymap.zig").commands.PluginRecord;
    const rows = [_]Rec{.{ .key = "command git.diff", .owner = 4 }};
    try e.commands.setPluginRows(gpa, e.frame.allocator(), &rows);
    const ran = try run(&e, "git.diff.3", "", "", .user);
    try t.expectEqual(@as(?u32, 4), ran.plugin);
    try t.expectEqualStrings("git.diff", e.out.events.items[0].name);
    try t.expectEqualStrings("3", e.out.events.items[0].arg);
    _ = try run(&e, "tool.plugin", "", "", .{ .plugin = 4 });
    try t.expectEqual(@as(u32, 4), e.g.tool.plugin.owner);
    _ = try run(&e, "cktimg.import", "", "", .stream); // an old name runs as its current one
    try t.expectEqualStrings("netlist.import: not available yet", e.status());
}

test "the modal gate, the view arms and the text dialog" {
    const text = try fixture("ota5t.shcomp");
    defer gpa.free(text);
    var e = try open(text, "ota5t.shcomp");
    defer e.deinit();
    _ = try run(&e, "options.half_snap_threshold", "", "", .user);
    try t.expectEqual(@as(i32, 5000), e.opts.snap);
    _ = try run(&e, "view.set_snap", "x", "", .stream);
    try t.expectEqualStrings("\"x\": not a positive number of units", e.status());
    _ = try run(&e, "view.show_hide.visible_layers", "", "", .user);
    try t.expect(e.dialogs.open == .layers and e.dialogs.light);
    try t.expect(!(try run(&e, "options.double_snap_threshold", "", "", .user)).changed);
    try t.expectEqual(@as(i32, 5000), e.opts.snap);
    _ = try run(&e, "layers.toggle.3", "", "", .user);
    try t.expectEqual(@as(u22, 8), e.opts.hidden);
    _ = try run(&e, "dialog.close", "", "", .user);
    try t.expect(!e.dialogs.modal());
    _ = try run(&e, "symbol.place_net_pin_label", "", "", .user);
    try t.expect(e.dialogs.open == .text);
    _ = try run(&e, "field.typed", "  VOUT ", "dialog.enter_text.input", .user);
    _ = try run(&e, "dialog.enter_text.ok", "", "", .user);
    try t.expectEqualStrings("VOUT", e.g.tool.place.what.label);
    _ = try run(&e, "layers.set_current.30", "", "", .user);
    try t.expectEqualStrings("\"30\": not a layer 0..21", e.status());
    _ = try run(&e, "sim.dialect.xyce", "", "", .stream);
    try t.expectEqualStrings("netlist dialect: xyce", e.status());
}

test "the header dialog commits one undoable edit" {
    const text = try fixture("ota5t.shcomp");
    defer gpa.free(text);
    var e = try open(text, "ota5t.shcomp");
    defer e.deinit();
    const h = e.active().?[0];
    _ = try run(&e, "properties.edit_header_license_text", "", "", .user);
    try t.expectEqualStrings("amplifier", e.dialogs.open.props.fields[2].value);
    _ = try run(&e, "props.field", "opamp", "dialog.props.val.2", .user);
    _ = try run(&e, "props.ok", "", "", .user);
    try t.expectEqualStrings("opamp", e.project.doc(h).?.headerValue("category").?);
    try t.expectEqual(@as(u32, 1), e.session.docs.epochOf(h));
    _ = try run(&e, "edit.undo", "", "", .user);
    try t.expectEqualStrings("amplifier", e.project.doc(h).?.headerValue("category").?);
    _ = try run(&e, "edit.redo", "", "", .user);
    _ = try run(&e, "edit.redo", "", "", .user);
    try t.expectEqualStrings("nothing to redo", e.status());
}

test "close and quit ask about unsaved edits; tabs cycle" {
    const text = try fixture("ota5t.shcomp");
    defer gpa.free(text);
    var e = try open(text, "ota5t.shcomp");
    defer e.deinit();
    _ = try run(&e, "file.clear_schematic", "", "", .user);
    try t.expectEqual(@as(usize, 2), e.session.tabs.tabs.items.len);
    _ = try run(&e, "tab.next", "", "", .user);
    try t.expectEqual(@as(u8, 0), e.session.tabs.active);
    _ = try run(&e, "edit.undo", "", "", .user);
    _ = try run(&e, "properties.edit_header_license_text", "", "", .user);
    _ = try run(&e, "props.field", "x", "dialog.props.val.0", .user);
    _ = try run(&e, "props.ok", "", "", .user);
    _ = try run(&e, "file.quit", "", "", .user);
    try t.expectEqualStrings("Save x before quitting?", e.dialogs.open.ask.title);
    _ = try run(&e, "file.quit", "", "", .user); // again: the question stands
    try t.expect(!e.flags.quit);
    _ = try run(&e, "dialog.close", "", "", .user);
    _ = try run(&e, "file.close_schematic", "", "", .user);
    try t.expectEqualStrings("Save x before closing it?", e.dialogs.open.ask.title);
    _ = try run(&e, "dialog.ask.no", "", "", .user);
    try t.expectEqual(@as(usize, 1), e.session.tabs.tabs.items.len);
    _ = try run(&e, "file.quit", "", "", .user); // what was dirty is gone
    try t.expect(e.flags.quit);
}

test "a tab's own button closes it: the open one stays, and an unsaved one is asked about first" {
    const text = try fixture("ota5t.shcomp");
    defer gpa.free(text);
    var e = try open(text, "ota5t.shcomp");
    defer e.deinit();
    const tabs = &e.session.tabs;
    for (0..3) |_| _ = try run(&e, "tab.new", "", "", .user);
    _ = try run(&e, "tab.close", "", "tab.close.9", .user); // none such
    _ = try run(&e, "tab.close", "", "tab.close.1", .user);
    try t.expectEqual(@as(usize, 3), tabs.tabs.items.len);
    try t.expectEqual(@as(u8, 2), tabs.active); // the last one, as before
    // One with unsaved edits comes to the front, for the question is about it.
    _ = try run(&e, "tab.select", "", "tab.0", .user);
    _ = try run(&e, "properties.edit_header_license_text", "", "", .user);
    _ = try run(&e, "props.field", "x", "dialog.props.val.0", .user);
    _ = try run(&e, "props.ok", "", "", .user);
    _ = try run(&e, "tab.select", "", "tab.2", .user);
    _ = try run(&e, "tab.close", "", "tab.close.0", .user);
    try t.expectEqual(@as(u8, 0), tabs.active);
    try t.expectEqualStrings("Save x before closing it?", e.dialogs.open.ask.title);
    try t.expectEqual(@as(usize, 3), tabs.tabs.items.len);
    _ = try run(&e, "dialog.ask.no", "", "", .user);
    try t.expectEqual(@as(usize, 2), tabs.tabs.items.len);
}

test "a tab's menu: close the others but unsaved ones, its path, another place" {
    const text = try fixture("ota5t.shcomp");
    defer gpa.free(text);
    var e = try open(text, "ota5t.shcomp");
    defer e.deinit();
    const tabs = &e.session.tabs;
    for (0..3) |_| _ = try run(&e, "tab.new", "", "", .user);
    const last = tabs.tabs.items[3].block;
    _ = try run(&e, "tab.move", "3 1", "", .user);
    try t.expectEqual(last, tabs.tabs.items[1].block);
    try t.expectEqual(@as(u8, 1), tabs.active); // it stays the open one
    _ = try run(&e, "tab.move", "3 9", "", .user); // none such
    _ = try run(&e, "tab.copy_path.0", "", "dialog.ctx.row.2", .user);
    try t.expectEqualStrings("/p/x", e.out.clipboard.items);
    _ = try run(&e, "tab.select", "", "tab.0", .user);
    _ = try run(&e, "properties.edit_header_license_text", "", "", .user);
    _ = try run(&e, "props.field", "x", "dialog.props.val.0", .user);
    _ = try run(&e, "props.ok", "", "", .user);
    _ = try run(&e, "tab.close_others.1", "", "dialog.ctx.row.1", .user);
    try t.expectEqual(@as(usize, 2), tabs.tabs.items.len);
    try t.expectEqual(last, tabs.tabs.items[tabs.active].block);
    try t.expectEqualStrings("1 tab with unsaved changes stays open", e.status());
}

test "chat buttons answer their own node" {
    const text = try fixture("ota5t.shcomp");
    defer gpa.free(text);
    var e = try open(text, "ota5t.shcomp");
    defer e.deinit();
    _ = try run(&e, "core.agent.allow.3", "", "core.agent.allow.3", .user);
    try t.expectEqual(@as(usize, 1), e.chat.clicks.items.len);
    _ = try run(&e, "core.agent.allow.3", "", "core.agent.allow.4", .user);
    try t.expectEqualStrings("core.agent.allow: answers only its own button", e.status());
    _ = try run(&e, "core.trust.ok", "", "core.trust", .user);
    try t.expectEqualStrings("core.trust.ok: answers only its dialog's button", e.status());
}

test "the queue: full past 256, answers by ticket" {
    const text = try fixture("ota5t.shcomp");
    defer gpa.free(text);
    var e = try open(text, "ota5t.shcomp");
    defer e.deinit();
    for (0..300) |i| {
        try queue.command(&e, "options.half_snap_threshold", "");
        const full = "options.half_snap_threshold: command queue full";
        if (i >= 256) try t.expectEqualStrings(full, e.status());
    }
    try t.expectEqual(@as(usize, 256), e.q.queued.items.len);
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    _ = try queue.dispatchQueued(&e, &reqs);
    try t.expectEqual(@as(i32, 1), e.opts.snap);
    const a = try queue.agentCommand(&e, "edit.accept_staged", "");
    const b = try queue.commandAnswered(&e, "options.double_snap_threshold", "");
    try t.expectEqual(@as(?[]u8, null), try queue.takeSaid(&e, a));
    _ = try queue.dispatchQueued(&e, &reqs);
    const sa = (try queue.takeSaid(&e, a)).?;
    defer gpa.free(sa);
    try t.expectEqualStrings("edit.accept_staged: needs you (a click or a key), not the agent", sa);
    const sb = (try queue.takeSaid(&e, b)).?;
    defer gpa.free(sb);
    try t.expectEqualStrings("", sb);
    const again = (try queue.takeSaid(&e, b)).?;
    defer gpa.free(again);
    try t.expectEqualStrings("", again);
    try t.expectEqualStrings(sa, e.status());
}
