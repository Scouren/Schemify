//! The theme picker, the Updates dialog and the diff bar as records over a real editor and the
//! composed default UI (run from the repository root): the picker lists every theme with the
//! active one checked, the dialog shows the answer it was given, and the bar under the canvas
//! appears with a staged edit under review (its label, views, accept and reject, its changes
//! list with a jump per row) and goes with it.

const std = @import("std");
const t = std.testing;
const config = @import("../../../entity/config/config.zig");
const doc = @import("../../../entity/doc/doc.zig");
const editor = @import("../../../interactor/commands/editor.zig");
const pt = @import("present_test.zig");
const root = @import("../contribution.zig");
const gpa = t.allocator;

fn step(e: *editor.Editor) !void {
    _ = try editor.frame.step(e, .{}, e.now_ms + 1);
}

test "the settings overlay lists the themes and previews a click" {
    var shell: pt.Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try pt.open(&shell, "ota5t.shcomp");
    defer e.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var reqs: std.ArrayList(config.Request) = .empty;
    var cfg = try config.Config.fromSource(gpa, "", "/cfg", &.{}, arena.allocator(), &reqs);
    defer cfg.deinit();
    editor.settings_cmd.attach(&e, &cfg);
    try editor.theme_cmd.attach(&e, null, &.{"gruvbox"}, null);
    var m: root.Model = .init(gpa);
    defer m.deinit();
    try pt.run(&e, "view.settings", "");
    const a = try gpa.dupe(u8, try pt.present(&shell, &e, &m));
    defer gpa.free(a);
    try t.expect(pt.has(a, "node dialog.settings.theme.0 item\n"));
    const modern = "  label \"Modern\"\n  command settings.theme.0\n  checked 1\n";
    try t.expect(pt.has(a, modern));
    const classic = "  label \"xschem Classic\"\n  command settings.theme.1\n  checked 0\n";
    try t.expect(pt.has(a, classic));
    try t.expect(pt.has(a, "  label \"gruvbox\"\n  command settings.theme.2\n  checked 0\n"));
    try pt.run(&e, "settings.theme.2", "");
    try t.expectEqualStrings("gruvbox", e.theme.id());
    const b = try gpa.dupe(u8, try pt.present(&shell, &e, &m));
    defer gpa.free(b);
    try t.expect(pt.has(b, "  label \"gruvbox\"\n  command settings.theme.2\n  checked 1\n"));
    try t.expect(pt.has(b, "  style \"settings-theme-on\"\n"));
    // A previewed theme is kept or dropped in the footer.
    try t.expect(pt.has(b, "node dialog.settings.done button\n"));
    try t.expect(!pt.has(a, "node dialog.settings.done button\n"));
    // Cancel goes back to the theme the overlay opened with.
    try pt.run(&e, "settings.cancel", "");
    try t.expectEqualStrings("modern", e.theme.id());
}

test "the Updates dialog shows the version, the answer and its detail while it is open" {
    var shell: pt.Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try pt.open(&shell, "ota5t.shcomp");
    defer e.deinit();
    var m: root.Model = .init(gpa);
    defer m.deinit();
    try t.expect(!pt.has(try pt.present(&shell, &e, &m), "dialog.updates"));
    try pt.run(&e, "help.check_updates", "");
    const a = try gpa.dupe(u8, try pt.present(&shell, &e, &m));
    defer gpa.free(a);
    try t.expect(pt.has(a, "set dialog.updates.status label \"Checking for updates...\"\n"));
    try t.expect(pt.has(a, "set dialog.updates.version label \"This build: Schemify "));
    const why = "No release key is trusted yet";
    try editor.update_cmd.land(&e, .unsigned, "Update check: updates are not signed yet", why);
    const b = try pt.present(&shell, &e, &m);
    const said = "set dialog.updates.status label \"Update check: updates are not signed";
    try t.expect(pt.has(b, said));
    try t.expect(pt.has(b, "set dialog.updates.detail label \"No release key"));
    try pt.run(&e, "dialog.close", "");
    try t.expect(!pt.has(try pt.present(&shell, &e, &m), "dialog.updates"));
}

test "the diff bar shows a staged edit under review and goes with it" {
    var shell: pt.Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try pt.open(&shell, "ota5t.shcomp");
    defer e.deinit();
    var m: root.Model = .init(gpa);
    defer m.deinit();
    const h, _ = e.active().?;
    try step(&e);
    try t.expect(!pt.has(try pt.present(&shell, &e, &m), "core.diff.bar"));
    const ops = (try doc.optext.opsFromText(
        e.frame.allocator(),
        "insert wire n5aaaa 0 0 10 0\ninsert wire n5bbbb 0 10 10 10\n",
        .shcomp,
    )).ok;
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    const tx: doc.Transaction = .{ .label = "two wires", .mode = .stage, .ops = ops };
    try editor.apply.pushReq(&e, &reqs, h, .{ .tx = tx });
    _ = try editor.apply.applyReqs(&e, &reqs);
    try step(&e);
    const a = try gpa.dupe(u8, try pt.present(&shell, &e, &m));
    defer gpa.free(a);
    try t.expect(pt.has(a, "node core.diff.bar toolbar\n  parent canvas\n"));
    try t.expect(pt.has(a, "  label \"Staged: two wires\"\n"));
    try t.expect(pt.has(a, "  command view.diff.diff\n  checked 1\n"));
    try t.expect(pt.has(a, "  command view.diff.before\n  checked 0\n"));
    try t.expect(pt.has(a, "  command edit.accept_staged\n"));
    try t.expect(pt.has(a, "  command edit.reject_staged\n"));
    try t.expect(pt.has(a, "  label \"Changes (2)\"\n  command diff.list\n  checked 0\n"));
    try t.expect(!pt.has(a, "core.diff.row.0"));
    // The list opens with a row per change; a stage that may be split has Accept and Reject.
    try pt.run(&e, "diff.list", "");
    const b = try gpa.dupe(u8, try pt.present(&shell, &e, &m));
    defer gpa.free(b);
    try t.expect(pt.has(b, "node core.diff.row.0.go button\n"));
    try t.expect(pt.has(b, "  command diff.jump.1\n"));
    try t.expect(pt.has(b, "  command edit.accept_change.0\n"));
    try t.expect(pt.has(b, "  command edit.reject_change.1\n"));
    try t.expect(pt.has(b, "  label \"+ wire "));
    // Rejecting the stage takes the bar away.
    const reject: editor.dispatch.Request = .{ .command = "edit.reject_staged" };
    _ = try editor.frame.step(&e, .{ .routed = &.{reject} }, e.now_ms + 1);
    try t.expect(!pt.has(try pt.present(&shell, &e, &m), "core.diff.bar"));
}

test "changes since the last commit: the status line says how much, its button has the bar" {
    var shell: pt.Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try pt.open(&shell, "ota5t.shcomp");
    defer e.deinit();
    var m: root.Model = .init(gpa);
    defer m.deinit();
    const h, _ = e.active().?;
    try step(&e);
    try t.expect(pt.has(try pt.present(&shell, &e, &m), "remove status.changes\n"));
    const now = try e.project.doc(h).?.canonical(gpa);
    defer gpa.free(now);
    // The last commit had no M1, and the comment after it stands with M2 without it.
    const from = std.mem.indexOf(u8, now, "\ninst ").?;
    const to = std.mem.indexOfPos(u8, now, from + 1, "\ninst ").?;
    const old = try std.mem.concat(gpa, u8, &.{ now[0..from], now[to..] });
    defer gpa.free(old);
    try editor.visual_cmd.takeCompare(&e, 7, h, "since the last commit (Git)", old);
    try step(&e);
    const a = try gpa.dupe(u8, try pt.present(&shell, &e, &m));
    defer gpa.free(a);
    try t.expect(pt.has(a, "set status.changes label \"Changes: +1 ~1\"\n"));
    try t.expect(pt.has(a, "set view.changes checked 1\n"));
    try t.expect(!pt.has(a, "core.diff.bar"));
    try pt.run(&e, "view.changes.bar", "");
    try step(&e);
    const b = try gpa.dupe(u8, try pt.present(&shell, &e, &m));
    defer gpa.free(b);
    try t.expect(pt.has(b, "  label \"Changes since the last commit (Git)\"\n"));
    try t.expect(pt.has(b, "  label \"Close\"\n  command \"view.changes.bar\"\n"));
    try t.expect(!pt.has(b, "core.diff.accept"));
    try pt.run(&e, "view.changes", "");
    try step(&e);
    const c = try pt.present(&shell, &e, &m);
    try t.expect(pt.has(c, "set status.changes label \"Changes hidden\"\n"));
    try t.expect(pt.has(c, "set view.changes checked 0\n") and !pt.has(c, "core.diff.bar"));
}
