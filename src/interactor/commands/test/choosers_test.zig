//! The insert, merge, delete, compare and waves choosers, and `close`/`quit` waiting for a
//! save in flight, through the editor's frame spine on a real directory (`files_test.zig` has
//! the fixture and the synchronous writer).
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const platform = @import("../../platform/platform.zig");
const files_test = @import("files_test.zig");
const frame = @import("../frame.zig");
const dispatch = @import("../dispatch.zig");
const waves = @import("../waves.zig");
const Fix = files_test.Fix;
const SEED = files_test.SEED;
const gpa = t.allocator;

const TOP = "schemify 1 shcomp\n  doc top\n\nimpl sch schematic\n\n" ++
    "inst x00001 ./a\n  at 0 0 R0\n  name x1\n";
const RAW = "Title: t\nDate: d\nPlotname: Transient Analysis\nFlags: real\n" ++
    "No. Variables: 2\nNo. Points: 3\nVariables:\n\t0\ttime\ttime\n" ++
    "\t1\tv(out)\tvoltage\nValues:\n 0\t0.0\n\t0.0\n 1\t1.0e-3\n\t0.5\n 2\t2.0e-3\n\t1.0\n";

fn runNode(f: *Fix, command: []const u8, node: []const u8, arg: []const u8) !void {
    const r: dispatch.Request = .{ .command = command, .node = node, .arg = arg };
    _ = try frame.step(&f.e, .{ .routed = &.{r} }, 1);
    try f.settle();
}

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
}

fn labelRow(f: *const Fix, label: []const u8) usize {
    for (f.e.dialogs.open.choose.labels, 0..) |l, i| if (std.mem.eql(u8, l, label)) return i;
    unreachable;
}

fn pickRow(f: *Fix, label: []const u8) !void {
    const node = try std.fmt.allocPrint(gpa, "dialog.choose.row.{d}", .{labelRow(f, label)});
    defer gpa.free(node);
    try runNode(f, "choose.pick", node, "");
}

test "the insert chooser places the picked cell as an instance by its cellref" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try index(&f, &.{ "a.shcomp", "b.shcomp" }, &.{ SEED, SEED });
    try runNode(&f, "tools.insert_symbol", "", "");
    try t.expect(f.e.dialogs.open == .choose);
    try t.expectEqual(@as(usize, 2), f.e.dialogs.open.choose.labels.len);
    try pickRow(&f, "b");
    try t.expect(f.e.dialogs.open == .none);
    try t.expectEqualStrings("./b", f.e.g.tool.place.what.inst);
}

test "a part is found by what it is, and Enter takes the one whose name starts as typed" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    const core = doc.core_lib.coreFile;
    const parts = [_][]const u8{ core("ind").?, core("nmos4").?, core("res").? };
    try index(&f, &.{ "a_res.shprim", "nmos4.shprim", "res.shprim" }, &parts);
    try runNode(&f, "tools.insert_symbol", "", "");
    try runNode(&f, "field.typed", "dialog.choose.filter", "mosfet n-ch");
    const c = &f.e.dialogs.open.choose;
    try t.expectEqual(@as(usize, 1), c.labels.len);
    try t.expectEqualStrings("nmos4", c.labels[0]);
    try t.expectEqualStrings("N-channel MOSFET, 4 terminals", c.abouts[0]);
    try runNode(&f, "choose.filter", "dialog.choose.filter", "res");
    try t.expectEqualStrings("./res", f.e.g.tool.place.what.inst);
}

test "Insert offers what it can place, each once, the exact name first" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    const nmos = doc.core_lib.coreFile("nmos4").?;
    // The kit's own copy lies in a folder of the project that no library names.
    try index(&f, &.{ "a.shcomp", "nmos_x.shprim", "kit/nmos.shprim" }, &.{ SEED, nmos, nmos });
    try runNode(&f, "tools.insert_symbol", "", "");
    try runNode(&f, "field.typed", "dialog.choose.filter", "nmos");
    const c = &f.e.dialogs.open.choose;
    try t.expectEqual(@as(usize, 1), c.labels.len);
    try t.expectEqualStrings("nmos_x", c.labels[0]);
    try runNode(&f, "field.typed", "dialog.choose.filter", "kit/");
    try t.expectEqual(@as(usize, 0), c.labels.len);
    try t.expect(std.mem.indexOf(u8, c.note, "schemify.lua") != null); // it says why
    try runNode(&f, "choose.filter", "dialog.choose.filter", "zz");
    try t.expect(f.e.dialogs.open == .choose); // nothing to take
    try t.expectEqualStrings("", c.note);
    f.e.closeDialog();
    // Open lists both files, the whole name before the one that starts with it.
    try runNode(&f, "file.open", "", "");
    try runNode(&f, "field.typed", "dialog.choose.filter", "nmos");
    try t.expectEqual(@as(usize, 2), c.labels.len);
    try t.expectEqualStrings("kit/nmos.shprim", c.labels[0]);
}

test "Insert writes a net's label for a ground and for a supply, never an instance" {
    for ([_][]const u8{ "gnd", "vdd" }, [_][]const u8{ "0", "VDD" }) |stem, net| {
        var f: Fix = undefined;
        try f.init(null);
        defer f.deinit();
        const file = try std.fmt.allocPrint(gpa, "{s}.shprim", .{stem});
        defer gpa.free(file);
        const list = [_]doc.index.File{
            .{ .path = file, .bytes = doc.core_lib.coreFile(stem).? },
        };
        var pd: std.ArrayList(doc.index.PathDiag) = .empty;
        defer pd.deinit(gpa);
        _ = try f.e.project.indexLibrary(gpa, "core", "/core", &list, &pd);
        try runNode(&f, "tools.insert_symbol", "", "");
        try runNode(&f, "choose.filter", "dialog.choose.filter", stem);
        const at: [2]f32 = .{ 400, 300 };
        _ = try frame.step(&f.e, .{ .canvas = &.{
            .{ .move = at },
            .{ .down = .{ .at = at, .button = .left } },
            .{ .up = .{ .at = at, .button = .left } },
        } }, 1);
        const h, _ = f.e.active().?;
        const d = f.e.project.doc(h).?;
        try t.expectEqual(@as(usize, 0), d.instances.len);
        try t.expectEqualStrings(net, d.strings.get(d.labels.items(.text)[0]));
    }
}

test "a placed instance draws its cell's symbol, not the missing-cell placeholder" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try index(&f, &.{ "a.shcomp", "b.shcomp" }, &.{ SEED, SEED });
    try runNode(&f, "tools.insert_symbol", "", "");
    try pickRow(&f, "b");
    const at: [2]f32 = .{ 400, 300 };
    _ = try frame.step(&f.e, .{ .canvas = &.{
        .{ .move = at },
        .{ .down = .{ .at = at, .button = .left } },
        .{ .up = .{ .at = at, .button = .left } },
    } }, 2);
    try f.settle();
    _ = try frame.step(&f.e, .{}, 3); // the scene follows the edit
    const h = f.e.active().?[0];
    const row = try f.e.project.resolve(h, "./b");
    try t.expect(f.e.syms.get(row) != null);
}

test "the merge chooser attaches the picked cell's schematic to the pointer" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try index(&f, &.{ "a.shcomp", "top.shcomp" }, &.{ SEED, TOP });
    try runNode(&f, "file.merge", "", "");
    try pickRow(&f, "top.shcomp");
    try t.expectEqualStrings("merge: 1 object(s), click to place", f.e.status());
    try t.expectEqual(@as(usize, 1), f.e.g.tool.place.what.paste.len);
    try t.expectEqual(@as(usize, 1), f.e.session.tabs.tabs.items.len); // read, not shown
    // A cell with nothing drawn says so.
    f.e.g.tool = .idle;
    try runNode(&f, "file.merge", "", "");
    try pickRow(&f, "a.shcomp");
    try t.expectEqualStrings("that cell has no schematic objects", f.e.status());
}

test "the delete chooser asks, refuses an open file and removes the file" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try index(&f, &.{ "a.shcomp", "gone.shcomp" }, &.{ SEED, SEED });
    try runNode(&f, "file.delete_files", "", "");
    try pickRow(&f, "a.shcomp"); // open in the editor
    const why = "a.shcomp is open: close its tab first";
    try t.expect(std.mem.indexOf(u8, f.e.status(), why) != null);
    try runNode(&f, "file.delete_files", "", "");
    try pickRow(&f, "gone.shcomp");
    try t.expectEqualStrings("Delete gone.shcomp?", f.e.dialogs.open.ask.title);
    try f.run("dialog.close", "");
    gpa.free(try f.read("gone.shcomp")); // Cancel
    try runNode(&f, "file.delete_files", "", "");
    try pickRow(&f, "gone.shcomp");
    try f.run("dialog.ask.yes", "");
    try t.expect(std.mem.startsWith(u8, f.e.status(), "deleted "));
    try t.expectError(error.FileNotFound, f.read("gone.shcomp"));
    try t.expectEqual(@as(usize, 1), f.e.saves.reindex.items.len);
}

test "the compare chooser lists cells with a schematic and reads the other cell" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try index(&f, &.{ "a.shcomp", "b.shcomp" }, &.{ SEED, SEED });
    try runNode(&f, "highlight.set_schematic_to_compare_and_compare_wit", "", "");
    try t.expect(f.e.dialogs.open.choose.purpose == .compare);
    try pickRow(&f, "b.shcomp");
    // The pump read b, opened it without a tab and compared a with it.
    try t.expectEqualStrings("comparing with b.shcomp", f.e.status());
    try t.expect(f.e.visual.peer != null);
    try t.expectEqual(@as(usize, 1), f.e.visual.compares.items.len);
    try t.expectEqual(@as(usize, 1), f.e.session.tabs.tabs.items.len);
}

test "the waves chooser lists the project's raw files and shows the picked one" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    f.e.sim.ctx = &ctx;
    try f.tmp.dir.createDirPath(t.io, "runs");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "runs/tran.raw", .data = RAW });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "other.txt", .data = "x" });
    // A run's files stand first, with what they are of.
    try f.tmp.dir.createDirPath(t.io, ".schemify/runs/aa/0");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = ".schemify/runs/aa/bench", .data = "lib:tb\n" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = ".schemify/runs/aa/0/out.raw", .data = RAW });
    try runNode(&f, "waves.load", "", "");
    try t.expect(f.e.dialogs.open.choose.purpose == .waves);
    try t.expectEqual(2, f.e.dialogs.open.choose.labels.len);
    const own = ".schemify/runs/aa/0/out.raw";
    try t.expectEqualStrings(own, f.e.dialogs.open.choose.labels[0]);
    try t.expect(std.mem.startsWith(u8, f.e.dialogs.open.choose.abouts[0], "tb, job 0, 2"));
    try pickRow(&f, "runs/tran.raw");
    try t.expectEqualStrings("waves of runs/tran.raw", f.e.status());
    try t.expectEqualStrings("runs/tran.raw", f.e.sim.wv.file.items);
    try t.expectEqual(@as(usize, 1), f.e.sim.plots.items.len);
    // A typed path with no matching row is read too.
    try runNode(&f, "waves.load", "", "");
    try runNode(&f, "choose.filter", "dialog.choose.filter", "runs/none.raw");
    const none = "runs/none.raw cannot be read: No such file or directory";
    try t.expectEqualStrings(none, f.e.status());
}

test "a raw file that does not read leaves the open waves as they were" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    f.e.sim.ctx = &ctx;
    try waves.show(&f.e, "a.raw", RAW);
    try t.expectEqual(@as(usize, 1), f.e.sim.plots.items.len);
    try waves.show(&f.e, "bad.raw", "not a raw file");
    try t.expect(std.mem.startsWith(u8, f.e.status(), "bad.raw: "));
    try t.expectEqual(@as(usize, 1), f.e.sim.plots.items.len);
    try t.expectEqual(@as(?u32, 0), f.e.sim.waves_job);
}

test "quit waits for the save in flight, then quits clean" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try f.edit(f.h);
    const save: dispatch.Request = .{ .command = "file.save" };
    const quit: dispatch.Request = .{ .command = "file.quit" };
    _ = try frame.step(&f.e, .{ .routed = &.{ save, quit } }, 1);
    try t.expect(!f.e.flags.quit);
    try t.expectEqualStrings("waiting for saves to land", f.e.status());
    try t.expect(!f.e.dialogs.modal()); // no "Save before quitting?"
    try f.settle();
    try t.expect(f.e.flags.quit);
    try t.expect(!f.e.project.isDirty(f.h));
    // Nothing saving: a dirty document is asked about as before.
    var g: Fix = undefined;
    try g.init(null);
    defer g.deinit();
    try g.edit(g.h);
    try g.run("file.quit", "");
    try t.expect(!g.e.flags.quit);
    try t.expect(g.e.dialogs.open == .ask);
}

test "close waits for the save in flight, then closes the tab" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try f.edit(f.h);
    const save: dispatch.Request = .{ .command = "file.save" };
    const close: dispatch.Request = .{ .command = "file.close_schematic" };
    _ = try frame.step(&f.e, .{ .routed = &.{ save, close } }, 1);
    try t.expect(!f.e.dialogs.modal());
    try f.settle();
    try t.expectEqual(@as(usize, 1), f.e.session.tabs.tabs.items.len);
    try t.expect(!f.e.dialogs.modal());
    // The saved document's tab closed: a new untitled cell took its place.
    try t.expect(!f.e.active().?[0].eql(f.h));
}
