//! Opening files the normal ways, through the editor's frame spine on a real directory: an
//! Explorer row, a Search pick, the open chooser and its filter, the recovery dialog's
//! answers, Edit file's OK, and a saved new cell reaching the index (`files_test.zig` has
//! the fixture and the synchronous writer).
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const files_test = @import("files_test.zig");
const frame = @import("../frame.zig");
const shell = @import("../shell.zig");
const dispatch = @import("../dispatch.zig");
const Fix = files_test.Fix;
const SEED = files_test.SEED;
const gpa = t.allocator;

const TOP = "schemify 1 shcomp\n  doc top\n\nimpl sch schematic\n\n" ++
    "inst x00001 ./a\n  at 0 0 R0\n  name x1\n";

/// Runs `command` from `node` with `arg`, then the pump and the frames that apply it.
fn runNode(f: *Fix, command: []const u8, node: []const u8, arg: []const u8) !void {
    const r: dispatch.Request = .{ .command = command, .node = node, .arg = arg };
    _ = try frame.step(&f.e, .{ .routed = &.{r} }, 1);
    try f.settle();
}

/// Writes `name` (with `bytes`) and indexes the project library over every `names` row.
fn index(f: *Fix, names: []const []const u8, bytes: []const []const u8) !void {
    var list: std.ArrayList(doc.index.File) = .empty;
    defer list.deinit(gpa);
    for (names, bytes) |n, b| {
        if (std.fs.path.dirname(n)) |d| try f.tmp.dir.createDirPath(t.io, d);
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = n, .data = b });
        try list.append(gpa, .{ .path = n, .bytes = b });
    }
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(gpa);
    _ = try f.e.project.indexLibrary(gpa, "", f.root, list.items, &pd);
    try t.expectEqual(@as(usize, 0), pd.items.len);
}

fn rowNamed(f: *const Fix, stem: []const u8) u32 {
    const p = &f.e.project;
    for (p.cells.rows.items(.stem), 0..) |s, r| {
        if (std.mem.eql(u8, p.strings.get(s), stem)) return @intCast(r);
    }
    unreachable;
}

test "an Explorer row opens its cell and a second click shows the open one" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try index(&f, &.{ "a.shcomp", "b.shcomp" }, &.{ SEED, SEED });
    const node = try std.fmt.allocPrint(gpa, "explorer.row.{d}", .{rowNamed(&f, "b")});
    defer gpa.free(node);
    try runNode(&f, "file.open", node, "");
    try t.expectEqualStrings("opened b.shcomp", f.e.status());
    try t.expectEqual(@as(usize, 2), f.e.session.tabs.tabs.items.len);
    try t.expectEqualStrings("b.shcomp", f.e.session.docs.name(f.e.active().?[0]));
    // A row the index no longer has opens the chooser, as no argument does.
    try runNode(&f, "file.open", "explorer.row.99", "");
    try t.expect(f.e.dialogs.open == .choose);
}

test "a Search hit opens its cell and selects the instance it names" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try index(&f, &.{ "a.shcomp", "top.shcomp" }, &.{ SEED, TOP });
    const row = rowNamed(&f, "top");
    try shell.searchWith(&f.e, "x1", &.{.{ .row = row, .bytes = TOP }});
    try t.expectEqual(@as(usize, 1), f.e.find.hits.items.len);
    try runNode(&f, "explorer.pick", "search.hit.0", "");
    const h, _ = f.e.active().?;
    try t.expectEqualStrings("top.shcomp", f.e.session.docs.name(h));
    try t.expectEqualStrings("x1 selected", f.e.status());
    try t.expectEqual(@as(usize, 1), f.e.selected().len);
    // Shown already: the pick only selects.
    try f.e.setSelection(&.{});
    try runNode(&f, "explorer.pick", "search.hit.0", "");
    try t.expectEqual(@as(usize, 1), f.e.selected().len);
    try t.expectEqual(@as(usize, 2), f.e.session.tabs.tabs.items.len);
    try runNode(&f, "explorer.pick", "search.cell.99", "");
    try t.expectEqualStrings("the list changed: click again", f.e.status());
}

test "the chooser lists the index, filters as typed and opens the picked row" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try index(&f, &.{ "a.shcomp", "b.shcomp", "sub/c.shcomp" }, &.{ SEED, SEED, SEED });
    try runNode(&f, "file.open", "", "");
    const c = f.e.dialogs.open.choose;
    try t.expectEqual(@as(usize, 3), c.labels.len);
    try t.expectEqualStrings("a.shcomp", c.labels[0]);
    try t.expectEqualStrings("sub/c.shcomp", c.labels[2]);
    // Typing filters (case ignored) and never picks.
    try runNode(&f, "field.typed", "dialog.choose.filter", "SUB");
    try t.expectEqual(@as(usize, 1), f.e.dialogs.open.choose.labels.len);
    try t.expectEqualStrings("SUB", f.e.dialogs.open.choose.filter);
    try runNode(&f, "field.typed", "dialog.choose.filter", "zzz");
    try t.expectEqual(@as(usize, 0), f.e.dialogs.open.choose.labels.len);
    try runNode(&f, "field.typed", "dialog.choose.filter", ".shcomp");
    try t.expectEqual(@as(usize, 3), f.e.dialogs.open.choose.labels.len);
    // A row opens its cell and closes the chooser.
    try runNode(&f, "choose.pick", "dialog.choose.row.1", "");
    try t.expect(f.e.dialogs.open == .none);
    try t.expectEqualStrings("opened b.shcomp", f.e.status());
    // Enter with one match picks it.
    try runNode(&f, "file.open", "", "");
    try runNode(&f, "choose.filter", "dialog.choose.filter", "sub/");
    try t.expect(f.e.dialogs.open == .none);
    try t.expectEqualStrings("opened c.shcomp", f.e.status());
    try t.expectEqual(@as(usize, 3), f.e.session.tabs.tabs.items.len);
    // Esc closes it; a stale row is no pick.
    try runNode(&f, "file.open", "", "");
    try runNode(&f, "choose.pick", "dialog.choose.row.9", "");
    try t.expect(f.e.dialogs.open == .choose);
    try runNode(&f, "dialog.close", "", "");
    try t.expect(f.e.dialogs.open == .none);
}

test "unsaved edits of a journal are offered at open and recovered or discarded" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try f.edit(f.h);
    try f.settle();
    // Close without saving: the journal stays on disk, the file is unchanged. (The
    // fixture's journals sit beside the files; the open looks where the editor writes.)
    const kept = try f.read(".schemify/a.shcomp.journal");
    defer gpa.free(kept);
    try f.tmp.dir.createDirPath(t.io, ".schemify/journal");
    const moved = ".schemify/journal/a.shcomp.journal";
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = moved, .data = kept });
    try @import("../files.zig").closeDoc(&f.e, f.h);
    try f.run("file.open", "a.shcomp");
    try t.expect(f.e.session.recovery.items.len == 1);
    try t.expect(std.mem.indexOf(u8, f.e.status(), "unsaved edit(s) can be recovered") != null);
    try t.expect(f.e.dialogs.open == .recover); // the frame asked
    const h, _ = f.e.active().?;
    try t.expect(!f.e.project.isDirty(h));
    try runNode(&f, "dialog.recover.ok", "dialog.recover.ok", "");
    try t.expect(f.e.dialogs.open == .none);
    try t.expect(std.mem.indexOf(u8, f.e.status(), "recovered 1 unsaved edit(s)") != null);
    try t.expect(f.e.project.isDirty(h));
    const text = try f.e.project.doc(h).?.canonical(gpa);
    defer gpa.free(text);
    try t.expect(std.mem.indexOf(u8, text, "wire") != null);
    // Another open offers nothing once decided; discarding keeps the file's own text.
    try @import("../files.zig").closeDoc(&f.e, h);
    try f.run("file.open", "a.shcomp");
    if (f.e.dialogs.open == .recover) {
        try runNode(&f, "dialog.recover.discard", "dialog.recover.discard", "");
        try t.expect(std.mem.indexOf(u8, f.e.status(), "discarded") != null);
    }
    try t.expect(f.e.session.recovery.items.len == 0);
    try runNode(&f, "dialog.recover.ok", "dialog.recover.ok", "");
    try t.expect(f.e.dialogs.open == .none);
}

test "edit file's OK applies the typed text as one undoable edit" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try runNode(&f, "properties.edit_file_danger", "", "");
    try t.expect(f.e.dialogs.open == .file);
    const typed = SEED ++ "\nwire w00001 0 0 10 0\n";
    try runNode(&f, "field.typed", "dialog.edit_file.text", typed);
    try runNode(&f, "dialog.edit_file.ok", "dialog.edit_file.ok", "");
    try t.expect(f.e.dialogs.open == .none);
    try t.expect(f.e.project.isDirty(f.h));
    const now = try f.e.project.doc(f.h).?.canonical(gpa);
    defer gpa.free(now);
    try t.expect(std.mem.indexOf(u8, now, "wire") != null);
    try t.expectEqual(@as(u32, 1), f.e.project.historyLen(f.h)[0]);
    // Text that does not parse, or another file kind, changes nothing and says why.
    try runNode(&f, "properties.edit_file_danger", "", "");
    try runNode(&f, "dialog.edit_file.ok", "dialog.edit_file.ok", "not a cell\n");
    try t.expect(std.mem.startsWith(u8, f.e.status(), "edit file: "));
    try t.expectEqual(@as(u32, 1), f.e.project.historyLen(f.h)[0]);
    try runNode(&f, "properties.edit_file_danger", "", "");
    const sym = "schemify 1 shprim\n\npin A in 0 0\n\nimpl dev veriloga\n  model m\n  file m.va\n";
    try runNode(&f, "dialog.edit_file.ok", "dialog.edit_file.ok", sym);
    try t.expectEqualStrings("edit file: the file kind cannot change", f.e.status());
}

test "edits that were all undone are nothing to recover" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try f.edit(f.h);
    try f.settle(); // the file's hash is taken: the next write is the journal, whole
    try f.run("edit.undo", "");
    try f.settle();
    const kept = try f.read(".schemify/a.shcomp.journal");
    defer gpa.free(kept);
    try t.expect(std.mem.startsWith(u8, kept, "schemify 1 journal\nbase d"));
    try t.expect(std.mem.endsWith(u8, kept, "\nundo 1\n"));
    try f.tmp.dir.createDirPath(t.io, ".schemify/journal");
    const moved = ".schemify/journal/a.shcomp.journal";
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = moved, .data = kept });
    try @import("../files.zig").closeDoc(&f.e, f.h);
    try f.run("file.open", "a.shcomp");
    try t.expect(f.e.dialogs.open == .none and f.e.session.recovery.items.len == 0);
    try t.expectEqualStrings("opened a.shcomp", f.e.status());
    const h, _ = f.e.active().?;
    try t.expect(!f.e.project.isDirty(h));
    try t.expectEqual([2]usize{ 0, 1 }, f.e.project.historyLen(h)); // and it can be redone
}

test "a saved new cell is indexed again by the app, a saved known one is not" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try index(&f, &.{"a.shcomp"}, &.{SEED});
    try f.edit(f.h);
    try f.run("file.save", "");
    try t.expectEqual(@as(usize, 0), f.e.saves.reindex.items.len); // a is in the index
    try f.run("file.save_as", "fresh");
    try t.expectEqualStrings("saved fresh.shcomp", f.e.status());
    try t.expectEqual(@as(usize, 1), f.e.saves.reindex.items.len);
    try t.expectEqual(@as(u8, 0), f.e.saves.reindex.items[0]);
    try t.expect(f.e.saves.busy()); // the app's pump answers it
    try f.run("file.save", "");
    try t.expectEqual(@as(usize, 1), f.e.saves.reindex.items.len);
}

const opening = @import("../opening.zig");
const saving = @import("../saving.zig");

const Purpose = enum { open, merge, compare, descend };
const Where = enum { disk, open_cell, bundled, no_core_file, no_dir };

/// A project of: `a` (open) and `b` (on disk) in the project library; `res` and `zzz` in the
/// built-in `core` library (`zzz` is no bundled cell); `x` in a path library the session has no
/// directory for.
fn openCellFix(f: *Fix) !void {
    try f.init(null);
    errdefer f.deinit();
    try index(f, &.{ "a.shcomp", "b.shcomp" }, &.{ SEED, SEED });
    const res = doc.core_lib.coreFile("res").?;
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(gpa);
    const core: []const doc.index.File = &.{
        .{ .path = "res.shprim", .bytes = res },
        .{ .path = "zzz.shprim", .bytes = res },
    };
    _ = try f.e.project.indexLibrary(gpa, "core", "", core, &pd);
    try f.e.project.libs.rows.append(gpa, .{ .name = "ext", .source = .{ .path = "ext" } });
    const ext: []const doc.index.File = &.{.{ .path = "x.shcomp", .bytes = SEED }};
    _ = try f.e.project.indexLibrary(gpa, "ext", "", ext, &pd);
}

/// Read by the pump later: one row, the way HEAD's five functions queued it.
fn expectQueued(f: *Fix, then: saving.Then, purpose: Purpose, tabs_before: usize) !void {
    try t.expectEqual(@as(usize, 1), f.e.saves.reads.items.len);
    const r = f.e.saves.reads.items[0];
    const want = try std.fs.path.join(gpa, &.{ f.root, "b.shcomp" });
    defer gpa.free(want);
    try t.expectEqualStrings(want, r.path);
    try t.expectEqualStrings("b.shcomp", r.rel);
    try t.expectEqual(@as(u8, 0), r.lib);
    try t.expectEqual(std.meta.activeTag(then), std.meta.activeTag(r.then));
    try t.expectEqual(purpose == .descend, r.sel != null);
    if (r.sel) |sel| try t.expectEqualStrings("x1", sel.value);
    try t.expect(f.e.project.openHandle(rowNamed(f, "b")) == null);
    try t.expectEqual(tabs_before, f.e.session.tabs.tabs.items.len);
}

fn openCellCase(where: Where, purpose: Purpose) !void {
    var f: Fix = undefined;
    try openCellFix(&f);
    defer f.deinit();
    const stem = switch (where) {
        .disk => "b",
        .open_cell => "a",
        .bundled => "res",
        .no_core_file => "zzz",
        .no_dir => "x",
    };
    const row = rowNamed(&f, stem);
    const then: saving.Then = switch (purpose) {
        .open => .open,
        .merge => .merge,
        .compare => .{ .compare = f.h },
        .descend => .{ .descend = .{ .view = .schematic, .tab = false } },
    };
    const sel: ?[2][]const u8 = if (purpose == .descend) .{ "descend", "x1" } else null;
    const tabs = &f.e.session.tabs;
    const tabs_before = tabs.tabs.items.len;
    try opening.openCell(&f.e, row, then, sel);
    defer {
        for (f.e.saves.reads.items) |r| saving.freeRead(gpa, r);
        f.e.saves.reads.clearRetainingCapacity();
    }
    const opened = f.e.project.openHandle(row) != null;
    if (where == .disk) return expectQueued(&f, then, purpose, tabs_before);
    try t.expectEqual(@as(usize, 0), f.e.saves.reads.items.len); // nothing queued
    const refused: ?[]const u8 = switch (where) {
        .no_core_file => if (purpose == .open)
            "core:zzz: not a bundled cell"
        else
            "zzz.shprim: library is not on disk",
        .no_dir => "x.shcomp: library is not on disk",
        .bundled => if (purpose == .compare) "res.shprim: library is not on disk" else null,
        else => null,
    };
    if (refused) |text| {
        try t.expectEqualStrings(text, f.e.status());
        try t.expect(!opened);
        try t.expectEqual(tabs_before, tabs.tabs.items.len);
        return;
    }
    try t.expect(opened);
    switch (purpose) {
        // Shown in a tab (the open cell's own tab is activated, not doubled).
        .open => {
            const new_tab = @intFromBool(where == .bundled);
            try t.expectEqual(tabs_before + new_tab, tabs.tabs.items.len);
        },
        .merge => try t.expectEqual(tabs_before, tabs.tabs.items.len), // read, not shown
        .descend => { // pushed on the shown tab
            try t.expectEqual(@as(usize, 2), tabs.levelsOf(tabs.tabs.items[tabs.active]).len);
        },
        .compare => unreachable, // an open cell is compared by `compareWith`, not here
    }
    if (where == .open_cell and purpose == .merge) {
        try t.expectEqualStrings("that cell has no schematic objects", f.e.status());
    }
}

test "opening a cell for open, merge, compare or descend: on disk, open, bundled, missing" {
    for (std.enums.values(Where)) |where| for (std.enums.values(Purpose)) |purpose| {
        // HEAD's openForCompare never looked at an open cell (its caller does).
        if (where == .open_cell and purpose == .compare) continue;
        try openCellCase(where, purpose);
    };
}
