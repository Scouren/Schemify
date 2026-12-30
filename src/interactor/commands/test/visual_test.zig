//! The visual diff through the frame spine on a real editor (run from the repository root): a
//! staged edit under review gives a diff, a scene per view and a changes list to jump in;
//! one object of a stage is accepted or rejected alone (an agent's stage only whole); the
//! stage under review is accepted or rejected with `edit.accept_staged`; a plugin's older
//! version of the document is compared the same way.

// tidy: allow-file(allocation-in-loop) fixtures built once per test

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const format = @import("../../../entity/format/format.zig");
const session_mod = @import("../../../entity/session/session.zig");
const scene = @import("../../../entity/scene/scene.zig");
const canvas = @import("../../../entity/canvas/canvas.zig");
const ed = @import("../editor.zig");
const frame = @import("../frame.zig");
const apply = @import("../apply.zig");
const stage_port = @import("../stage_port.zig");
const visual_cmd = @import("../visual_cmd.zig");
const visual_compare = @import("../visual_compare.zig");
const Editor = ed.Editor;
const gpa = t.allocator;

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
    _ = try frame.step(&e, .{}, 1);
    return e;
}

/// One frame running `name` with `arg` as the person.
fn cmd(e: *Editor, name: []const u8, arg: []const u8) !void {
    _ = try frame.step(e, .{ .routed = &.{.{ .command = name, .arg = arg }} }, e.now_ms + 1);
}

/// Stages `ops` on the active document as a stage that may be split.
fn stage(e: *Editor, ops: []const u8, label: []const u8) !void {
    const h, _ = e.active().?;
    const decoded = (try doc.optext.opsFromText(e.frame.allocator(), ops, .shcomp)).ok;
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    const tx: doc.Transaction = .{ .label = label, .mode = .stage, .ops = decoded };
    try apply.pushReq(e, &reqs, h, .{ .tx = tx });
    _ = try apply.applyReqs(e, &reqs);
    _ = try frame.step(e, .{}, e.now_ms + 1);
}

/// Decor rows of the scene: rects and texts no object owns.
fn decor(e: *const Editor) usize {
    var n: usize = 0;
    for (e.scene.owner[1].items) |o| n += @intFromBool(o == scene.NONE);
    for (e.scene.owner[5].items) |o| n += @intFromBool(o == scene.NONE);
    return n;
}

const TWO = "insert wire n5aaaa 0 0 10 0\ninsert wire n5bbbb 0 10 10 10\n";

test "a stage under review is a diff with a scene per view and a list to jump in" {
    var e = try open();
    defer e.deinit();
    try t.expect(e.visual.key == null);
    const plain = e.scene.objs.len();
    const plain_decor = decor(&e);
    try stage(&e, TWO, "two wires");
    const v = &e.visual;
    try t.expect(v.isStage());
    try t.expectEqual(@as(usize, 2), v.diff.len());
    try t.expectEqualStrings("two wires", v.label.items);
    try t.expectEqual(visual_cmd.View.diff, v.view);
    // The Diff view draws the new version with the overlay: two more objects, their rows
    // tinted and a badge each.
    try t.expectEqual(plain + 2, e.scene.objs.len());
    try t.expect(decor(&e) >= plain_decor + 2);
    try t.expect(v.tint.rows.len >= 2);
    try t.expectEqual(v.tint_colors[0], v.tint.rows.items(.color)[0]);
    const objs = try visual_cmd.objects(&e);
    try t.expect(objs[0] != null and objs[1] != null);
    // After: the same scene without the overlay. Before: the old version.
    try cmd(&e, "view.diff.after", "");
    try t.expectEqual(plain + 2, e.scene.objs.len());
    try t.expectEqual(plain_decor, decor(&e));
    try t.expectEqual(@as(usize, 0), v.tint.rows.len);
    // Colours that change draw it again (`app/compose.zig`), with nothing left to take off later.
    try cmd(&e, "view.diff.diff", "");
    v.drawn.? = visual_cmd.State.STALE;
    _ = try frame.step(&e, .{}, 9);
    try t.expect(v.tint.rows.len >= 2 and v.drawn.? != visual_cmd.State.STALE);
    try cmd(&e, "view.diff.before", "");
    try t.expectEqual(plain, e.scene.objs.len());
    try cmd(&e, "view.diff", "bogus");
    try t.expectEqualStrings("view.diff: no view \"bogus\"", e.status());
    try t.expectEqual(visual_cmd.View.before, v.view);
    try cmd(&e, "view.diff.diff", "");
    // The list toggles; a jump selects the change's object.
    try cmd(&e, "diff.list", "");
    try t.expect(v.list_open);
    try cmd(&e, "diff.jump.1", "");
    try t.expectEqual(@as(usize, 1), e.selected().len);
    try cmd(&e, "diff.jump.9", "");
    try t.expectEqualStrings("diff.jump: no change \"9\"", e.status());
    // The words of a row.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const line = try visual_cmd.text.summary(arena.allocator(), &v.diff, 0);
    try t.expect(std.mem.startsWith(u8, line, "+ wire "));
}

test "a staged part of a cell the sheet has not yet draws its symbol, and no shape marks it" {
    var e = try open();
    defer e.deinit();
    const core = [_]doc.index.File{
        .{ .path = "res.shprim", .bytes = doc.core_lib.coreFile("res").? },
    };
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(gpa);
    _ = try e.project.indexLibrary(gpa, "core", "/core", &core, &pd);
    const missing = onLayer(&e, canvas.layer.MISSING); // the fixture's own unknown cells
    try stage(&e, "insert inst n5cccc core:res\n  at 0 0 R0\n  name R9\n", "a load");
    try t.expect(e.visual.key != null);
    try t.expectEqual(missing, onLayer(&e, canvas.layer.MISSING));
    const marks = decor(&e);
    try stage(&e, "insert pin zz in 900 900\n", "a pin");
    try cmd(&e, "edit.show_staged", "next");
    try t.expect(decor(&e) < marks); // a pin of the symbol is no mark on the sheet
}

test "one object of a stage is accepted alone, the stage under review rejected whole" {
    var e = try open();
    defer e.deinit();
    const h, _ = e.active().?;
    try stage(&e, TWO, "two wires");
    try cmd(&e, "edit.accept_change.0", "");
    try t.expectEqual(@as(usize, 1), doc.requests.stages(&e.project, h).len);
    try t.expectEqual(@as(usize, 1), e.visual.diff.len());
    const canon = try e.project.doc(h).?.canonical(e.frame.allocator());
    try t.expect(std.mem.indexOf(u8, canon, "n5aaaa") != null);
    try t.expect(std.mem.indexOf(u8, canon, "n5bbbb") == null);
    // Nothing selected and no row named: say so, change nothing.
    try cmd(&e, "edit.reject_change", "");
    try t.expectEqualStrings("select a changed object, or pick a change", e.status());
    try t.expectEqual(@as(usize, 1), doc.requests.stages(&e.project, h).len);
    // The stage under review is dropped; the diff and its scene go.
    try cmd(&e, "edit.reject_staged", "");
    try t.expectEqual(@as(usize, 0), doc.requests.stages(&e.project, h).len);
    try t.expect(e.visual.key == null);
    try t.expect(e.visual.drawn == null);
    try t.expectEqual(@as(usize, 0), decor(&e));
}

test "quitting with a staged change asks first" {
    var e = try open();
    defer e.deinit();
    try stage(&e, "insert wire n5cccc 0 20 10 20\n", "a wire");
    try cmd(&e, "file.quit", "");
    try t.expect(!e.flags.quit);
    try t.expectEqualStrings("Quit with a change that waits for you?", e.dialogs.open.ask.title);
    try cmd(&e, "dialog.ask.yes", "");
    try t.expect(e.flags.quit);
}

test "an agent's stage is accepted whole only; show_staged picks among stages" {
    var e = try open();
    defer e.deinit();
    const h, _ = e.active().?;
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    const none = try stage_port.stage(&e, &reqs, e.frame.allocator(), "/p/x", TWO, "agent wires");
    try t.expect(none == null);
    _ = try frame.step(&e, .{}, 5);
    try t.expectEqual(@as(usize, 2), e.visual.diff.len());
    try cmd(&e, "edit.accept_change.0", "");
    try t.expectEqual(@as(usize, 1), doc.requests.stages(&e.project, h).len);
    try stage(&e, "insert wire n5cccc 0 20 10 20\n", "third wire");
    try t.expectEqual(@as(usize, 2), doc.requests.stages(&e.project, h).len);
    try t.expectEqual(@as(usize, 0), e.visual.stage_pick);
    try t.expectEqualStrings("(1/2) agent wires", e.visual.label.items);
    try cmd(&e, "edit.show_staged", "next");
    try t.expectEqualStrings("(2/2) third wire", e.visual.label.items);
    try cmd(&e, "edit.show_staged", "next");
    try t.expectEqual(@as(usize, 0), e.visual.stage_pick);
    try cmd(&e, "edit.accept_staged", "1");
    try t.expectEqual(@as(usize, 1), doc.requests.stages(&e.project, h).len);
    const canon = try e.project.doc(h).?.canonical(e.frame.allocator());
    try t.expect(std.mem.indexOf(u8, canon, "n5cccc") != null);
}

test "a plugin's older version is compared and dropped by an empty one" {
    var e = try open();
    defer e.deinit();
    const h, _ = e.active().?;
    const old = try e.project.doc(h).?.canonical(gpa);
    defer gpa.free(old);
    // Edit the document: the old text is now the older version.
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    const ops = (try doc.optext.opsFromText(e.frame.allocator(), TWO, .shcomp)).ok;
    try apply.pushReq(&e, &reqs, h, .{ .tx = .{ .label = "edit", .mode = .commit, .ops = ops } });
    _ = try apply.applyReqs(&e, &reqs);
    const plain_decor = decor(&e);
    try visual_cmd.takeCompare(&e, 7, h, "older", old);
    _ = try frame.step(&e, .{}, 9);
    try t.expect(e.visual.key != null and !e.visual.isStage());
    try t.expectEqual(@as(usize, 2), e.visual.diff.len());
    try t.expectEqualStrings("older", e.visual.label.items);
    try t.expect(decor(&e) > plain_decor);
    // Before shows the old version: two objects fewer.
    const now = e.scene.objs.len();
    try cmd(&e, "view.diff.before", "");
    try t.expectEqual(now - 2, e.scene.objs.len());
    // An unreadable older text is the label, not an error.
    try visual_cmd.takeCompare(&e, 7, h, "broken", "not a cell file\n");
    _ = try frame.step(&e, .{}, 11);
    try t.expectEqual(@as(usize, 0), e.visual.diff.len());
    try t.expect(std.mem.startsWith(u8, e.visual.label.items, "broken: "));
    // An empty text drops the plugin's comparison.
    try visual_cmd.takeCompare(&e, 7, h, "", "");
    _ = try frame.step(&e, .{}, 12);
    try t.expect(e.visual.key == null);
    try t.expectEqual(now, e.scene.objs.len());
}

test "what changed since the last commit lies over the drawing, which goes on being drawn" {
    var e = try open();
    defer e.deinit();
    const h, _ = e.active().?;
    const old = try e.project.doc(h).?.canonical(gpa);
    defer gpa.free(old);
    const put = struct {
        fn put(x: *Editor, at: doc.open.DocHandle, text: []const u8) !void {
            var reqs: apply.Reqs = .empty;
            defer reqs.deinit(gpa);
            const ops = (try doc.optext.opsFromText(x.frame.allocator(), text, .shcomp)).ok;
            const tx: doc.Transaction = .{ .label = "edit", .mode = .commit, .ops = ops };
            try apply.pushReq(x, &reqs, at, .{ .tx = tx });
            _ = try apply.applyReqs(x, &reqs);
            _ = try frame.step(x, .{}, x.now_ms + 1);
        }
    }.put;
    const v = &e.visual;
    const plain = decor(&e);
    try visual_cmd.takeCompare(&e, 7, h, "since the last commit", old);
    _ = try frame.step(&e, .{}, 2);
    // The file is as it was committed: nothing lies over it.
    try t.expect(v.quiet() and v.over == null);
    try t.expectEqual(plain, decor(&e));
    try put(&e, h, TWO);
    try t.expect(v.quiet() and v.over != null and v.drawn == null);
    try t.expect(decor(&e) > plain and v.tint.rows.len >= 2);
    try t.expectEqual(@as(usize, 2), v.diff.len());
    const with_two = e.scene.objs.len();
    // The next edit is on the canvas and in the colours, against the same old version.
    try put(&e, h, "insert wire n5cccc 0 20 10 20\n");
    try t.expectEqual(with_two + 1, e.scene.objs.len());
    try t.expectEqual(@as(usize, 3), v.diff.len());
    // Its bar shows the old version and goes away with it.
    try cmd(&e, "view.changes.bar", "");
    try t.expect(!v.quiet() and v.over == null and v.drawn != null);
    try cmd(&e, "view.diff.before", "");
    try t.expectEqual(with_two - 2, e.scene.objs.len());
    try cmd(&e, "view.changes.bar", "");
    try t.expect(v.quiet() and v.over != null);
    try t.expectEqual(with_two + 1, e.scene.objs.len());
    // Off: the drawing alone, whatever is edited. On again, all of it.
    try cmd(&e, "view.changes", "");
    try t.expect(!e.opts.show_changes and v.key == null and v.over == null);
    try t.expectEqual(plain, decor(&e));
    try t.expectEqual(@as(usize, 0), v.tint.rows.len);
    try put(&e, h, "insert wire n5dddd 0 30 10 30\n");
    try cmd(&e, "view.changes", "");
    try t.expect(e.opts.show_changes and v.quiet());
    try t.expectEqual(@as(usize, 4), v.diff.len());
    // Undone to what was committed, the last colour goes.
    for (0..3) |_| try cmd(&e, "edit.undo", "");
    try t.expectEqual(@as(usize, 0), v.diff.len());
    try t.expect(v.over == null);
    try t.expectEqual(plain, decor(&e));
}

test "a big drawing is edited without its colours, which come back once the person pauses" {
    var e = try open();
    defer e.deinit();
    const h, _ = e.active().?;
    const old = try e.project.doc(h).?.canonical(gpa);
    defer gpa.free(old);
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(gpa);
    for (0..1600) |i| try many.print(gpa, "insert wire n5{x:0>4} {d} 900 {d} 910\n", .{
        i, i * 10, i * 10,
    });
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    for ([_][]const u8{ many.items, "insert wire n6aaaa 0 0 10 0\n" }, 0..) |text, k| {
        const ops = (try doc.optext.opsFromText(e.frame.allocator(), text, .shcomp)).ok;
        const tx: doc.Transaction = .{ .label = "edit", .mode = .commit, .ops = ops };
        try apply.pushReq(&e, &reqs, h, .{ .tx = tx });
        _ = try apply.applyReqs(&e, &reqs);
        if (k == 0) try visual_cmd.takeCompare(&e, 7, h, "since the last commit", old);
        _ = try frame.step(&e, .{}, 100 * (k + 1));
        try t.expectEqual(@as(usize, 1600), e.visual.diff.len());
        try t.expectEqual(k == 0, e.visual.over != null);
    }
    const n = e.scene.objs.len();
    try t.expect(frame.wakeMs(&e, .{}).? <= 400);
    _ = try frame.step(&e, .{}, 599);
    try t.expect(e.visual.over == null);
    _ = try frame.step(&e, .{}, 600);
    try t.expect(e.visual.over != null and e.visual.late == null);
    try t.expectEqual(@as(usize, 1601), e.visual.diff.len());
    try t.expectEqual(n, e.scene.objs.len());
}

test "a tally counts the circuit: a net's name drawn in another place is no change" {
    var e = try open();
    defer e.deinit();
    try stage(&e, "insert label n5aaaa 0 0 R0 A\ninsert label n5bbbb 50 0 R0 B\n", "names");
    const words = visual_cmd.text;
    try t.expectEqual([3]u32{ 2, 0, 0 }, words.tally(&e.visual.diff));
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("+2", try words.counted(a, .{ 2, 0, 0 }));
    try t.expectEqualStrings("+1 -20 ~3", try words.counted(a, .{ 1, 20, 3 }));
    try t.expectEqualStrings("", try words.counted(a, .{ 0, 0, 0 }));
    const with = "schemify 1 shcomp\n\nimpl sch schematic\n\nlabel 00000a 0 0 R0 A\n";
    const moved = "schemify 1 shcomp\n\nimpl sch schematic\n\n" ++
        "label 00000b 90 0 R0 A\nlabel 00000c 0 90 R0 C\n";
    var why: std.ArrayList(u8) = .empty;
    defer why.deinit(gpa);
    var one = try doc.Document.fromText(gpa, with, 1, &why);
    defer one.deinit(gpa);
    var two = try doc.Document.fromText(gpa, moved, 2, &why);
    defer two.deinit(gpa);
    var d = try doc.docdiff.DocDiff.of(gpa, &one, &two);
    defer d.deinit(gpa);
    try t.expectEqual([3]u32{ 1, 0, 0 }, words.tally(&d)); // C is new; A only moved
}

test "the person's own comparison is toggled off by compare_toggle's drop" {
    var e = try open();
    defer e.deinit();
    const h, _ = e.active().?;
    try t.expect(!try visual_compare.drop(&e));
    const old = try e.project.doc(h).?.canonical(gpa);
    defer gpa.free(old);
    const ops = (try doc.optext.opsFromText(e.frame.allocator(), TWO, .shcomp)).ok;
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    try apply.pushReq(&e, &reqs, h, .{ .tx = .{ .label = "edit", .mode = .commit, .ops = ops } });
    _ = try apply.applyReqs(&e, &reqs);
    try visual_cmd.takeCompare(&e, visual_compare.OWN, h, "compared with b", old);
    _ = try frame.step(&e, .{}, 3);
    try t.expectEqual(@as(usize, 2), e.visual.diff.len());
    try t.expect(try visual_compare.drop(&e));
    try t.expectEqualStrings("comparison off", e.status());
    _ = try frame.step(&e, .{}, 4);
    try t.expect(e.visual.key == null);
    try t.expect(!try visual_compare.drop(&e));
}

/// How many primitives other than text sit on `layer` in the scene.
fn onLayer(e: *const Editor, layer: u8) usize {
    const p = &e.scene.prims;
    var n: usize = 0;
    for (p.lines.items(.layer)) |l| n += @intFromBool(l == layer);
    for (p.rects.items(.layer)) |l| n += @intFromBool(l == layer);
    for (p.arcs.items(.layer)) |l| n += @intFromBool(l == layer);
    for (p.polylines.chains.items(.layer)) |l| n += @intFromBool(l == layer);
    for (p.polygons.chains.items(.layer)) |l| n += @intFromBool(l == layer);
    return n;
}

test "a removed object is ghosted where it was and a moved one gets an arrow" {
    var e = try open();
    defer e.deinit();
    try t.expectEqual(@as(usize, 0), onLayer(&e, canvas.layer.DIFF_DEL));
    // M3 goes, M1 moves.
    try stage(&e, "delete inst 4szjc8\nset_attr inst 0gsrp0 at -20 -300 R0\n", "rework");
    const d = &e.visual.diff;
    try t.expectEqual(@as(usize, 2), d.len());
    var removed: usize = 0;
    var moved: usize = 0;
    for (d.change) |c| {
        removed += @intFromBool(c == .removed);
        moved += @intFromBool(c == .moved or c == .modified);
    }
    try t.expectEqual(@as(usize, 1), removed);
    try t.expectEqual(@as(usize, 1), moved);
    try t.expect(onLayer(&e, canvas.layer.DIFF_DEL) > 0); // the ghost of M3
    try t.expect(onLayer(&e, canvas.layer.DIFF_GHOST) > 0); // M1 where it was
    const tints = e.visual.tint.rows.items(.color);
    try t.expect(tints.len != 0);
    for (tints) |color| try t.expectEqual(e.visual.tint_colors[0], color);
    try t.expect(onLayer(&e, canvas.layer.DIFF_MOD) > 0); // the arrow and the box
    // After draws neither.
    try cmd(&e, "view.diff.after", "");
    try t.expectEqual(@as(usize, 0), onLayer(&e, canvas.layer.DIFF_DEL));
}

test "a changed wire with the same centre shows both the removed route and its replacement" {
    var e = try open();
    defer e.deinit();
    const route = "set_field wire 0d2k1m 1 -80\nset_field wire 0d2k1m 3 140\n";
    try stage(&e, route, "reroute");
    const d = &e.visual.diff;
    try t.expectEqualSlices(doc.docdiff.ObjChange, &.{.modified}, d.change);
    try t.expectEqual(d.from[0], d.to[0]);
    try t.expect(onLayer(&e, canvas.layer.DIFF_DEL) > 0);
    const colors = e.visual.tint.rows.items(.color);
    try t.expect(std.mem.indexOfScalar(u32, colors, e.visual.tint_colors[0]) != null);
    const h, _ = e.active().?;
    try t.expectEqual(@as(usize, 0), e.project.historyLen(h)[0]);
    try t.expectEqual(@as(usize, 1), doc.requests.stages(&e.project, h).len);
    try cmd(&e, "view.diff.after", "");
    try t.expectEqual(@as(usize, 0), onLayer(&e, canvas.layer.DIFF_DEL));
}

test "reviewing my working changes follows save and undo without staging them" {
    var e = try open();
    defer e.deinit();
    const h, _ = e.active().?;
    const changes = TWO ++ "set_attr inst 0gsrp0 W 9u\n";
    const ops = (try doc.optext.opsFromText(e.frame.allocator(), changes, .shcomp)).ok;
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    try apply.pushReq(&e, &reqs, h, .{
        .tx = .{ .label = "my edit", .mode = .commit, .ops = ops },
    });
    _ = try apply.applyReqs(&e, &reqs);
    try cmd(&e, "edit.review_saved", "");
    try t.expect(e.visual.key.? == .saved and e.visual.list_open);
    try t.expectEqual(@as(usize, 3), e.visual.diff.len());
    const change = e.visual.diff.find(.inst, "0gsrp0").?;
    const p = e.visual.diff.props(change)[0];
    try t.expectEqualStrings("Wp", p.old);
    try t.expectEqualStrings("9u", p.new);
    try t.expectEqual(@as(usize, 0), doc.requests.stages(&e.project, h).len);
    try t.expectEqual(@as(usize, 1), e.project.historyLen(h)[0]);
    const saved = (try e.project.save(gpa, h)).?;
    defer gpa.free(saved);
    try e.project.saved(gpa, h, saved);
    _ = try frame.step(&e, .{}, e.now_ms + 1);
    try t.expectEqual(@as(usize, 0), e.visual.diff.len());
    try cmd(&e, "edit.undo", "");
    try t.expectEqual(@as(usize, 3), e.visual.diff.len());
    try cmd(&e, "edit.review_saved", "");
    try t.expect(e.visual.key == null);
    try t.expectEqual(@as(usize, 1), e.project.historyLen(h)[1]);
}

test "swap compare needs a comparison first" {
    var e = try open();
    defer e.deinit();
    try t.expect(try visual_compare.swap(&e));
    try t.expectEqualStrings("choose a cell to compare with first", e.status());
}
