//! Opening what lies elsewhere, from the window: the folder browser, the way to another project
//! with and without unsaved work, xschem's drawings, and cells that come and go in the project's
//! folders.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const editor = @import("../editor.zig");
const World = @import("app_window_test.zig").World;

const SEED = "schemify 1 shcomp\n  doc seed\n\nimpl sch schematic\n\nwire aaaaaa 0 0 10 0\n";

/// `command` as the person runs it, then frames until nothing waits.
fn click(w: *World, command: []const u8, arg: []const u8) !void {
    _ = try editor.frame.step(w.ed(), .{ .routed = &.{.{ .command = command, .arg = arg }} }, 1);
    try w.run("", "");
}

fn root(w: *World) []const u8 {
    return std.fs.path.basename(w.ed().session.root);
}

fn edit(w: *World) !void {
    const h, _ = w.ed().active().?;
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    const a = w.arena.allocator();
    const ops = (try doc.optext.opsFromText(a, "insert wire - 0 50 10 50\n", .shcomp)).ok;
    try editor.apply.commit(w.ed(), &reqs, h, "wire", ops);
    _ = try editor.apply.applyReqs(w.ed(), &reqs);
}

test "Open project browses folders: into one, up again, and opens or makes the one named" {
    var w: World = undefined;
    try w.init(&.{
        .{ "a.shcomp", SEED },
        .{ "../q/b.shcomp", SEED },
        .{ "../q/schemify.lua", "return {}\n" },
    });
    try w.start("");
    defer w.deinit();
    try click(&w, "file.open_project", "");
    const c = &w.ed().dialogs.open.choose;
    try t.expect(std.mem.endsWith(u8, c.filter, "/")); // the folder around the project
    const at = for (c.labels, 0..) |l, i| {
        if (std.mem.eql(u8, l, "q/")) break i;
    } else return error.NotListed;
    try t.expectEqualStrings("project", c.abouts[at]);
    const a = w.arena.allocator();
    try click(&w, "choose.filter", try std.mem.concat(a, u8, &.{ c.filter, "q" }));
    try t.expect(std.mem.endsWith(u8, c.filter, "/q/"));
    try t.expectEqualStrings("Open this folder", c.labels[0]);
    try t.expectEqualStrings("b.shcomp", c.labels[1]);
    try t.expectEqualStrings("../", c.labels[c.labels.len - 1]);
    try click(&w, "choose.filter", try a.dupe(u8, c.filter));
    try t.expectEqualStrings("q", root(&w));
    // One that is not there is made.
    try click(&w, "file.open_project", "");
    try click(&w, "choose.filter", try std.mem.concat(a, u8, &.{ c.filter, "new" }));
    try t.expectEqualStrings("new", root(&w));
    try click(&w, "file.open_project", ".");
    try w.says("new is the project you are in");
}

test "Install from file with an empty field browses for the package's file, and Cancel goes back" {
    var w: World = undefined;
    try w.init(&.{ .{ "a.shcomp", SEED }, .{ "opamp-1.0.0.schemify-plugin", "x" } });
    try w.start("");
    defer w.deinit();
    const e = w.ed();
    try click(&w, "view.store", "");
    const file: [1]editor.dispatch.Request = .{.{
        .command = "core.store.file",
        .node = "core.store.file",
    }};
    _ = try editor.frame.step(e, .{ .routed = &file }, 1);
    const c = &e.dialogs.open.choose;
    try t.expectEqual(.package, c.purpose);
    const a = w.arena.allocator();
    const root_dir = try std.mem.concat(a, u8, &.{ w.root, "/" });
    try click(&w, "choose.filter", try std.mem.concat(a, u8, &.{ root_dir, "op" }));
    // The one file is read as if its path had been typed, which stays in the field.
    try t.expectEqual(.store, std.meta.activeTag(e.dialogs.open));
    try t.expect(std.mem.endsWith(u8, e.store.from, "/opamp-1.0.0.schemify-plugin"));
    const asked = e.store.take();
    try t.expect(asked[asked.len - 1].private.how == .file);
    try click(&w, "store.from", "");
    _ = try editor.frame.step(e, .{ .routed = &file }, 1);
    try t.expectEqual(.choose, std.meta.activeTag(e.dialogs.open));
    try click(&w, "dialog.close", "");
    try t.expectEqual(.store, std.meta.activeTag(e.dialogs.open));
}

test "the Enter that answers a dialog is no command of the tab behind it" {
    var w: World = undefined;
    try w.init(&.{.{ "a.shcomp", SEED }});
    try w.start("a.shcomp");
    defer w.deinit();
    const e = w.ed();
    try t.expect(!editor.dispatch.behindDialog(e, "tools.close_polygon"));
    try click(&w, "file.save_as", "");
    try t.expect(editor.dispatch.behindDialog(e, "tools.close_polygon"));
    try t.expect(!editor.dispatch.behindDialog(e, "dialog.enter_text.ok"));
}

test "the way to another project asks: about its cells, about unsaved work, about a name" {
    var w: World = undefined;
    try w.init(&.{ .{ "a.shcomp", SEED }, .{ "../q/b.shcomp", SEED } });
    try w.start("a.shcomp");
    defer w.deinit();
    const other = try std.fs.path.join(w.arena.allocator(), &.{ w.root, "../q/b.shcomp" });
    const b = try std.fs.path.resolve(w.arena.allocator(), &.{other});
    try click(&w, "file.open", b);
    try t.expectEqualStrings("Open the project q?", w.ed().dialogs.open.ask.title);
    try click(&w, "dialog.close", "");
    try t.expectEqualStrings("p", root(&w));
    try edit(&w);
    try click(&w, "file.clear_schematic", "");
    try edit(&w);
    try click(&w, "file.open", b);
    const both = "Save a.shcomp and untitled1.shcomp before opening q?";
    try t.expectEqualStrings(both, w.ed().dialogs.open.ask.title);
    try click(&w, "dialog.ask.yes", "");
    try t.expect(w.ed().dialogs.open.text.purpose == .save_as);
    try t.expectEqualStrings("p", root(&w)); // it waits for the name
    try click(&w, "dialog.enter_text.ok", "c");
    try t.expectEqualStrings("Save a.shcomp before opening q?", w.ed().dialogs.open.ask.title);
    try click(&w, "dialog.ask.no", "");
    try t.expectEqualStrings("q", root(&w));
    try t.expectEqualStrings("b.shcomp", w.ed().session.docs.name(w.ed().active().?[0]));
    const max: std.Io.Limit = .limited(1 << 20);
    const a = w.arena.allocator();
    try t.expectEqualStrings(SEED, try w.tmp.dir.readFileAlloc(t.io, "p/a.shcomp", a, max));
    const c = try w.tmp.dir.readFileAlloc(t.io, "p/c.shcomp", a, max);
    try t.expect(std.mem.indexOf(u8, c, "wire") != null);
}

test "a folder of xschem drawings is offered to be imported, and what came of it opens" {
    var w: World = undefined;
    const fake = "#!/bin/sh\nwhile [ \"$1\" != -o ]; do shift; done\nmkdir -p \"$2/p\"\n" ++
        "printf 'schemify 1 project\\n\\nlib p path p\\n' > \"$2/schemify.project\"\n" ++
        "printf 'schemify 1 shcomp\\n  doc x\\n\\nimpl sch schematic\\n' > \"$2/p/inv.shcomp\"\n" ++
        "printf 'needs_review:missing-symbol\\tinv.sch\\n' > \"$2/import-report.txt\"\nexit 1\n";
    try w.init(&.{ .{ "inv.sch", "v {}\n" }, .{ "../bin/schemify-interop", fake } });
    try w.tmp.dir.setFilePermissions(t.io, "bin/schemify-interop", .fromMode(0o755), .{});
    const a = w.arena.allocator();
    try w.env.put("PATH", try std.fmt.allocPrint(a, "{s}/../bin:/usr/bin:/bin", .{w.root}));
    try w.start("inv.sch"); // the drawing itself opens as little as its folder
    defer w.deinit();
    const d = &w.ed().dialogs.open;
    const title = "p holds 1 xschem drawing. Make a Schemify project of them in";
    try t.expectEqualStrings(title, d.text.title);
    try t.expect(std.mem.endsWith(u8, d.text.typed, "/p-schemify"));
    try click(&w, "dialog.enter_text.ok", w.root);
    try t.expectEqualStrings("There is something there already: name a new folder", d.text.note);
    try click(&w, "dialog.enter_text.ok", "made"); // beside the drawings
    try t.expectEqualStrings("made", root(&w));
    try t.expectEqualStrings("inv.shcomp", w.ed().session.docs.name(w.ed().active().?[0]));
    try w.says("imported without 1 parts whose symbols were not found");
}

/// Looks at the disk as the window does by itself, a while later, and does what comes of it.
fn look(w: *World) !void {
    w.ed().saves.looked_ms = 0; // the replay's clock starts anew with every run
    w.ed().now_ms = editor.disk.LOOK_MS;
    try editor.disk.look(w.ed(), t.io);
    try w.run("", "");
}

test "cells that come, go or change in the project's folders are listed by themselves" {
    var w: World = undefined;
    try w.init(&.{ .{ "a.shcomp", SEED }, .{ "gone.shcomp", SEED } });
    try w.start("a.shcomp");
    defer w.deinit();
    try look(&w);
    try w.tmp.dir.deleteFile(t.io, "p/gone.shcomp");
    try w.write("sub/deep/new.shcomp", SEED);
    try look(&w);
    try t.expect(!w.has("gone"));
    try t.expect(w.has("new"));
    try w.write("sub/deep/late.shcomp", "half"); // a folder that came later is looked at too
    try look(&w);
    try t.expect(w.has("late"));
    try t.expect(w.ed().session.problem(0, "sub/deep/late.shcomp") != null);
    // Mended in place, which its folder does not show.
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "p/sub/deep/late.shcomp", .data = SEED });
    try look(&w);
    try t.expect(w.ed().session.problem(0, "sub/deep/late.shcomp") == null);
    // Its own save is no news.
    try edit(&w);
    try look(&w);
    try w.run("file.save", "");
    const was = w.ed().generation;
    try look(&w);
    try t.expectEqual(was, w.ed().generation);
}
