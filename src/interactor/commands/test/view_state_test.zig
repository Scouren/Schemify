//! Named layouts, themes, UI zoom and the update check's editor side through `dispatch` on a
//! real editor and a loaded config (run from the repository root): a layout saved by name
//! lands in `lua/layouts.lua` and brings its docks and sizes back, a theme pick and the zoom
//! keep their view state in `<state>/view` and read it back under the config's own values,
//! and `help.check_updates` asks once and shows the answer it is given.

// tidy: allow-file(allocation-in-loop) fixtures built once per test

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const format = @import("../../../entity/format/format.zig");
const session_mod = @import("../../../entity/session/session.zig");
const config = @import("../../../entity/config/config.zig");
const panes_mod = @import("../../../entity/panes/panes.zig");
const ed = @import("../editor.zig");
const dispatch = @import("../dispatch.zig");
const apply = @import("../apply.zig");
const settings_cmd = @import("../settings_cmd.zig");
const theme_cmd = @import("../theme_cmd.zig");
const update_cmd = @import("../update_cmd.zig");
const Editor = ed.Editor;
const Caller = ed.Caller;
const gpa = t.allocator;

const PANES = [_]panes_mod.docks.Pane{
    .{ .id = "explorer", .title = "Explorer", .dock = .left },
    .{ .id = "agent", .title = "Agent", .dock = .right },
    .{ .id = "checks", .title = "Checks", .dock = .bottom },
};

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
    e.panes = &PANES;
    return e;
}

fn run(e: *Editor, name: []const u8, arg: []const u8, who: Caller) !void {
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    _ = try dispatch.dispatch(e, &reqs, name, arg, "", who);
}

fn lastWrite(e: *const Editor) ed.saving.Plain {
    return e.saves.plain.items[e.saves.plain.items.len - 1];
}

test "a layout saved by name brings its docks and sizes back" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var reqs: std.ArrayList(config.Request) = .empty;
    var cfg = try config.Config.fromSource(gpa, "", "/cfg", &.{}, arena.allocator(), &reqs);
    defer cfg.deinit();
    var e = try open();
    defer e.deinit();
    settings_cmd.attach(&e, &cfg);
    _ = try e.docks.open(gpa, e.panes, "explorer");
    _ = try e.docks.open(gpa, e.panes, "checks");
    e.dock_size.px = .{ 300, null, 180 };
    // "Save layout as..." asks a name, then writes the layouts file whole.
    try run(&e, "view.layout_save", "", .user);
    try t.expect(e.dialogs.open == .text);
    try run(&e, "dialog.enter_text.ok", "two-dock", .user);
    try t.expect(e.dialogs.open == .none);
    const w = lastWrite(&e);
    try t.expectEqualStrings("/cfg/lua/layouts.lua", w.path);
    try t.expect(std.mem.indexOf(u8, w.bytes, "schemify.layout.define(\"two-dock\", { left = " ++
        "\"explorer\", bottom = \"checks\", sizes = { left = 300, bottom = 180 } })\n") != null);
    try t.expectEqualStrings("layout two-dock saved: View, Layouts opens it", e.status());
    try t.expectEqual(@as(usize, 1), cfg.table.layouts.items.len);
    try t.expectEqual(@as(usize, 1), e.palette_extra.len);
    try t.expectEqualStrings("view.layout.two-dock", e.palette_extra[0][0]);
    try t.expectEqualStrings("Layout: two-dock", e.palette_extra[0][1]);
    // Close the docks, then apply the layout: its panes and sizes return.
    try run(&e, "view.zen", "", .user);
    try t.expect(e.docks.shown(.left) == null);
    try run(&e, "view.layout.two-dock", "", .user);
    try t.expectEqualStrings("explorer", e.docks.shown(.left).?);
    try t.expectEqualStrings("checks", e.docks.shown(.bottom).?);
    try t.expect(e.docks.shown(.right) == null);
    try t.expectEqual(@as(?u16, 300), e.dock_size.want[0]);
    try t.expectEqual(@as(?u16, null), e.dock_size.want[1]);
    try t.expectEqual(@as(?u16, 180), e.dock_size.want[2]);
    try t.expect(e.zen == null);
    // The file read back by a fresh config defines the same layout.
    var again = try config.Config.fromSource(
        gpa,
        "",
        "/cfg",
        &.{.{ .path = config.layout.FILE, .bytes = w.bytes }},
        arena.allocator(),
        &reqs,
    );
    defer again.deinit();
    try t.expectEqualStrings("two-dock", again.table.layouts.items[0].name);
    try t.expectEqual(@as(?u16, 300), again.table.layouts.items[0].sizes[0]);
}

test "a layout's name becomes one word, it is deleted by it, and an unknown one is said" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var reqs: std.ArrayList(config.Request) = .empty;
    var cfg = try config.Config.fromSource(gpa, "", "/cfg", &.{}, arena.allocator(), &reqs);
    defer cfg.deinit();
    var e = try open();
    defer e.deinit();
    settings_cmd.attach(&e, &cfg);
    try run(&e, "view.layout_save", "", .user);
    try run(&e, "dialog.enter_text.ok", "two words", .user);
    try t.expectEqualStrings("layout two-words saved: View, Layouts opens it", e.status());
    try t.expectEqual(1, cfg.table.layouts.items.len);
    try run(&e, "view.layout_save", "", .user);
    try run(&e, "dialog.enter_text.ok", " ?", .user);
    try t.expectEqualStrings("a layout's name needs a letter or a digit", e.status());
    try run(&e, "view.layout_delete.two-words", "", .user);
    try t.expectEqualStrings("layout two-words deleted", e.status());
    try t.expectEqual(0, cfg.table.layouts.items.len + e.palette_extra.len);
    try t.expect(std.mem.indexOf(u8, lastWrite(&e).bytes, "two-words") == null);
    try run(&e, "view.layout_delete.two-words", "", .user);
    try t.expectEqualStrings("no saved layout is named \"two-words\"", e.status());
    try run(&e, "view.layout.nope", "", .user);
    try t.expectEqualStrings("view.layout: no layout named \"nope\"", e.status());
}

test "a theme pick and the zoom keep the view state; the config's own values win" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var reqs: std.ArrayList(config.Request) = .empty;
    var cfg = try config.Config.fromSource(gpa, "", "/cfg", &.{}, arena.allocator(), &reqs);
    defer cfg.deinit();
    var e = try open();
    defer e.deinit();
    settings_cmd.attach(&e, &cfg);
    try theme_cmd.attach(&e, "/state", &.{"gruvbox"}, null);
    try t.expectEqualStrings("modern", e.theme.id());
    try run(&e, "view.theme.gruvbox", "", .user);
    try t.expectEqualStrings("gruvbox", e.theme.id());
    try t.expect(e.theme.stale);
    try t.expectEqualStrings("Theme: gruvbox", e.status());
    try t.expectEqualStrings("/state/view", lastWrite(&e).path);
    try t.expect(std.mem.indexOf(u8, lastWrite(&e).bytes, "theme gruvbox\n") != null);
    // Picking the active theme again goes back to the default; a stranger is refused.
    try run(&e, "view.theme.gruvbox", "", .user);
    try t.expectEqualStrings("modern", e.theme.id());
    try run(&e, "view.theme.nope", "", .user);
    try t.expectEqualStrings("theme `nope`: not installed (View, Theme… lists 3)", e.status());
    try t.expectEqualStrings("modern", e.theme.id());
    // Zoom steps by 10 inside 50..300, and reset goes back to 100.
    for (0..3) |_| try run(&e, "view.ui_zoom_in", "", .user);
    try t.expectEqual(@as(u16, 130), e.opts.ui_zoom);
    try t.expectEqualStrings("Interface size: 130%", e.status());
    try t.expect(std.mem.indexOf(u8, lastWrite(&e).bytes, "ui_zoom 1.3\n") != null);
    for (0..40) |_| try run(&e, "view.ui_zoom_out", "", .user);
    try t.expectEqual(@as(u16, 50), e.opts.ui_zoom);
    try run(&e, "view.ui_zoom_reset", "", .user);
    try t.expectEqual(@as(u16, 100), e.opts.ui_zoom);
}

test "the view file fills what the config left alone, and skips what it cannot read" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var reqs: std.ArrayList(config.Request) = .empty;
    const init = "schemify.opt.ui_zoom = 1.2\n";
    var cfg = try config.Config.fromSource(gpa, init, "/cfg", &.{}, arena.allocator(), &reqs);
    defer cfg.deinit();
    var e = try open();
    defer e.deinit();
    settings_cmd.attach(&e, &cfg);
    try t.expectEqual(@as(u16, 120), e.opts.ui_zoom);
    const view = "theme gruvbox\nui_zoom 2\ntheme_mode light\nbogus 1\nlight maybe\nno-space\n" ++
        "show_changes false\n";
    try theme_cmd.attach(&e, null, &.{"gruvbox"}, view);
    try t.expectEqualStrings("gruvbox", e.theme.id()); // init.lua left `theme` alone
    try t.expectEqual(@as(u16, 120), e.opts.ui_zoom); // init.lua set it: the file does not win
    try t.expectEqual(@as(u2, 1), e.opts.theme_mode);
    try t.expect(e.opts.light); // the light mode lights the canvas too
    try t.expect(!e.opts.show_changes);
    // The text a save writes reads back the same.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try theme_cmd.viewText(&e, &text);
    const kept = "theme gruvbox\ntheme_mode light\nlight true\nui_zoom 1.2\nshow_changes false\n";
    try t.expectEqualStrings(kept, text.items);
}

test "the update check asks once and shows its answer" {
    var e = try open();
    defer e.deinit();
    try run(&e, "help.check_updates", "", .user);
    try t.expect(e.update.ask);
    try t.expect(e.dialogs.open == .updates);
    try t.expectEqual(update_cmd.Outcome.checking, e.update.outcome);
    try t.expectEqualStrings("Checking for updates...", e.status());
    // Asking again while it runs only shows the dialog.
    e.update.ask = false;
    try run(&e, "help.check_updates", "", .user);
    try t.expect(!e.update.ask);
    try update_cmd.land(&e, .unsigned, "Update check: updates are not signed yet", "why");
    try t.expectEqual(update_cmd.Outcome.unsigned, e.update.outcome);
    try t.expectEqualStrings("Update check: updates are not signed yet", e.status());
    try t.expect(!e.update.busy());
    try run(&e, "dialog.close", "", .user);
    try t.expect(e.dialogs.open == .none);
    // A second check starts fresh.
    try run(&e, "help.check_updates", "", .user);
    try t.expect(e.update.ask);
}
